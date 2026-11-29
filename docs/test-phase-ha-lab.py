#!/usr/bin/env python3
"""Test quorum decisions and failure recovery without a Kubernetes cluster."""

from contextlib import ExitStack, nullcontext
import json
import os
from pathlib import Path
import runpy
import socket
import subprocess
from tempfile import TemporaryDirectory
from time import monotonic
from uuid import uuid4
from unittest import TestCase, main, skipUnless
from unittest.mock import patch

lab = runpy.run_path(str(Path(__file__).with_name("phase-ha-lab.py")))
nodes = lab["NODES"]


class SimulatedLab:
    def __init__(self):
        self.marker = "test"
        self.active = set(nodes)
        self.leader = nodes[0]
        self.operations = []
        self.markers = set()
        self.fail_on_write = False
        self.foreign = None

    def guard(self):
        pass

    def tools(self):
        return nullcontext()

    def ready_nodes(self):
        if self.active != set(nodes):
            raise lab["CheckFailed"]("node unavailable")

    def container_running(self, node):
        return node in self.active

    def etcd(self, node, action, operation, *_args):
        if node not in self.active:
            raise lab["CheckFailed"]("endpoint unavailable")
        if action == "member":
            return json.dumps({"header": {"cluster_id": 99}, "members": [{"ID": id_} for id_ in (1, 2, 3)]})
        if operation == "health":
            return "healthy"
        return json.dumps([{"Status": {
            "header": {"cluster_id": 42 if node == self.foreign else 99, "member_id": nodes.index(node) + 1},
            "leader": nodes.index(self.leader) + 1,
        }}])

    def switch(self, action, node):
        self.operations.append((action, node))
        if action == "stop":
            self.active.remove(node)
            self.leader = min(self.active)
        else:
            self.active.add(node)

    def write(self, *phases):
        if self.fail_on_write and "during" in phases:
            raise lab["CheckFailed"]("API write unavailable")
        self.markers = set(phases)

    def read(self, *phases):
        if not set(phases) <= self.markers:
            raise lab["CheckFailed"]("missing marker")


class LabTests(TestCase):
    def test_current_resource_profile_rejected(self):
        gib = lab["GIB"]
        self.assertEqual(len(lab["issues"](4, 9*gib, 5*gib, 27*gib, False, [])), 3)
        self.assertEqual(lab["issues"](8, 16*gib, 12*gib, 50*gib, False, []), [])
        self.assertEqual(len(lab["issues"](8, 16*gib, 12*gib, 50*gib, True, [19443])), 2)

    def test_baseline_does_not_stop_or_write(self):
        target = SimulatedLab()
        lab["exercise"](target, False)
        self.assertEqual(target.operations, [])
        self.assertFalse(target.markers)

    def test_leader_loss_and_return(self):
        target = SimulatedLab()
        lab["exercise"](target, True)
        self.assertEqual(target.operations, [("stop", nodes[0]), ("start", nodes[0])])
        self.assertEqual(target.markers, {"before", "during", "after"})
        self.assertEqual(target.active, set(nodes))

    def test_failed_write_restarts_the_original_leader(self):
        target = SimulatedLab()
        target.fail_on_write = True
        with patch.dict(lab["exercise"].__globals__, poll=lambda check, *_args: check()):
            with self.assertRaisesRegex(lab["CheckFailed"], "API write unavailable"):
                lab["exercise"](target, True)
        self.assertEqual(target.operations, [("stop", nodes[0]), ("start", nodes[0])])
        self.assertEqual(target.active, set(nodes))

    def test_switch_rejects_the_live_dev_node(self):
        target = lab["Lab"].__new__(lab["Lab"])
        with self.assertRaisesRegex(lab["CheckFailed"], "no pertenece al laboratorio"):
            target.switch("stop", "k3d-parcial3-dev-server-0")

    def test_rejects_endpoint_from_different_cluster(self):
        target = SimulatedLab()
        target.foreign = nodes[1]
        with self.assertRaisesRegex(lab["CheckFailed"], "pertenece a otro etcd"):
            lab["exercise"](target, True)
        self.assertEqual(target.operations, [])


@skipUnless(os.environ.get("PHASE8_ETCD_BIN") and os.environ.get("PHASE8_ETCDCTL_BIN"),
            "set the paths to local etcd and etcdctl binaries")
class LoopbackEtcdTests(TestCase):
    def test_live_election_writes_and_member_return(self):
        etcd = str(Path(os.environ["PHASE8_ETCD_BIN"]).resolve())
        etcdctl = str(Path(os.environ["PHASE8_ETCDCTL_BIN"]).resolve())
        with ExitStack() as sockets:
            ports = []
            for _ in range(6):
                listener = sockets.enter_context(socket.socket())
                listener.bind(("127.0.0.1", 0))
                ports.append(listener.getsockname()[1])
        endpoints = {name: f"http://127.0.0.1:{port}" for name, port in zip(nodes, ports[:3])}
        peers = {name: f"http://127.0.0.1:{port}" for name, port in zip(nodes, ports[3:])}
        members = ",".join(f"{name}={peers[name]}" for name in nodes)
        token = uuid4().hex

        class Loopback:
            def etcd(self, node, *commands):
                return lab["run"](etcdctl, f"--endpoints={endpoints[node]}",
                                  "--dial-timeout=2s", "--command-timeout=4s", *commands)

        adapter = Loopback()
        with TemporaryDirectory(prefix="parcial3-etcd-loopback-") as temp, ExitStack() as stack:
            processes = {}
            log_dir = Path(temp)

            def stop(process):
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()

            def start(node):
                log = stack.enter_context((log_dir / f"{node}.log").open("a"))
                process = subprocess.Popen([
                    etcd, "--name", node, "--data-dir", str(log_dir / node),
                    "--listen-client-urls", endpoints[node], "--advertise-client-urls", endpoints[node],
                    "--listen-peer-urls", peers[node], "--initial-advertise-peer-urls", peers[node],
                    "--initial-cluster", members, "--initial-cluster-token", token,
                ], stdout=log, stderr=subprocess.STDOUT)
                stack.callback(stop, process)
                processes[node] = process

            for node in nodes:
                start(node)
            identity, leader = lab["poll"](lambda: lab["inspect_quorum"](adapter, nodes), 20, "baseline")
            adapter.etcd(leader, "put", "/before", "baseline")
            loss = monotonic()
            stop(processes[leader])
            survivors = tuple(node for node in nodes if node != leader)
            _, elected = lab["poll"](
                lambda: lab["inspect_quorum"](adapter, survivors, identity), 20, "election"
            )
            self.assertNotEqual(elected, leader)
            adapter.etcd(elected, "put", "/during", "quorum")
            self.assertEqual(adapter.etcd(elected, "get", "/before", "--print-value-only").strip(), "baseline")
            write_seconds = monotonic() - loss
            start(leader)
            lab["poll"](lambda: lab["inspect_quorum"](adapter, nodes, identity), 20, "rejoin")
            self.assertEqual(adapter.etcd(leader, "get", "/during", "--print-value-only").strip(), "quorum")
            adapter.etcd(leader, "put", "/after", "rejoined")
            print(f"etcd real en loopback: 3 → 2 → 3, escritura en {write_seconds:.1f} s, mismos miembros")


if __name__ == "__main__":
    main()
