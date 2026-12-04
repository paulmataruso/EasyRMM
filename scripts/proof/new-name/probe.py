import os, subprocess, time, json
from lib import *

DSN = os.environ.get("PROOF_DSN") or "postgres://postgres:easyrmm-test-only@127.0.0.1:%s/easyrmm_proof?sslmode=disable" % os.environ.get("PROOF_PG_PORT", "55923")


def sql(q):
    return subprocess.run(["psql", DSN, "-At", "-F", "|", "-c", q], capture_output=True, text=True).stdout.strip()


def device():
    return sql("select name, agent_last_origin, agent_move_capable, extract(epoch from now()-agent_last_seen_at)::int from devices limit 1")


def agent_server():
    r = subprocess.run(["docker", "exec", "nn923-agent", "/opt/bin/easyrmm-agent", "status"], capture_output=True, text=True)
    return r.stdout.strip()[:600]


def contact(label, expect_origin=None, wait=90):
    """Wait until the agent has checked in again (after this call began), report where."""
    start = time.time()
    t0 = int(sql("select extract(epoch from agent_last_seen_at)::bigint from devices limit 1") or 0)
    deadline = start + wait
    while time.time() < deadline:
        row = device().split("|")
        seen_ago = int(row[3])
        origin = row[1]
        if int(sql("select extract(epoch from agent_last_seen_at)::bigint from devices limit 1")) > t0 and (expect_origin is None or origin.startswith(expect_origin)):
            print(f"[{label}] agent in contact: last origin {origin}, seen {seen_ago}s ago, move-capable={row[2]}")
            return True
        time.sleep(2)
    print(f"[{label}] NOT in contact as expected after {wait}s: {device()}")
    return False
