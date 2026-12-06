#!/usr/bin/env bash
# Builds scripts/<action>.ps1 and pins.go for the Windows firewall module from src/ (ADR-0089, FW0).
# A script is: src/head.txt, then the lib.txt fragments src/uses.txt lists for it (plain concatenation; the hostrun
# prefix.py comes later), then src/<action>.body. The generated files are what the server embeds and pins; edit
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
import glob, hashlib, os, re, sys
out = sys.argv[1]
head = open("src/head.txt", newline="").read()
frags, key = {}, None
for line in open("src/lib.txt", newline="").read().splitlines(keepends=True):
    m = re.match(r"#@@ (\S+)\n$", line)
    if m:
        key = m.group(1)
        if key in frags:
            sys.exit("duplicate fragment " + key)
        frags[key] = ""
    elif key is None:
        sys.exit("lib.txt: text before the first #@@ line")
    else:
        frags[key] += line
uses = {}
for line in open("src/uses.txt").read().splitlines():
    if not line.strip() or line.startswith("#"):
        continue
    name, _, rest = line.partition(":")
    uses[name.strip()] = rest.split()
names = sorted(os.path.basename(p)[:-5] for p in glob.glob("src/*.body"))
for u in uses:
    if u not in names:
        sys.exit("uses.txt names a script with no body: " + u)
pins = []
for n in names:
    parts = [head]
    for f in uses.get(n, []):
        if f not in frags:
            sys.exit("%s uses unknown fragment %s" % (n, f))
        parts.append(frags[f])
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
  diff pins.go "$out/pins.go" >/dev/null 2>&1 || { echo "gen.sh --check: pins.go differs from src/; run server/internal/winmod/firewall/gen.sh" >&2; bad=1; }
  exit "$bad"
fi
rm -rf scripts
mv "$out/scripts" scripts
cp "$out/pins.go" pins.go
