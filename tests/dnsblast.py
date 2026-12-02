#!/usr/bin/env python3
"""Send DNS queries over UDP, each from its own socket (its own source port),
like many clients at once. Every query is a new 4-tuple, so on the server it
is a new conntrack entry unless DNS is NOTRACKed.

  dnsblast.py SERVER COUNT RATE NAME_TEMPLATE [TIMEOUT] [MAXOPEN]

NAME_TEMPLATE has {r} for a random label, e.g. "{r}.example.com".
Prints a JSON summary: sent, answered (by rcode), timeouts, send errors.
"""
import json, os, random, select, socket, string, struct, sys, time

server, count, rate, template = sys.argv[1], int(sys.argv[2]), float(sys.argv[3]), sys.argv[4]
timeout = float(sys.argv[5]) if len(sys.argv) > 5 else 3.0
maxopen = int(sys.argv[6]) if len(sys.argv) > 6 else 900
qtypes = {"A": 1, "AAAA": 28}
qtype = qtypes[os.environ.get("QTYPE", "A")]


def query(name, qid):
    hdr = struct.pack(">HHHHHH", qid, 0x0100, 1, 0, 0, 0)
    q = b"".join(bytes([len(p)]) + p.encode() for p in name.rstrip(".").split(".")) + b"\0"
    return hdr + q + struct.pack(">HH", qtype, 1)


def rlabel():
    return "".join(random.choice(string.ascii_lowercase + string.digits) for _ in range(12))


poll = select.poll()
open_ = {}  # fd -> (sock, qid, deadline)
rcodes, timeouts, senderr, sent = {}, 0, 0, 0
interval = 1.0 / rate
start = time.monotonic()
next_send = start
lat = []

while sent < count or open_:
    now = time.monotonic()
    while sent < count and now >= next_send and len(open_) < maxopen:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.setblocking(False)
        qid = random.randrange(65536)
        try:
            s.sendto(query(template.format(r=rlabel()), qid), (server, 53))
            poll.register(s.fileno(), select.POLLIN)
            open_[s.fileno()] = (s, qid, now + timeout, now)
        except OSError:
            senderr += 1
            s.close()
        sent += 1
        next_send += interval
    wait = max(0, min(next_send - now, 0.05)) if sent < count else 0.05
    for fd, _ in poll.poll(wait * 1000):
        s, qid, _, t0 = open_.pop(fd)
        poll.unregister(fd)
        try:
            data = s.recv(4096)
            rc = data[3] & 0x0F
            name = {0: "NOERROR", 2: "SERVFAIL", 3: "NXDOMAIN", 5: "REFUSED"}.get(rc, str(rc))
            rcodes[name] = rcodes.get(name, 0) + 1
            lat.append(time.monotonic() - t0)
        except OSError:
            senderr += 1
        s.close()
    now = time.monotonic()
    for fd in [fd for fd, v in open_.items() if v[2] < now]:
        s = open_.pop(fd)[0]
        poll.unregister(fd)
        s.close()
        timeouts += 1

lat.sort()
print(json.dumps({
    "server": server, "sent": sent, "secs": round(time.monotonic() - start, 1),
    "answered": rcodes, "timeouts": timeouts, "send_errors": senderr,
    "p50_ms": round(lat[len(lat) // 2] * 1000, 1) if lat else None,
    "p99_ms": round(lat[int(len(lat) * 0.99)] * 1000, 1) if lat else None,
}))
