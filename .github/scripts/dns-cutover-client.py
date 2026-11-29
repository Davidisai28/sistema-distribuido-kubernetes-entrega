"""Send a new DNS query and an HTTP read for each sample in the cutover."""
import concurrent.futures
import hashlib
from pathlib import Path
import socket
import struct
import sys
import urllib.request

host, port, compose, k3s, digest, raw_weight, output = sys.argv[1:]
weight = int(raw_weight)
question = b"".join(bytes([len(part)]) + part.encode() for part in host.split(".")) + b"\0"
query = struct.pack("!6H", 0x5033, 0, 1, 0, 0, 0) + question + struct.pack("!2H", 1, 1)


def request(_):
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as dns:
        dns.settimeout(3)
        dns.connect(("127.0.0.1", 1053))
        dns.send(query)
        reply = dns.recv(2048)
    ident, flags, questions, answers, _, _ = struct.unpack_from("!6H", reply)
    if ident != 0x5033 or flags & 0xF or questions != 1 or not answers:
        raise ValueError("Invalid authoritative DNS response")
    offset = len(query)
    while not reply[offset] & 0xC0 and reply[offset]:
        offset += reply[offset] + 1
    offset += 2 if reply[offset] & 0xC0 else 1
    record_type, record_class, ttl, size = struct.unpack_from("!2HIH", reply, offset)
    if (record_type, record_class, size) != (1, 1, 4) or ttl != 1:
        raise ValueError("Expected an IPv4 DNS answer with TTL 1")
    address = socket.inet_ntoa(reply[offset + 10:offset + 14])
    if address not in {compose, k3s}:
        raise ValueError("DNS returned an address outside the cutover")
    client = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with client.open(urllib.request.Request(f"http://{address}:{port}/", headers={"Host": host}), timeout=5) as response:
        if response.status != 200 or hashlib.sha256(response.read()).hexdigest() != digest:
            raise ValueError("Catalog content changed during cutover")
    return address


total = 160 if weight in (25, 50) else 25
with concurrent.futures.ThreadPoolExecutor(max_workers=8) as executor:
    results = list(executor.map(request, range(total)))
Path(output).write_text("sample\tip\n" + "".join(f"{i}\t{ip}\n" for i, ip in enumerate(results, 1)))
share = 100 * results.count(k3s) / total
print(f"peso_k3s={weight} porcentaje_observado={share:.2f} respuestas_http_200={total}")
if abs(share - weight) > (13 if weight in (25, 50) else 0):
    raise SystemExit("Observed DNS traffic split exceeded the allowed sampling margin")
