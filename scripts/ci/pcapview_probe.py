"""Checks a running pcapview container (ADR-0107): sharkd answers over its socket on a fixture of DNS and HTTP over TCP.

usage: pcapview_probe.py <socket>   (the capture is /captures/a.cap inside the container)
"""
import json
import socket
import sys

s = socket.socket(socket.AF_UNIX)
s.settimeout(30)
s.connect(sys.argv[1])
f = s.makefile("rwb")


def call(i, method, params=None):
    req = {"jsonrpc": "2.0", "id": i, "method": method}
    if params:
        req["params"] = params
    f.write((json.dumps(req) + "\n").encode())
    f.flush()
    return json.loads(f.readline())


def need(cond, what):
    if not cond:
        sys.exit("pcapview: " + what)


need(call(1, "load", {"file": "/captures/a.cap"}).get("result", {}).get("status") == "OK", "load failed")
need(call(2, "status")["result"]["frames"] == 8, "the fixture does not have 8 frames")
rows = call(3, "frames", {"filter": "dns"})["result"]
need(len(rows) == 2 and rows[0]["c"][4] == "DNS", "the dns filter found the wrong frames")
frame = call(4, "frame", {"frame": 7, "proto": True, "bytes": True})["result"]
need(frame["tree"][0]["l"].startswith("Frame 7") and frame["bytes"], "no dissection of frame 7")
need("error" in call(5, "check", {"filter": "tcp.port=="}), "a bad display filter was accepted")
need(len(call(6, "follow", {"follow": "TCP", "filter": "tcp.stream eq 0"})["result"]["payloads"]) == 2, "follow found no stream")
print("pcapview: ok")
