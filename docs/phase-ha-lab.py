#!/usr/bin/env python3
"""Preflight and quorum checks for the isolated parcial3-ha-dev k3d lab."""

import argparse
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import sys
from time import monotonic, sleep
from uuid import uuid4

import yaml

CLUSTER = "parcial3-ha-dev"
CONTEXT = f"k3d-{CLUSTER}"
NAMESPACE = "parcial3-ha-smoke"
NODES = tuple(f"{CONTEXT}-server-{index}" for index in range(3))
API_PORT, HTTPS_PORT = 19443, 19083
GIB = 1024 ** 3
REPO = Path(__file__).resolve().parents[1]


class CheckFailed(Exception):
    pass


def require(condition, message):
    if not condition:
        raise CheckFailed(message)


def run(*command, env=None, data=None, timeout=12):
    result = subprocess.run(command, env=env, input=data, text=True, capture_output=True, timeout=timeout)
    if result.returncode:
        raise CheckFailed(f"{command[0]} {command[1]} terminó con código {result.returncode}")
    return result.stdout


def local_docker():
    host = os.environ.get("DOCKER_HOST")
    if os.environ.get("DOCKER_CONTEXT") or not host:
        host = run("docker", "context", "inspect", "--format", '{{(index .Endpoints "docker").Host}}').strip()
    require(host.startswith("unix:///"), "Docker debe usar un socket local Unix")
    env = dict(os.environ, DOCKER_HOST=host)
    env.pop("DOCKER_CONTEXT", None)
    return env


def check_config(config):
    require(config.get("apiVersion") == "k3d.io/v1alpha5" and config.get("kind") == "Simple",
            "Se requiere un render k3d Simple v1alpha5")
    require(config.get("metadata", {}).get("name") == CLUSTER, "Nombre del laboratorio inesperado")
    require(config.get("servers") == 3 and config.get("agents") == 0, "Se esperan tres servidores sin agentes")
    require(config.get("kubeAPI") == {"host": "127.0.0.1", "hostIP": "127.0.0.1", "hostPort": str(API_PORT)},
            "El endpoint API debe ser el loopback reservado del laboratorio")
    require(config.get("ports") == [{"port": f"127.0.0.1:{HTTPS_PORT}:443", "nodeFilters": ["loadbalancer"]}],
            "La exposición HTTPS debe quedar en el loopback reservado")
    options = config.get("options", {})
    require(options.get("kubeconfig") == {"updateDefaultKubeconfig": False, "switchCurrentContext": False},
            "La creación debe conservar intacto el kubeconfig habitual")
    require(options.get("runtime", {}).get("serversMemory") == "4g", "Se esperaba el límite de 4 GiB por servidor")


def issues(cpu, total, available, disk, cluster_exists, busy_ports):
    blockers = []
    if cpu < 8:
        blockers.append("menos de 8 vCPU disponibles")
    if total < 15 * GIB or available < 12 * GIB:
        blockers.append("RAM insuficiente: equipo nominal de 16 GiB con al menos 12 GiB disponibles")
    if disk < 50 * GIB:
        blockers.append("menos de 50 GiB libres en el filesystem de Docker")
    if cluster_exists:
        blockers.append(f"el nombre {CLUSTER} ya está en uso")
    if busy_ports:
        blockers.append("puertos de loopback ocupados: " + ", ".join(map(str, busy_ports)))
    return blockers


def preflight(path):
    check_config(yaml.safe_load(path.read_text()))
    env = local_docker()
    info = json.loads(run("docker", "info", "--format", "{{json .}}", env=env))
    require(info["OSType"] == "linux", "Se requiere Docker Linux")
    memory = {}
    for line in Path("/proc/meminfo").read_text().splitlines():
        key, value = line.split(":", 1)
        if key in {"MemAvailable", "MemTotal"}:
            memory[key] = int(value.split()[0]) * 1024
    cpu = min(info["NCPU"], len(os.sched_getaffinity(0)))
    total = min(info["MemTotal"], memory["MemTotal"])
    available = memory["MemAvailable"]
    disk = shutil.disk_usage(info["DockerRootDir"]).free
    clusters = json.loads(run("k3d", "cluster", "list", "-o", "json", env=env))
    busy = []
    for port in (API_PORT, HTTPS_PORT):
        with socket.socket() as sock:
            try:
                sock.bind(("127.0.0.1", port))
            except OSError:
                busy.append(port)
    print(f"vCPU={cpu}, RAM total={total / GIB:.1f} GiB, RAM disponible={available / GIB:.1f} GiB, "
          f"disco Docker libre={disk / GIB:.1f} GiB")
    blockers = issues(cpu, total, available, disk, any(c["name"] == CLUSTER for c in clusters), busy)
    require(not blockers, "Preflight rechazado: " + "; ".join(blockers))
    print("Preflight aprobado para el plano de control aislado")


