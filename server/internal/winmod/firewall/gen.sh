#!/usr/bin/env bash
# Builds scripts/<action>.ps1 and pins.go for the Windows firewall module from src/ (ADR-0089, FW0).
# A script is: src/head.txt (or src/<action>.head when that exists), then the lib.txt and foreign.txt fragments src/uses.txt
# lists for it (plain concatenation), then src/<action>.body. Two names in a uses line are not fragments: "@hostrun" puts hostrun's
# library and keep-or-revert code in front (through prefix.py), and "@runner" puts the pinned runner file in front as constants (FW1b).
# The runner (runner/firewall-revert.txt, the file the SYSTEM task runs to put a change back) is built from src/runner_head.txt of
# hostrun, hostrun's library, the fragments of the "runner" line of uses.txt, and hostrun's runner_tail.txt. The generated files are what the server embeds and pins; edit
# src/ and run this, and review the pins.go diff: a changed pin is a changed script.
#
#   ./gen.sh           write the files
#   ./gen.sh --check   write nothing; fail when a committed file differs from what src/ builds (the CI check)
set -euo pipefail
cd "$(dirname "$0")"

mode=write
if [ "${1:-}" = "--check" ]; then mode=check; elif [ -n "${1:-}" ]; then echo "usage: gen.sh [--check]" >&2; exit 2; fi

out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
mkdir -p "$out/scripts"

python3 -I - "$out" <<'PY'
import base64, glob, hashlib, os, re, subprocess, sys
out = sys.argv[1]
head = open("src/head.txt", newline="").read()
frags = {}
for src in ("src/lib.txt", "src/foreign.txt"):
    key = None
    for line in open(src, newline="").read().splitlines(keepends=True):
        m = re.match(r"#@@ (\S+)\n$", line)
        if m:
            key = m.group(1)
            if key in frags:
                sys.exit("duplicate fragment " + key)
            frags[key] = ""
        elif key is None:
            sys.exit(src + ": text before the first #@@ line")
        else:
            frags[key] += line
hr = "../hostrun/"
def prefixed(text):
    return subprocess.run(["python3", "-I", hr + "prefix.py"], input=text.encode(), stdout=subprocess.PIPE, check=True).stdout.decode()
change = open(hr + "src/change.txt", newline="").read()
# Keep's "persist" block (a script block a module may run while the change is kept) is a dynamic command, which the AST check bans in a
# catalogue script. The firewall never gives one (keep passes $null), so its library carries no such line.
persist = "        if ($null -ne $Persist) { try { $null = & $Persist $e } catch { $reason = 'persist_failed' } }\n"
if persist not in change:
    sys.exit("hostrun change.txt no longer has the persist line gen.sh removes")
hostrun = prefixed(open(hr + "src/lib.txt", newline="").read() + "\n" + change.replace(persist, ""))
uses = {}
for line in open("src/uses.txt").read().splitlines():
    if not line.strip() or line.startswith("#"):
        continue
    name, _, rest = line.partition(":")
    uses[name.strip()] = rest.split()
names = sorted(os.path.basename(p)[:-5] for p in glob.glob("src/*.body"))
for u in uses:
    if u not in names and u != "runner":
        sys.exit("uses.txt names a script with no body: " + u)

def pieces(wanted):
    out = []
    for f in wanted:
        if f in ("@hostrun", "@runner"):
            continue
        if f not in frags:
            sys.exit("unknown fragment " + f)
        out.append(frags[f])
    return "".join(out)

# The runner file: what the SYSTEM task runs to put a change back. Its text is pinned by the SHA-256 of its bytes, which each script
# that arms a change carries as a constant.
runner = (open(hr + "src/runner_head.txt", newline="").read() + hostrun + "\n" + pieces(uses.get("runner", [])) + "\n"
          + open(hr + "src/runner_tail.txt", newline="").read())
if "\r" in runner:
    sys.exit("the runner has a carriage return")
runner_bytes = runner.encode()
os.makedirs(out + "/runner")
with open(out + "/runner/firewall-revert.txt", "wb") as fh:
    fh.write(runner_bytes)
runner_block = ("$ChangeRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('%s'))\n$ChangeRunSha = '%s'\n"
                % (base64.b64encode(runner_bytes).decode(), hashlib.sha256(runner_bytes).hexdigest()))

pins = []
for n in names:
    wanted = uses.get(n, [])
    own_head = "src/%s.head" % n
    parts = [open(own_head, newline="").read() if os.path.exists(own_head) else head]
    if "@hostrun" in wanted:
        parts.append(hostrun + "\n")
    parts.append(pieces(wanted))
    if "@runner" in wanted:
        parts.append(runner_block)
    parts.append(open("src/%s.body" % n, newline="").read())
    data = "".join(parts).encode()
    with open("%s/scripts/%s.ps1" % (out, n), "wb") as fh:
        fh.write(data)
    pins.append((n, hashlib.sha256(data).hexdigest()))
with open(out + "/pins.go", "w") as fh:
    fh.write("package firewall\n\nvar pins = map[string]string{\n")
    for n, h in pins:
        fh.write('\t"%s": "%s",\n' % (n, h))
    fh.write("}\n")
PY
gofmt -w "$out/pins.go"

if [ "$mode" = check ]; then
  bad=0
  diff -r scripts "$out/scripts" >/dev/null 2>&1 || { echo "gen.sh --check: scripts/ differs from src/; run server/internal/winmod/firewall/gen.sh" >&2; bad=1; }
  diff -r runner "$out/runner" >/dev/null 2>&1 || { echo "gen.sh --check: runner/ differs from src/; run server/internal/winmod/firewall/gen.sh" >&2; bad=1; }
  diff pins.go "$out/pins.go" >/dev/null 2>&1 || { echo "gen.sh --check: pins.go differs from src/; run server/internal/winmod/firewall/gen.sh" >&2; bad=1; }
  exit "$bad"
fi
rm -rf scripts runner
mv "$out/scripts" scripts
mv "$out/runner" runner
cp "$out/pins.go" pins.go
