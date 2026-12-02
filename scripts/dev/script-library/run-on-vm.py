#!/usr/bin/env python3
"""Run built-in library scripts on a Windows test computer as SYSTEM, the way the agent runs them, and print what each did.

usage: run-on-vm.py CASES.json... [--only KEY_PREFIX] [--manual] [--show] [--save RESULTS.json]

Each CASES.json is a file of server/internal/scriptlib/testdata/cases/windows/ (docs/development/script-library.md): a
list of {"key", "file" (path below the library's windows folder), "args": [...], "expect": [exit codes],
"timeoutSeconds", "run"}. Cases marked "always" and "dry" are run; those marked "manual" only with --manual. The computer
is named by WINRM_HOST, WINRM_USER and WINRM_PASS (WinRM with basic authentication, and OpenSSH for copying files): a
computer made for tests, never one in use. WINRM_TRANSPORT=ntlm signs in with NTLM instead, and WINRM_COPY=winrm copies
the files through WinRM where there is no OpenSSH.

Every run has its own folder and scheduled task on the computer, so several can go on at once, and removes both when it
ends.
"""
import base64
import json
import os
import pathlib
import re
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


def main():
    args = sys.argv[1:]
    if not args or args[0].startswith("--"):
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
    tag = re.sub(r"[^A-Za-z0-9]", "", pathlib.Path(args[0]).stem)[:20] + "-" + str(os.getpid())
    name = "EasyRMMLibTest-" + tag
    root = "C:\\" + name
    transport = os.environ.get("WINRM_TRANSPORT", "basic")
    through_winrm = os.environ.get("WINRM_COPY", "scp") == "winrm"
    archive_on_vm = f"C:\\Windows\\Temp\\{name}.zip" if through_winrm else f"C:\\Users\\{user}\\{name}.zip"

    def ps(script, timeout=120):
        s = winrm.Session(host, auth=(user, password), transport=transport, read_timeout_sec=timeout + 30, operation_timeout_sec=timeout)
        r = s.run_ps(script)
        return r.status_code, r.std_out.decode("utf-8", "replace"), r.std_err.decode("utf-8", "replace")

    with tempfile.TemporaryDirectory() as tmp:
        stage = pathlib.Path(tmp) / name
        (stage / "scripts").mkdir(parents=True)
        listed = []
        for i, c in enumerate(cases):
            # A case file of the repository names a script of the library (the Go tests hold it to that); a scratch
            # case file may name any file, which is how a probe is run as SYSTEM.
            src = LIBRARY / c["file"]
            flat = "%03d-%s" % (i, src.name)
            shutil.copyfile(src, stage / "scripts" / flat)
            listed.append({"id": "%03d" % i, "key": c["key"], "file": flat, "args": c.get("args", []), "timeoutSeconds": c.get("timeoutSeconds", 120)})
        (stage / "cases.json").write_text(json.dumps(listed))
        shutil.copyfile(HERE / "harness.ps1", stage / "harness.ps1")
        archive = shutil.make_archive(str(pathlib.Path(tmp) / name), "zip", tmp, name)
        if through_winrm:
            # A command line holds about 8000 characters, so the archive goes over in pieces.
            data = base64.b64encode(pathlib.Path(archive).read_bytes()).decode()
            for i in range(0, len(data), 2400):
                code, out, err = ps(f"$b = [Convert]::FromBase64String('{data[i:i + 2400]}'); $f = [IO.File]::Open('{archive_on_vm}', 'Append'); "
                                    "$f.Write($b, 0, $b.Length); $f.Close(); 'copied'")
                if "copied" not in out:
                    raise SystemExit("could not copy the files: " + (out + err)[:400])
        else:
            subprocess.run(["sshpass", "-p", password, "scp", "-q", "-o", "StrictHostKeyChecking=no", archive, f"{user}@{host}:C:/Users/{user}/{name}.zip"],
                           check=True, stderr=subprocess.DEVNULL)
    budget = sum(c.get("timeoutSeconds", 120) for c in cases) + 120
    command = f"powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File {root}\\harness.ps1 -Root {root}"
    code, out, err = ps(
        f"Expand-Archive -Path '{archive_on_vm}' -DestinationPath 'C:\\' -Force; "
        f"schtasks.exe /Create /F /TN {name} /RU SYSTEM /RL HIGHEST /SC ONCE /ST 00:00 /TR \"{command}\" | Out-Null; "
        f"schtasks.exe /Run /TN {name} | Out-Null; 'started'")
    if "started" not in out:
        raise SystemExit("could not start the harness: " + (out + err)[:400])
    # The run's name is its folder and its scheduled task on the computer: whoever finds one left behind knows whose.
    print("run %s" % name, flush=True)
    deadline = time.time() + budget
    finished = True
    while True:
        # Each look is a new shell on the computer; several runs at once must not keep it busy with looking.
        time.sleep(8)
        try:
            code, out, err = ps(f"Test-Path '{root}\\done.txt'", 60)
        except Exception:
            # A script that restarts the computer, or the network, takes the connection with it.
            out = ""
        if "True" in out:
            break
        if time.time() > deadline:
            finished = False
            break
    results = []
    if finished:
        code, out, err = ps(f"[Convert]::ToBase64String([IO.File]::ReadAllBytes('{root}\\results.json'))", 120)
        results = json.loads(base64.b64decode(out.strip()).decode("utf-8-sig"))
        if isinstance(results, dict):
            results = [results]
    # Leave nothing behind, whatever happened.
    ps(f"schtasks.exe /End /TN {name} 2>&1 | Out-Null; schtasks.exe /Delete /F /TN {name} 2>&1 | Out-Null; "
       f"Remove-Item -Recurse -Force '{root}' -ErrorAction SilentlyContinue; Remove-Item -Force '{archive_on_vm}' -ErrorAction SilentlyContinue", 120)
    if not finished:
        raise SystemExit("the harness did not finish in %d seconds" % budget)
    by_id = {r["id"]: r for r in results}
    failed = 0
    for i, c in enumerate(cases):
        r = by_id.get("%03d" % i)
        expect = c.get("expect", [0])
        ok = r is not None and not r["timedOut"] and r["exit"] in expect and (c.get("stderrOk") or not (r["stderr"] or "").strip())
        # -WhatIf also applies to the modules PowerShell loads on the way; a script loads them first (see the rules).
        noise = r is not None and re.search(r'operation "(?:Set|New) Alias"', r["stdout"] or "") is not None
        if noise:
            ok = False
            print("     %s prints module set-up lines under -WhatIf: load the module first, as the rules show" % c["key"])
        # Invoke-CimMethod honours -WhatIf by itself: a method that reads was not called, one that changes is not wrapped.
        if r is not None and 'operation "Invoke-CimMethod' in (r["stdout"] or ""):
            ok = False
            print("     %s: -WhatIf reached an Invoke-CimMethod call: give a reading call -WhatIf:$false, wrap a changing one in ShouldProcess" % c["key"])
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
