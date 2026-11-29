"""Exercise unchanged SLO rules and deliver real webhook notifications on a hosted runner."""

import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


NAMESPACE = "parcial3-burn-lab"
ALERTS = {
    f"CatalogApi{indicator}Burn{window}"
    for indicator in ("Availability", "Latency") for window in ("Fast", "Slow")
}
RATIOS = {
    f"parcial3:api_{indicator}_error_ratio:{window}"
    for indicator in ("availability", "latency") for window in ("5m", "30m", "1h", "6h")
}
TRAFFIC = {"inactive": (100, 0), "firing": (0, 10_000), "resolved": (10_000_000, 0)}
PROM = "http://127.0.0.1:19090"
MANAGER = "http://127.0.0.1:19093"
SINK_PORT = 19099
RULES = Path("observability/chart/config/slo.rules.yaml")


def utc():
    return datetime.now(timezone.utc).isoformat()


def docker(*args, timeout=20, check=True):
    return subprocess.run(
        ["docker", "--host=unix:///var/run/docker.sock", *args],
        check=check, capture_output=True, text=True, timeout=timeout,
    )


def api(base, path, **params):
    url = base + path + ("?" + urllib.parse.urlencode(params) if params else "")
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(url, timeout=4) as response:
        return json.load(response)


class Lab:
    def __init__(self):
        self.name = os.environ["LAB_NAME"]
        if os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted" or not re.fullmatch(
                r"p3-burn-[0-9]+-[0-9]+", self.name):
            raise RuntimeError("Only the GitHub-hosted lab is allowed")
        self.root = Path(os.environ["RUNNER_TEMP"]) / "parcial3-burn-rate"
        self.evidence = self.root / "evidence"
        self.evidence.mkdir(parents=True, exist_ok=True)
        self.env_label = f"parcial3.burn-lab={self.name}"
        self.lock = threading.Lock()
        self.phase = "inactive"
        self.good = self.bad = 0
        self.notifications = {}

    def append(self, name, data):
        with (self.evidence / name).open("a") as f:
            print(json.dumps({"utc": utc(), **data}, sort_keys=True), file=f)

    def result(self, message):
        print(message, flush=True)
        self.append("results.jsonl", {"result": message})

    def preflight(self):
        memory = available_memory()
        cpus = len(os.sched_getaffinity(0))
        disk = shutil.disk_usage(self.root).free // 2**20
        self.append("preflight.jsonl", {
            "cpus": cpus, "memory_available_mib": memory, "free_mib": disk,
            "run": os.environ.get("GITHUB_RUN_ID"), "commit": os.environ.get("GITHUB_SHA"),
        })
        if cpus < 2 or memory < 2048 or disk < 2048:
            self.result("SKIPPED: insufficient runner resources")
            return False
        if self.containers():
            raise RuntimeError("Unexpected lab containers already exist")
        return True

    def containers(self):
        return docker("ps", "-aq", "--filter", f"label={self.env_label}").stdout.split()

    def cleanup(self):
        for container in self.containers():
            try:
                log = docker("logs", "--tail", "150", container, timeout=5, check=False)
                (self.evidence / f"container-{container}.log").write_text(log.stdout + log.stderr)
            except (OSError, subprocess.TimeoutExpired) as error:
                self.append("cleanup-errors.jsonl", {"container": container, "error": str(error)})
            docker("rm", "-f", container, timeout=10, check=False)
        if self.containers():
            raise RuntimeError("Lab containers remain after cleanup")
        self.result("Cleanup verified: no lab containers remain")

    def write_config(self, name, data):
        path = self.root / name
        path.write_text(data)
        path.chmod(0o644)
        return path

    def start_container(self, name, image, config, destination, storage, port,
                        storage_flag, mounts=(), flags=()):
        docker("pull", image, timeout=75)
        image_id = docker("image", "inspect", "-f", "{{.Id}}", image).stdout.strip()
        self.append("images.jsonl", {"name": name, "image": image, "id": image_id})
        docker(
            "run", "--pull=never", "--detach", "--rm", "--name", f"{self.name}-{name}",
            "--label", self.env_label, "--network", "host", "--read-only", "--user", "65534:65534",
            "--cpus", ".50", "--memory", "256m", "--memory-swap", "256m", "--pids-limit", "64",
            "--cap-drop", "ALL", "--security-opt", "no-new-privileges",
            "--log-driver", "json-file", "--log-opt", "max-size=2m", "--log-opt", "max-file=1",
            "--tmpfs", f"{storage}:rw,noexec,nosuid,nodev,size=64m,uid=65534,gid=65534,mode=0700",
            "--mount", f"type=bind,src={config},dst={destination},readonly",
            *mounts, image, f"--config.file={destination}", f"{storage_flag}={storage}",
            f"--web.listen-address=127.0.0.1:{port}", *flags,
        )

    def start(self):
        rules = self.write_config("slo.rules.yaml", RULES.read_text())
        shutil.copyfile(RULES, self.evidence / "slo.rules.yaml")
        if rules.read_bytes() != RULES.read_bytes():
            raise RuntimeError("The rule file changed while being copied")
        self.append("rules.jsonl", {"path": str(RULES), "sha256": hashlib.sha256(rules.read_bytes()).hexdigest()})
        manager = self.write_config("alertmanager.yml", f"""route:
  receiver: evidence
  group_by: [alertname, k8s_namespace_name]
  group_wait: 1s
  group_interval: 5s
  repeat_interval: 1h
receivers:
- name: evidence
  webhook_configs:
  - url: http://127.0.0.1:{SINK_PORT}/webhook
    send_resolved: true
""")
        prom = self.write_config("prometheus.yml", f"""global:
  scrape_interval: 5s
  scrape_timeout: 3s
rule_files:
- /etc/prometheus/slo.rules.yaml
alerting:
  alertmanagers:
  - static_configs:
    - targets: ['127.0.0.1:19093']
scrape_configs:
- job_name: synthetic-slo
  static_configs:
  - targets: ['127.0.0.1:{SINK_PORT}']
""")
        self.start_container("alertmanager", "quay.io/prometheus/alertmanager:v0.28.1", manager,
                             "/etc/alertmanager/alertmanager.yml", "/alertmanager", 19093,
                             "--storage.path", flags=("--cluster.listen-address=",))
        self.start_container("prometheus", "quay.io/prometheus/prometheus:v3.5.0", prom,
                             "/etc/prometheus/prometheus.yml", "/prometheus", 19090,
                             "--storage.tsdb.path", mounts=(
                                 "--mount", f"type=bind,src={rules},dst=/etc/prometheus/slo.rules.yaml,readonly",
                             ))

    def metrics(self):
        with self.lock:
            good, bad = TRAFFIC[self.phase]
            self.good += good
            self.bad += bad
            self.append("synthetic.jsonl", {"phase": self.phase, "good": self.good, "bad": self.bad})
            return render_metrics(self.good, self.bad).encode()

    def webhook(self, data):
        with self.lock:
            self.append("webhook.jsonl", {"phase": self.phase, "alertmanager": data})
            for alert in data["alerts"]:
                labels = alert["labels"]
                if labels.get("k8s_namespace_name") == NAMESPACE and labels.get("alertname") in ALERTS:
                    key = (labels["alertname"], alert["fingerprint"], alert["startsAt"])
                    self.notifications.setdefault(alert["status"], set()).add(key)

    def sample(self):
        groups = api(PROM, "/api/v1/rules")["data"]["groups"]
        states = {
            rule["name"]: rule["state"]
            for group in groups for rule in group["rules"] if rule.get("name") in ALERTS
        }
        query = '{__name__=~"parcial3:api_(availability|latency)_error_ratio:.*",k8s_namespace_name="' + NAMESPACE + '"}'
        ratios = api(PROM, "/api/v1/query", query=query)["data"]["result"]
        observed = {row["metric"]["__name__"]: float(row["value"][1]) for row in ratios}
        manager = api(MANAGER, "/api/v2/alerts")
        active = {
            (alert["labels"]["alertname"], alert["fingerprint"])
            for alert in manager if alert["labels"].get("k8s_namespace_name") == NAMESPACE
        }
        with self.lock:
            firing = self.notifications.get("firing", set()).copy()
            resolved = self.notifications.get("resolved", set()).copy()
        self.append("samples.jsonl", {
            "phase": self.phase, "prometheus": states, "ratios": observed,
            "alertmanager_api": sorted(active), "firing_webhooks": sorted(firing),
            "resolved_webhooks": sorted(resolved),
        })
        return states, observed, active, firing, resolved

    def wait_phase(self, phase):
        with self.lock:
            self.phase = phase
        self.result(f"Input phase: {phase}")
        deadline = time.monotonic() + 125
        while time.monotonic() < deadline:
            if available_memory() < 768:
                raise RuntimeError("Runner memory fell below 768 MiB")
            try:
                states, ratios, active, firing, resolved = self.sample()
            except (urllib.error.URLError, TimeoutError) as error:
                self.append("transient-errors.jsonl", {"phase": phase, "error": str(error)})
            else:
                expected = "firing" if phase == "firing" else "inactive"
                if not (states == dict.fromkeys(ALERTS, expected) and set(ratios) == RATIOS):
                    time.sleep(3)
                    continue
                if phase == "inactive" and not (active or firing or resolved) and all(v == 0 for v in ratios.values()):
                    return
                if phase == "firing" and {key[0] for key in firing if key[:2] in active} == ALERTS:
                    return
                if phase == "resolved" and {key[0] for key in firing & resolved} == ALERTS:
                    return
            time.sleep(3)
        raise RuntimeError(f"Timed out waiting for phase {phase}")


