#!/usr/bin/env python3
"""Scrape the running broker and verify DLQ delivery to an isolated Alertmanager."""

import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import tempfile
import time
from urllib.error import URLError
from urllib.parse import urlencode
from urllib.request import ProxyHandler, build_opener

import yaml

ROOT = Path(__file__).resolve().parent
NAMESPACE = "parcial3-dev"
HTTP = build_opener(ProxyHandler({}))


def free_ports(count):
    with ExitStack() as stack:
        sockets = [stack.enter_context(socket.socket()) for _ in range(count)]
        for listener in sockets:
            listener.bind(("127.0.0.1", 0))
        return [listener.getsockname()[1] for listener in sockets]


def start(stack, work, name, command):
    log = stack.enter_context((work / f"{name}.log").open("w"))
    process = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT)

    def stop():
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()

    stack.callback(stop)
    return process


def wait_for(check, process, seconds):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError(f"{Path(process.args[0]).name} exited with status {process.returncode}")
        try:
            result = check()
            if result:
                return result
        except (URLError, TimeoutError, ConnectionError):
            pass
        time.sleep(0.5)
    raise TimeoutError(f"Verification timed out after {seconds} s")


def get(url):
    with HTTP.open(url, timeout=3) as response:
        return response.read()


def verify_otlp(stack, work, binary, gateway, scrape):
    otlp_port, health_port = free_ports(2)
    gateway["extensions"]["health_check"]["endpoint"] = f"127.0.0.1:{health_port}"
    gateway["receivers"]["otlp"]["protocols"] = {"http": {"endpoint": f"127.0.0.1:{otlp_port}"}}
    prometheus = gateway["receivers"]["prometheus"]["config"]
    prometheus["global"]["scrape_interval"] = "5s"
    prometheus["scrape_configs"] = [scrape]
    gateway["exporters"] = {"debug": {"verbosity": "detailed"}}
    gateway["service"]["telemetry"] = {"metrics": {"level": "none", "readers": []}}
    for pipeline in gateway["service"]["pipelines"].values():
        pipeline["exporters"] = ["debug"]

    config = work / "gateway.json"
    config.write_text(json.dumps(gateway))
    collector = start(stack, work, "collector", [binary, f"--config={config}"])
    wait_for(lambda: get(f"http://127.0.0.1:{health_port}/"), collector, 15)
    env = {key: value for key, value in os.environ.items() if not key.startswith("OTEL_")}
    env.update(OTEL_EXPORTER_OTLP_ENDPOINT=f"http://127.0.0.1:{otlp_port}",
               OTEL_SERVICE_NAME="parcial3-smoke", OTEL_SDK_DISABLED="false",
               OTEL_TRACES_EXPORTER="otlp", OTEL_METRICS_EXPORTER="otlp",
               OTEL_LOGS_EXPORTER="none", OTEL_EXPORTER_OTLP_PROTOCOL="http/protobuf",
               OTEL_TRACES_SAMPLER="always_on")
    result = subprocess.run(
        ["node", "--import", "./application/otel-bootstrap.js", "observability/smoke-otlp.mjs"],
        cwd=ROOT.parent, env=env, capture_output=True, text=True, check=True, timeout=20,
    )
    records = [json.loads(line) for line in result.stdout.splitlines() if line.startswith("{")]
    worker_log = next(record for record in records if record["message"] == "RabbitMQ delivery handled")
    request_log = next(record for record in records if record["message"] == "HTTP request completed")
    trace_id = worker_log["trace_id"]
    if trace_id != request_log["trace_id"]:
        raise RuntimeError("The HTTP and worker logs have distinct trace IDs")

    def collector_received():
        log = (work / "collector.log").read_text()
        return all(value in log for value in (
            trace_id, "rabbitmq publish", "rabbitmq process",
            "catalog_http_requests", "catalog_worker_messages", "rabbitmq_detailed_queue_messages_ready",
        ))

    wait_for(collector_received, collector, 25)
    print("Gateway recibió la traza HTTP/publicación/consumo, métricas OTLP y el scrape RabbitMQ", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--kubeconfig", required=True)
    parser.add_argument("--context", required=True)
    parser.add_argument("--prometheus", default="prometheus")
    parser.add_argument("--alertmanager", default="alertmanager")
    parser.add_argument("--collector", help="Also exercise the gateway with a local otelcol-contrib binary")
    args = parser.parse_args()

    with tempfile.TemporaryDirectory(prefix="parcial3-rabbitmq-smoke-") as directory, ExitStack() as stack:
        work = Path(directory)
        broker = start(stack, work, "kubectl", [
            "kubectl", "--kubeconfig", args.kubeconfig, "--context", args.context,
            "-n", NAMESPACE, "port-forward", "--address", "127.0.0.1", "svc/rabbitmq", ":15692",
        ])

        def forwarded_port():
            match = re.search(r"Forwarding from 127\.0\.0\.1:(\d+) -> 15692",
                              (work / "kubectl.log").read_text())
            return int(match[1]) if match else None

        broker_port = wait_for(forwarded_port, broker, 15)
        prom_port, am_port = free_ports(2)
        prom_address = f"127.0.0.1:{prom_port}"
        am_address = f"127.0.0.1:{am_port}"
        gateway = yaml.safe_load((ROOT / "chart/config/gateway.yaml").read_text())
        source = gateway["receivers"]["prometheus"]["config"]["scrape_configs"][0]
        scrape = {key: source[key] for key in ("job_name", "metrics_path", "params")}
        scrape["static_configs"] = [{"targets": [f"127.0.0.1:{broker_port}"], "labels": {"namespace": NAMESPACE}}]
        config = {
            "global": {"scrape_interval": "5s", "evaluation_interval": "5s"},
            "scrape_configs": [scrape],
            "rule_files": [str(ROOT / "chart/config/rabbitmq.rules.yaml")],
            "alerting": {"alertmanagers": [{"static_configs": [{"targets": [am_address]}]}]},
        }
        (work / "prometheus.yml").write_text(json.dumps(config))
        manager = start(stack, work, "alertmanager", [
            args.alertmanager, f"--web.listen-address={am_address}", "--cluster.listen-address=",
            f"--storage.path={work / 'alerts'}", f"--config.file={ROOT / 'chart/config/alertmanager.yaml'}",
        ])
        wait_for(lambda: get(f"http://{am_address}/-/ready"), manager, 15)
        prometheus = start(stack, work, "prometheus", [
            args.prometheus, f"--web.listen-address={prom_address}", f"--storage.tsdb.path={work / 'tsdb'}",
            f"--config.file={work / 'prometheus.yml'}",
        ])

        def query(expression):
            url = f"http://{prom_address}/api/v1/query?{urlencode({'query': expression})}"
            return json.loads(get(url))["data"]["result"]

        selector = '{namespace="parcial3-dev",vhost="/",queue="reviews.dlq"}'
        samples = wait_for(lambda: query("rabbitmq_detailed_queue_messages_ready" + selector), prometheus, 25)
        ready = float(samples[0]["value"][1])
        print(f"Broker real: reviews.dlq tiene {ready:g} mensajes listos", flush=True)
        if ready == 0:
            raise SystemExit("El scrape funcionó. La prueba de entrega exige una DLQ ya ocupada; no se publicaron mensajes.")

        def alert_received():
            alerts = json.loads(get(f"http://{am_address}/api/v2/alerts"))
            return any(
                alert["labels"].get("alertname") == "RabbitMQDeadLetterQueueNotEmpty"
                and alert["labels"].get("queue") == "reviews.dlq"
                and alert["labels"].get("vhost") == "/"
                and alert["labels"].get("namespace") == NAMESPACE
                and alert["status"]["state"] == "active"
                for alert in alerts
            )

        wait_for(alert_received, prometheus, 90)
        print("Alertmanager recibió RabbitMQDeadLetterQueueNotEmpty con estado activo", flush=True)
        if args.collector:
            verify_otlp(stack, work, args.collector, gateway, scrape)


if __name__ == "__main__":
    main()
