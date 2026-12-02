#!/usr/bin/env python3
"""Run built-in library scripts on a Windows test computer as SYSTEM, the way the agent runs them, and print what each did.

usage: run-on-vm.py CASES.json... [--only KEY_PREFIX] [--manual] [--show] [--save RESULTS.json]

Each CASES.json is a file of server/internal/scriptlib/testdata/cases/windows/ (docs/development/script-library.md): a
list of {"key", "file" (path below the library's windows folder), "args": [...], "expect": [exit codes],
"timeoutSeconds", "run"}. Cases marked "always" and "dry" are run; those marked "manual" only with --manual. The computer
is named by WINRM_HOST, WINRM_USER and WINRM_PASS (WinRM with basic authentication, and OpenSSH for copying files): a
computer made for tests, never one in use.
"""
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time

import warnings

import winrm

# pywinrm warns when it cannot read PowerShell's progress records as an error message; they are not one.
warnings.filterwarnings("ignore")

HERE = pathlib.Path(__file__).resolve().parent
LIBRARY = HERE.parents[2] / "server/internal/scriptlib/library/windows"
ROOT = r"C:\EasyRMMLibTest"
TASK = "EasyRMMLibTest"


def main():
    args = sys.argv[1:]
    if not args:
        raise SystemExit(__doc__)
    only = args[args.index("--only") + 1] if "--only" in args else ""
    show = "--show" in args
    save = args[args.index("--save") + 1] if "--save" in args else ""
    modes = ("always", "dry", "manual") if "--manual" in args else ("always", "dry")
    cases = []
    for name in args:
        if name.startswith("--"):
            break
        cases += json.loads(pathlib.Path(name).read_text())
    skipped = [c for c in cases if c.get("run", "always") not in modes and c["key"].startswith(only)]
    cases = [c for c in cases if c["key"].startswith(only) and c.get("run", "always") in modes]
    for c in skipped:
        print("skip %-44s needs a person: %s" % (c["key"], c.get("note", "")))
    if not cases:
        raise SystemExit("no case matches")
    host, user, password = os.environ["WINRM_HOST"], os.environ["WINRM_USER"], os.environ["WINRM_PASS"]

    def ps(script, timeout=120):
        s = winrm.Session(host, auth=(user, password), transport="basic", read_timeout_sec=timeout + 30, operation_timeout_sec=timeout)
        r = s.run_ps(script)
        return r.status_code, r.std_out.decode("utf-8", "replace"), r.std_err.decode("utf-8", "replace")

    with tempfile.TemporaryDirectory() as tmp:
        stage = pathlib.Path(tmp) / "EasyRMMLibTest"
        (stage / "scripts").mkdir(parents=True)
        listed = []
        for i, c in enumerate(cases):
            src = LIBRARY / c["file"]
            flat = "%03d-%s" % (i, src.name)
            shutil.copyfile(src, stage / "scripts" / flat)
            listed.append({"id": "%03d" % i, "key": c["key"], "file": flat, "args": c.get("args", []), "timeoutSeconds": c.get("timeoutSeconds", 120)})
        (stage / "cases.json").write_text(json.dumps(listed))
        shutil.copyfile(HERE / "harness.ps1", stage / "harness.ps1")
        archive = shutil.make_archive(str(pathlib.Path(tmp) / "libtest"), "zip", tmp, "EasyRMMLibTest")
        code, out, err = ps(f"schtasks.exe /End /TN {TASK} 2>&1 | Out-Null; Remove-Item -Recurse -Force '{ROOT}' -ErrorAction SilentlyContinue; "
                            f"Remove-Item -Force 'C:\\Users\\{user}\\libtest.zip' -ErrorAction SilentlyContinue; 'clean'")
        if "clean" not in out:
            raise SystemExit("could not clean the test folder: " + err[:300])
        subprocess.run(["sshpass", "-p", password, "scp", "-q", "-o", "StrictHostKeyChecking=no", archive, f"{user}@{host}:C:/Users/{user}/libtest.zip"],
                       check=True, stderr=subprocess.DEVNULL)
    budget = sum(c.get("timeoutSeconds", 120) for c in cases) + 60
    command = (f"powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File {ROOT}\\harness.ps1 -Root {ROOT}")
    code, out, err = ps(
        f"Expand-Archive -Path 'C:\\Users\\{user}\\libtest.zip' -DestinationPath 'C:\\' -Force; "
        f"schtasks.exe /Create /F /TN {TASK} /RU SYSTEM /RL HIGHEST /SC ONCE /ST 00:00 /TR \"{command}\" | Out-Null; "
        f"schtasks.exe /Run /TN {TASK} | Out-Null; 'started'")
    if "started" not in out:
        raise SystemExit("could not start the harness: " + (out + err)[:400])
    deadline = time.time() + budget
    while True:
        time.sleep(4)
        try:
            code, out, err = ps(f"Test-Path '{ROOT}\\done.txt'", 60)
        except Exception:
            # A script that restarts the computer, or the network, takes the connection with it.
            out = ""
        if "True" in out:
            break
        if time.time() > deadline:
            raise SystemExit("the harness did not finish in %d seconds" % budget)
    code, out, err = ps(f"schtasks.exe /Delete /F /TN {TASK} | Out-Null; [Convert]::ToBase64String([IO.File]::ReadAllBytes('{ROOT}\\results.json'))", 120)
    import base64
    raw = base64.b64decode(out.strip())
    results = json.loads(raw.decode("utf-8-sig"))
    if isinstance(results, dict):
        results = [results]
    by_id = {r["id"]: r for r in results}
    failed = 0
    for i, c in enumerate(cases):
        r = by_id.get("%03d" % i)
        expect = c.get("expect", [0])
        ok = r is not None and not r["timedOut"] and r["exit"] in expect and not (r["stderr"] or "").strip() or (
            r is not None and not r["timedOut"] and r["exit"] in expect and c.get("stderrOk"))
        failed += 0 if ok else 1
        r = r or {"exit": None, "timedOut": False, "seconds": 0, "outLines": 0, "stdout": "", "stderr": "no result"}
        print("%s %-44s exit %-4s %5.1fs %4d lines  %s" % ("ok  " if ok else "FAIL", c["key"] + (" " + " ".join(c.get("args", [])) if c.get("args") else ""),
                                                        "T/O" if r["timedOut"] else r["exit"], r["seconds"], r["outLines"], "" if ok else "(expected %s)" % expect))
        if show or not ok:
            for line in (r["stdout"] or "").rstrip().splitlines()[: (400 if show else 25)]:
                print("    | " + line.rstrip())
            if (r["stderr"] or "").strip():
                for line in r["stderr"].rstrip().splitlines()[:14]:
                    print("    ! " + line.rstrip())
    if save:
        pathlib.Path(save).write_text(json.dumps([dict(by_id.get("%03d" % i, {}), key=c["key"], expect=c.get("expect", [0])) for i, c in enumerate(cases)], indent=1))
    print("%d of %d as expected" % (len(cases) - failed, len(cases)))
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