def available_memory():
    return int(next(line.split()[1] for line in Path("/proc/meminfo").read_text().splitlines()
                    if line.startswith("MemAvailable:"))) // 1024


def render_metrics(good, bad):
    labels = f'k8s_namespace_name="{NAMESPACE}"'
    return (
        "# TYPE catalog_http_requests counter\n"
        f'catalog_http_requests{{{labels},status_class="2xx"}} {good}\n'
        f'catalog_http_requests{{{labels},status_class="5xx"}} {bad}\n'
        "# TYPE catalog_http_duration histogram\n"
        f'catalog_http_duration_bucket{{{labels},le="0.25"}} {good}\n'
        f'catalog_http_duration_bucket{{{labels},le="+Inf"}} {good + bad}\n'
        f'catalog_http_duration_count{{{labels}}} {good + bad}\n'
        f'catalog_http_duration_sum{{{labels}}} {good / 10 + bad}\n'
    )


def serve(lab):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            if self.path != "/metrics":
                self.send_error(404)
                return
            payload = lab.metrics()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def do_POST(self):
            if self.path != "/webhook":
                self.send_error(404)
                return
            size = int(self.headers.get("Content-Length", 0))
            if not 0 < size <= 262144:
                self.send_error(413)
                return
            lab.webhook(json.loads(self.rfile.read(size)))
            self.send_response(204)
            self.end_headers()

    return ThreadingHTTPServer(("127.0.0.1", SINK_PORT), Handler)


def interrupt(signum, _):
    raise InterruptedError(f"Interrupted by signal {signum}")


def main():
    lab = Lab()
    if sys.argv[1:] == ["cleanup"]:
        lab.cleanup()
        return
    if sys.argv[1:] != ["run"]:
        raise SystemExit("Expected run or cleanup")
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, interrupt)
    if not lab.preflight():
        return
    with serve(lab) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            lab.start()
            for phase in TRAFFIC:
                lab.wait_phase(phase)
            lab.result("PASS: all four SLO alerts inactive -> firing -> resolved via Alertmanager")
        except Exception as error:
            lab.result(f"FAIL: {error}")
            raise
        finally:
            server.shutdown()
            thread.join(timeout=3)
            lab.cleanup()


if __name__ == "__main__":
    main()
