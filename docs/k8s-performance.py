#!/usr/bin/env python3
"""Run a bounded JMeter workload against the local parcial3-dev cluster."""

import argparse
import csv
import json
import math
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time
from contextlib import contextmanager
from urllib.request import urlopen
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
PLAN = ROOT / "evidencias/jmeter/load/P2-LOAD-JMETER-01.jmx"
KUBE = ["kubectl", "--context=k3d-parcial3-dev", "-n", "parcial3-dev"]
STAGES = ((1, 1, 20), (3, 5, 30), (5, 5, 60))
POLL = 5


def make_plan(path, users, ramp, duration, *, on_sample_error="stoptestnow", interval_ms=None):
    tree = ET.parse(PLAN)
    for name, value in {
        "ThreadGroup.num_threads": users,
        "ThreadGroup.ramp_time": ramp,
        "ThreadGroup.duration": duration,
        "ThreadGroup.on_sample_error": on_sample_error,
        "HTTPSampler.domain": "127.0.0.1",
        "HTTPSampler.port": "${__P(port,18084)}",
        "HTTPSampler.follow_redirects": "false",
    }.items():
        tree.find(f".//*[@name='{name}']").text = str(value)
    if interval_ms is not None:
        tree.find(".//*[@name='ConstantTimer.delay']").text = str(interval_ms)
    sampler = tree.find(".//HTTPSamplerProxy")
    for name in ("connect_timeout", "response_timeout"):
        ET.SubElement(sampler, "stringProp", name=f"HTTPSampler.{name}").text = "3000"
    tree.write(path, encoding="UTF-8", xml_declaration=True)


def summarize(path):
    if not path.exists():
        return {"samples": 0}
    with path.open(newline="") as stream:
        lines = stream.readlines()
    # A terminated process can leave an incomplete final record.
    rows = list(csv.DictReader(line for line in lines if line.endswith("\n")))
    if not rows:
        return {"samples": 0}
    starts = [int(row["timeStamp"]) for row in rows]
    elapsed = [int(row["elapsed"]) for row in rows]
    ordered = sorted(elapsed)
    window_ms = max(start + duration for start, duration in zip(starts, elapsed)) - min(starts)
    failures = sum(row["success"] != "true" or row["responseCode"] != "200" for row in rows)
    return {
        "samples": len(rows),
        "errors": failures,
        "error_pct": 100 * failures / len(rows),
        "requests_per_second": len(rows) * 1000 / window_ms if window_ms else None,
        **{f"p{p}_ms": ordered[math.ceil(p * len(rows) / 100) - 1] for p in (50, 95, 99)},
    }


def metrics(directory):
    load = os.getloadavg()[0]
    memory = int(re.search(r"^MemAvailable:\s+(\d+)", Path("/proc/meminfo").read_text(), re.M)[1])
    with (directory / "resources.log").open("a") as stream:
        print(f"epoch={time.time():.3f} load1={load} available_kib={memory}", file=stream)
        if load >= 0.8 * (os.cpu_count() or 1) or memory < 1024 * 1024:
            raise RuntimeError("VM saturada según carga media o RAM disponible")
        for resource in ("nodes", "pods"):
            command = KUBE + ["--request-timeout=3s", "top", resource, "--no-headers"]
            if resource == "pods":
                command += ["--containers"]
            result = subprocess.run(command, text=True, capture_output=True, timeout=4)
            print(resource, result.stdout, result.stderr, sep="\n", file=stream)
            rows = [line.split() for line in result.stdout.splitlines() if line.strip()]
            if result.returncode or not rows or "<unknown>" in result.stdout:
                raise RuntimeError(f"Métricas de {resource} incompletas")
            if resource == "nodes" and any(
                int(row[2].rstrip("%")) >= 80 or int(row[4].rstrip("%")) >= 80
                for row in rows
            ):
                raise RuntimeError("CPU o memoria de un nodo alcanzó 80 %")