def poll(check, timeout, name):
    deadline = monotonic() + timeout
    while True:
        try:
            return check()
        except (CheckFailed, subprocess.TimeoutExpired) as error:
            if monotonic() >= deadline:
                raise CheckFailed(f"{name}: {error}") from error
        sleep(2)


class Lab:
    def __init__(self, kubeconfig, etcdctl):
        require(kubeconfig.is_file() and not kubeconfig.is_symlink() and not kubeconfig.stat().st_mode & 0o077,
                "Usa el kubeconfig privado del laboratorio, con permisos 0600")
        require(not kubeconfig.resolve().is_relative_to(REPO), "El kubeconfig debe estar fuera de Git")
        require(etcdctl.is_file() and os.access(etcdctl, os.X_OK), "Se requiere un etcdctl verificado y ejecutable")
        self.env = local_docker()
        self.kubeconfig = str(kubeconfig.resolve())
        self.binary = str(etcdctl.resolve())
        self.nonce = uuid4().hex[:12]
        self.tool_path = f"/tmp/parcial3-etcdctl-{self.nonce}"
        self.marker = f"quorum-{self.nonce}"
        self.copied = []

    def kube(self, *args, **kwargs):
        return run("kubectl", "--kubeconfig", self.kubeconfig, "--context", CONTEXT, "--request-timeout=8s",
                   *args, **kwargs)

    def docker(self, *args):
        return run("docker", *args, env=self.env, timeout=20)

    def container_running(self, node):
        result = self.docker("inspect", "--format",
                             '{{index .Config.Labels "k3d.cluster"}} {{index .Config.Labels "k3d.role"}} {{.State.Running}}',
                             node).split()
        require(len(result) == 3 and result[:2] == [CLUSTER, "server"], f"Contenedor fuera del laboratorio: {node}")
        return result[2] == "true"

    def guard(self):
        config = json.loads(self.kube("config", "view", "--minify", "-o", "json"))
        require(config["current-context"] == CONTEXT and len(config["clusters"]) == len(config["users"]) == 1,
                "El kubeconfig no corresponde al contexto aislado")
        cluster = config["clusters"][0]["cluster"]
        require(cluster["server"] == f"https://127.0.0.1:{API_PORT}" and not cluster.get("insecure-skip-tls-verify"),
                "Se requiere el endpoint HTTPS verificado del laboratorio")
        require(not ({"exec", "auth-provider"} & config["users"][0]["user"].keys()),
                "El kubeconfig del laboratorio debe usar certificado local")
        self.ready_nodes()
        namespace = json.loads(self.kube("get", "namespace", NAMESPACE, "-o", "json"))
        require(namespace["metadata"].get("labels", {}).get("parcial3.lab/quorum") == "isolated",
                f"Falta la etiqueta de participación explícita en {NAMESPACE}")

    def ready_nodes(self):
        nodes = json.loads(self.kube("get", "nodes", "-o", "json"))["items"]
        require({node["metadata"]["name"] for node in nodes} == set(NODES), "Los nombres de los tres nodos no coinciden")
        for node in nodes:
            name = node["metadata"]["name"]
            require("node-role.kubernetes.io/etcd" in node["metadata"].get("labels", {}), f"{name} carece de rol etcd")
            require(any(x["type"] == "Ready" and x["status"] == "True" for x in node["status"]["conditions"]),
                    f"{name} aún no está Ready")
            require(self.container_running(name), f"{name} no está en ejecución")

    @contextmanager
    def tools(self):
        try:
            for node in NODES:
                self.docker("cp", self.binary, f"{node}:{self.tool_path}")
                self.copied.append(node)
            yield
        finally:
            for node in self.copied:
                try:
                    if self.container_running(node):
                        self.docker("exec", node, "rm", "-f", self.tool_path)
                except (CheckFailed, subprocess.TimeoutExpired):
                    print(f"Aviso: no se pudo retirar el binario temporal de {node}", file=sys.stderr)

    def etcd(self, node, *args):
        tls = "/var/lib/rancher/k3s/server/tls/etcd"
        return self.docker("exec", node, self.tool_path, "--endpoints=https://127.0.0.1:2379",
                           "--dial-timeout=3s", "--command-timeout=5s",
                           f"--cacert={tls}/server-ca.crt", f"--cert={tls}/client.crt",
                           f"--key={tls}/client.key", *args)

    def write(self, *phases):
        manifest = {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": self.marker},
                    "data": dict.fromkeys(phases, self.nonce)}
        self.kube("-n", NAMESPACE, "apply", "--server-side", "--field-manager", self.marker,
                  "-f", "-", data=json.dumps(manifest))

    def read(self, *phases):
        data = json.loads(self.kube("-n", NAMESPACE, "get", "configmap", self.marker, "-o", "json"))["data"]
        require(all(data.get(phase) == self.nonce for phase in phases), "La lectura no conserva todos los marcadores")

    def switch(self, action, node):
        require(node in NODES, "El nodo no pertenece al laboratorio")
        self.container_running(node)
        run("k3d", "node", action, node, env=self.env, timeout=45)


