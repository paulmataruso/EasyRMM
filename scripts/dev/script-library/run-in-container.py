#!/usr/bin/env python3
"""Run built-in library scripts for Linux as root in throwaway containers that run systemd, and print what each did.

usage: run-in-container.py CASES.json... [--only KEY_PREFIX] [--manual] [--show] [--image debian|rocky]

Each CASES.json is a file of server/internal/scriptlib/testdata/cases/linux/ (docs/development/script-library.md). Every
case is run on Debian 13 and on Rocky Linux 9 (or on the one --image names), each in a container of its own that is
started for this run and removed when it ends. The containers have systemd and a journal, so they stand in for a small
server; they have no real disks, hardware or kernel of their own, and what a script reports of those is the host's.
"""
import json
import pathlib
import subprocess
import sys

HERE = pathlib.Path(__file__).resolve().parent
LIBRARY = HERE.parents[2] / "server/internal/scriptlib/library/linux"
IMAGES = {
    "debian": ("easyrmm-libtest-debian:local", """FROM debian:13
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends systemd systemd-sysv dbus \
    iproute2 iputils-ping procps cron sudo openssh-server ca-certificates openssl dnsutils util-linux python3 && \
    rm -rf /var/lib/apt/lists/* && systemctl mask getty.target console-getty.service
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
"""),
    "rocky": ("easyrmm-libtest-rocky:local", """FROM rockylinux:9
RUN dnf -y install systemd iproute iputils procps-ng cronie sudo openssh-server ca-certificates openssl bind-utils \
    util-linux python3 && dnf clean all && systemctl mask getty.target console-getty.service
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
"""),
}


def sh(*cmd, text=None, timeout=None):
    return subprocess.run(cmd, input=text, capture_output=True, text=True, timeout=timeout)


def main():
    args = sys.argv[1:]
    if not args or args[0].startswith("--"):
        raise SystemExit(__doc__)
    only = args[args.index("--only") + 1] if "--only" in args else ""
    show = "--show" in args
    images = [args[args.index("--image") + 1]] if "--image" in args else ["debian", "rocky"]
    modes = ("always", "dry", "manual") if "--manual" in args else ("always", "dry")
    cases = []
    for name in args:
        if name.startswith("--"):
            break
        cases += json.loads(pathlib.Path(name).read_text())
    cases = [c for c in cases if c["key"].startswith(only) and c.get("run", "always") in modes]
    if not cases:
        raise SystemExit("no case matches")
    failed = 0
    for image in images:
        tagged, dockerfile = IMAGES[image]
        if sh("docker", "image", "inspect", tagged).returncode != 0:
            print("Building %s, once..." % tagged)
            built = sh("docker", "build", "-q", "-t", tagged, "-", text=dockerfile)
            if built.returncode != 0:
                raise SystemExit("the image could not be built: " + built.stderr[-600:])
        started = sh("docker", "run", "-d", "--rm", "--privileged", "--cgroupns=host", "--tmpfs", "/run", "--tmpfs", "/run/lock",
                     "-v", "/sys/fs/cgroup:/sys/fs/cgroup:rw", "-v", "%s:/library:ro" % LIBRARY, tagged)
        if started.returncode != 0:
            raise SystemExit("the container could not be started: " + started.stderr[-600:])
        box = started.stdout.strip()
        try:
            # Wait until systemd has finished starting, so that a script sees a settled system.
            sh("docker", "exec", box, "bash", "-c", "for i in $(seq 1 60); do s=$(systemctl is-system-running 2>/dev/null); "
               "[ \"$s\" = running ] || [ \"$s\" = degraded ] && break; sleep 1; done")
            for c in cases:
                expect = c.get("expect", [0])
                try:
                    r = sh("docker", "exec", box, "bash", "/library/" + c["file"], *c.get("args", []), timeout=c.get("timeoutSeconds", 120))
                    code, out, err = r.returncode, r.stdout, r.stderr
                except subprocess.TimeoutExpired:
                    code, out, err = "T/O", "", "timed out"
                ok = code in expect and (c.get("stderrOk") or not err.strip())
                failed += 0 if ok else 1
                print("%s %-7s %-46s exit %-4s %4d lines  %s" % ("ok  " if ok else "FAIL", image, c["key"] + (" " + " ".join(c.get("args", [])) if c.get("args") else ""),
                                                               code, len(out.splitlines()), "" if ok else "(expected %s)" % expect))
                if show or not ok:
                    for line in out.rstrip().splitlines()[: (400 if show else 25)]:
                        print("    | " + line.rstrip())
                    for line in err.rstrip().splitlines()[:14]:
                        print("    ! " + line.rstrip())
        finally:
            sh("docker", "kill", box)
    print("%d runs not as expected" % failed if failed else "all runs as expected")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
