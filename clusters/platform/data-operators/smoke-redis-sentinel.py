#!/usr/bin/env python3
"""Exercise real Redis Sentinel and AOF with temporary loopback processes."""

import argparse
from contextlib import ExitStack
from pathlib import Path
import socket
import subprocess
from tempfile import TemporaryDirectory
from time import monotonic, sleep
from uuid import uuid4


def ports(count):
    with ExitStack() as stack:
        sockets = [stack.enter_context(socket.socket()) for _ in range(count)]
        for endpoint in sockets:
            endpoint.bind(("127.0.0.1", 0))
        return [endpoint.getsockname()[1] for endpoint in sockets]


def stop(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=5)


def wait_for(check, description, budget=35):
    deadline = monotonic() + budget
    while monotonic() < deadline:
        try:
            if value := check():
                return value
        except subprocess.SubprocessError:
            pass
        sleep(0.25)
    raise RuntimeError(f"Timed out: {description}")


def exercise(stack, args):
    root = Path(stack.enter_context(TemporaryDirectory(prefix="parcial3-sentinel-")))
    primary, *replicas, s1, s2, s3 = ports(6)
    sentinels = (s1, s2, s3)
    group = "parcial3-smoke"
    key = f"smoke:{uuid4().hex}"

    def cli(port, *command):
        return subprocess.check_output(
            [args.cli, "--raw", "-h", "127.0.0.1", "-p", str(port), *command],
            stderr=subprocess.DEVNULL, text=True, timeout=2,
        ).strip()

    def start(port, options, sentinel=False):
        directory = root / str(port)
        directory.mkdir(exist_ok=True)
        config = directory / "redis.conf"
        config.write_text(f'bind 127.0.0.1\nport {port}\ndir "{directory}"\n' + options)
        command = [args.server, str(config)]
        if sentinel:
            command.append("--sentinel")
        log = stack.enter_context((directory / "redis.log").open("ab"))
        process = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT)
        stack.callback(stop, process)
        wait_for(
            lambda: process.poll() is None and
            f"process_id:{process.pid}" in cli(port, "INFO", "server").splitlines(),
            f"Redis process on port {port}", budget=8,
        )
        return process

    def redis(port, upstream=None):
        options = 'save ""\nappendonly yes\nappendfsync always\nmaxmemory 32mb\n'
        if upstream:
            options += f"replicaof 127.0.0.1 {upstream}\n"
        return start(port, options)

    leader = redis(primary)
    for replica in replicas:
        redis(replica, primary)
    watchers = [
        start(port, f"sentinel monitor {group} 127.0.0.1 {primary} 2\n"
              f"sentinel down-after-milliseconds {group} 1500\n"
              f"sentinel failover-timeout {group} 10000\n", sentinel=True)
        for port in sentinels
    ]
    wait_for(lambda: all(cli(port, "SENTINEL", "CKQUORUM", group).startswith("OK 3 ")
                         for port in sentinels), "three Sentinels agree")
    if cli(primary, "SET", key, "before") != "OK":
        raise RuntimeError("Initial write failed")
    wait_for(lambda: all(cli(port, "GET", key) == "before" for port in replicas),
             "both replicas read the initial marker")
    print("3 Sentinels report quorum; both replicas read the initial marker", flush=True)

    def elected():
        views = [cli(port, "SENTINEL", "GET-MASTER-ADDR-BY-NAME", group) for port in sentinels]
        for replica in replicas:
            if all(view == f"127.0.0.1\n{replica}" for view in views):
                if cli(replica, "ROLE").splitlines()[0] == "master":
                    return replica
        return None

    stop(leader)
    promoted = wait_for(elected, "Sentinels promote a different master")
    if cli(promoted, "GET", key) != "before" or cli(promoted, "SET", key, "after") != "OK":
        raise RuntimeError("Promoted Redis failed to preserve the marker or accept a new write")
    print("Primary stopped; Sentinels elected a replica that read and updated the marker", flush=True)

    # Restart with the original configuration and let Sentinel reconfigure it.
    redis(primary)
    wait_for(lambda: f"master_port:{promoted}" in cli(primary, "INFO", "replication").splitlines()
             and cli(primary, "GET", key) == "after", "former primary becomes a caught-up replica")
    print("Former primary rejoined as a replica and read the new marker", flush=True)

    for watcher in watchers:
        stop(watcher)
    # Shut down just the elected lab instance and reuse its temporary data directory.
    cli(promoted, "SHUTDOWN", "NOSAVE")
    redis(promoted)
    if cli(promoted, "GET", key) != "after":
        raise RuntimeError("AOF restart did not preserve the confirmed write")
    print("Promoted instance restarted from AOF and preserved the confirmed write", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server", required=True)
    parser.add_argument("--cli", required=True)
    with ExitStack() as stack:
        exercise(stack, parser.parse_args())
    print("Temporary processes and data cleaned up")


if __name__ == "__main__":
    main()