def inspect_quorum(lab, nodes, expected=None):
    membership = json.loads(lab.etcd(nodes[0], "member", "list", "-w", "json"))
    members = {member["ID"] for member in membership["members"] if not member.get("isLearner")}
    cluster_id = membership["header"]["cluster_id"]
    require(len(members) == len(membership["members"]) == 3, "Se requieren tres miembros votantes")
    identity = (cluster_id, members)
    if expected is not None:
        require(identity == expected, "Cambió la identidad o membresía del clúster etcd")
    ids = {}
    leaders = set()
    for node in nodes:
        lab.etcd(node, "endpoint", "health")
        status = json.loads(lab.etcd(node, "endpoint", "status", "-w", "json"))[0]["Status"]
        require(status["header"]["cluster_id"] == cluster_id, f"{node} pertenece a otro etcd")
        ids[status["header"]["member_id"]] = node
        leaders.add(status["leader"])
    require(len(ids) == len(nodes) and ids.keys() <= members, "Los endpoints no son miembros distintos del clúster")
    require(len(leaders) == 1 and next(iter(leaders)) in ids, "No hay un líder común entre los miembros sanos")
    return identity, ids[next(iter(leaders))]


def exercise(lab, inject_failure):
    lab.guard()
    with lab.tools():
        identity, leader = inspect_quorum(lab, NODES)
        print(f"Tres miembros votantes sanos; líder: {leader}", flush=True)
        if not inject_failure:
            return
        lab.write("before")
        lab.read("before")
        _, current_leader = inspect_quorum(lab, NODES, identity)
        require(current_leader == leader, "El liderazgo cambió antes del fallo; detener el ensayo")
        survivors = tuple(node for node in NODES if node != leader)
        started = monotonic()
        try:
            lab.switch("stop", leader)
            require(not lab.container_running(leader), "El líder original sigue en ejecución")

            def degraded():
                _, elected = inspect_quorum(lab, survivors, identity)
                lab.read("before")
                lab.write("before", "during")
                lab.read("before", "during")
                return elected

            elected = poll(degraded, 60, "Quorum durante la pérdida del líder")
            print(f"Dos miembros sanos; líder elegido: {elected}; escritura verificada en {monotonic() - started:.1f} s")
        finally:
            if not lab.container_running(leader):
                lab.switch("start", leader)
        returned = monotonic()
        poll(lab.ready_nodes, 180, "Retorno de los tres nodos")
        poll(lambda: inspect_quorum(lab, NODES, identity), 60, "Retorno del miembro etcd")
        lab.read("before", "during")
        lab.write("before", "during", "after")
        lab.read("before", "during", "after")
        print(f"Tres miembros recuperados en {monotonic() - returned:.1f} s; evidencia: {NAMESPACE}/{lab.marker}")


@contextmanager
def exclusive():
    path = f"/tmp/{CLUSTER}-quorum.lock"
    descriptor = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise CheckFailed("Ya hay otro ensayo de quorum en este host") from error
        yield


def interrupt(_signal, _frame):
    raise KeyboardInterrupt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    check = commands.add_parser("preflight", help="Check host and rendered configuration without creating resources")
    check.add_argument("--config", type=Path, required=True)
    quorum = commands.add_parser("quorum", help="Check only the explicitly marked isolated lab")
    quorum.add_argument("--kubeconfig", type=Path, required=True)
    quorum.add_argument("--etcdctl", type=Path, required=True)
    quorum.add_argument("--inject-failure", action="store_true", help="Stop and restart only the isolated lab leader")
    args = parser.parse_args()
    signal.signal(signal.SIGTERM, interrupt)
    try:
        if args.command == "preflight":
            preflight(args.config)
        else:
            with exclusive():
                exercise(Lab(args.kubeconfig, args.etcdctl), args.inject_failure)
    except (CheckFailed, OSError, ValueError, subprocess.TimeoutExpired) as error:
        parser.exit(1, f"{error}\n")
    except KeyboardInterrupt:
        parser.exit(130, "Ensayo interrumpido; comprueba los tres nodos del laboratorio.\n")


if __name__ == "__main__":
    main()