@contextmanager
def process(command, log):
    with log.open("w") as stream:
        child = subprocess.Popen(command, stdout=stream, stderr=subprocess.STDOUT)
        try:
            yield child
        finally:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()


def run_stage(root, port, users, ramp, duration):
    directory = root / f"{users:02d}-usuarios"
    directory.mkdir()
    plan = directory / "plan.jmx"
    results = directory / "results.jtl"
    make_plan(plan, users, ramp, duration)
    summary = {"users": users, "ramp_seconds": ramp, "duration_seconds": duration,
               "status": "interrupted"}
    try:
        metrics(directory)
        command = [
            "jmeter", "-n", "-t", str(plan), "-l", str(results),
            "-j", str(directory / "jmeter.log"), f"-Jport={port}",
            "-Jjmeter.save.saveservice.output_format=csv",
            "-Jjmeter.save.saveservice.print_field_names=true",
            "-Jjmeter.save.saveservice.timestamp_format=ms",
            "-Jjmeter.save.saveservice.time=true",
            "-Jjmeter.save.saveservice.successful=true",
            "-Jjmeter.save.saveservice.response_code=true",
            "-Jjmeter.save.saveservice.url=false",
            "-Jsampleresult.timestamp.start=true",
            "-Jsample_variables=",
            "-Jjmeter.save.saveservice.autoflush=true",
        ]
        deadline = time.monotonic() + duration + 25
        with process(command, directory / "console.log") as child:
            while True:
                try:
                    exit_code = child.wait(timeout=POLL)
                    break
                except subprocess.TimeoutExpired:
                    if time.monotonic() >= deadline:
                        raise RuntimeError("JMeter excedió el tiempo máximo de la etapa")
                    if summarize(results).get("errors"):
                        raise RuntimeError("JMeter registró una respuesta fallida")
                    metrics(directory)
        result = summarize(results)
        if exit_code or result.get("errors") or not result["samples"]:
            raise RuntimeError("Etapa fallida, consultar JTL y logs")
        metrics(directory)
        summary["status"] = "completed"
    except (Exception, KeyboardInterrupt) as error:
        summary["reason"] = str(error) or type(error).__name__
        raise
    finally:
        summary.update(summarize(results))
        (directory / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--run", action="store_true")
    mode.add_argument("--summarize-jtl", type=Path)
    args = parser.parse_args()
    if args.summarize_jtl:
        print(json.dumps(summarize(args.summarize_jtl), indent=2))
        return

    os.umask(0o077)
    root = Path(tempfile.mkdtemp(prefix="parcial3-performance-"))
    print(f"Evidencias en {root}", flush=True)
    metrics(root)
    nodes = subprocess.check_output(KUBE + ["--request-timeout=3s", "get", "nodes", "-o", "name"],
                                    text=True, timeout=4).splitlines()
    if not nodes or any(not node.startswith("node/k3d-parcial3-dev-") for node in nodes):
        raise RuntimeError("Los nodos no corresponden al clúster parcial3-dev")
    log = root / "port-forward.log"
    command = KUBE + ["port-forward", "--address=127.0.0.1", "svc/web", ":8080"]
    with process(command, log) as tunnel:
        for _ in range(50):
            match = re.search(r"Forwarding from 127\.0\.0\.1:(\d+)", log.read_text())
            if tunnel.poll() is not None:
                break
            if match:
                port = int(match[1])
                with urlopen(f"http://127.0.0.1:{port}/api/readyz", timeout=5) as response:
                    if response.status != 200:
                        raise RuntimeError("La API no está lista")
                break
            time.sleep(0.2)
        else:
            raise RuntimeError("Tiempo agotado al abrir el túnel local")
        if tunnel.poll() is not None:
            raise RuntimeError("El túnel local se cerró")
        for index, stage in enumerate(STAGES):
            if index:
                time.sleep(15)
            run_stage(root, port, *stage)


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, OSError, subprocess.SubprocessError) as error:
        raise SystemExit(str(error)) from error
