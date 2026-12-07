# fix/office-rc31: five Office failures from the rc.31 proof

Found on a real Windows 11 VM (proof P-O). Each cause below was reproduced, and each fix proven, with the real Office Deployment Tool (ODT) on GitHub `windows-2025` runners, through a temporary lab workflow on `lab/office-*` branches (deleted). No machine of the owner's was touched.

## Causes, fixes and proof

**1. Change channel always fails (exit 400).**
- Cause: the config asked the new channel for `Version="MatchInstalled"`, the build installed on the old channel. The ODT log shows HTTP 400 for `v64_<installed build>.cab` on the new channel's CDN folder.
- Fix: a channel change names no version (`<Add Channel=...>` with `Language ID="MatchInstalled"`); the ODT then takes the newest build of the new channel. Source: Learn "Configuration options for the Office Deployment Tool" (Add Channel) and "Change the Microsoft 365 Apps update channel" (the ODT moves the channel; the update finishes it).
- Proof: M365 on Current moved to MonthlyEnterprise, exit 0, "Office is now on the MonthlyEnterprise channel", registry CDNBaseUrl and UpdateChannel both on the new channel. The old config reproduced exit 400.
- ODT errors in job text: the first `Unexpected` error of setup's own log, its code and a plain cause, e.g. "code 400; the Office download server has no file v64_16.0.10000.10000.cab, so that build is not offered on this channel." Never the telemetry tail. A `<Logging>` element is not used: the runner showed the ODT writes no file to its `Path`; setup's log is read from TEMP (`<COMPUTERNAME>-<date>.log`, UTF-16).

**2. Cancelled install leaves Office "partly installed".**
- Cause: when the agent cancels a job it ends the script's processes (no `finally` runs), but the Click-to-Run service goes on downloading and installing. While it works, setup.exe ends in 17003. If a removal attempt cuts it off, the state is the one on the VM: empty `ProductReleaseIds`, about 4 GB in `Program Files\Microsoft Office\Updates`, no product. ODT Remove All then ends in 17004 `NoProductsFound`. The old script refused every action with "run Uninstall", and Uninstall named products that were "not installed".
- Fix: (c) Install and Install with `removeOld=c2r` wait for the background work to stop (product registered, or the folder idle for 90 s, at most 20 min), then continue; from the stalled state setup.exe /configure finishes the install from the downloaded files, and `NoProductsFound` from the c2r removal is not an error. (a) Uninstall in the stalled state finishes the interrupted install from its files, then runs Remove All, and reports what it removed and the MB cleared. (b) A hard-killed script cannot clean up after itself; the next Install or Uninstall does it, and Update, Repair and Change say what to do.
- Proof: cancelled at 700 MB+ (script ended, Click-to-Run left running). Install right after: waited, then "already installed", exit 0. Stalled state (4 GB, no product): Install removeOld=c2r exit 0, product registered; Uninstall exit 0, "Removed the interrupted install. About 4117 MB of downloaded files were cleared", folder gone. Microsoft's SaRA scrub was tried and left the state alone, so it is not used.

**3. LTSC 2024 with KMS: no key, no host.**
- Cause: after a Volume install `ospp.vbs /dstatus` shows no key (reproduced on the runner), although Learn says one is installed by default. Learn "Deploy Office LTSC 2024" says to give the GVLK as `PIDKEY` in the Product element.
- Fix: the GVLK per Volume product, one table `office.GVLKs` (Learn "GVLKs for KMS and Active Directory-based activation": https://learn.microsoft.com/en-us/office/volume-license-activation/gvlks), repeated in `office-activate.ps1` and kept equal by a test; a test also checks every Volume product ID has a key. KMS installs pass it as `PIDKEY`. If no key is installed (an install from before) the GVLK is added with `/inpkey` (never over a key that is there). Host and port are written with `/sethst` `/setprt` (no host: `/remhst`) and read back. The result is judged by `/act`'s error code, mapped to one sentence (0xC004F038 count, 0xC004F074 no host reachable, 0x8007232B DNS, 0xC004F041/042/039/050); unknown codes are quoted with ospp's own description. Install on an installed, not activated Office retries the activation. Each ospp call has 2 minutes (a dead KMS host once hung the job).
- Proof: install exit 4; `/dstatus` shows the key (last 5 `GCVGB`) and "KMS machine registry override defined: kms.lab.invalid:1688"; `/act` gave 0xC004F074 and the message said so; Install again retried the same; `/remhst` removed the host. The runner has no KMS host, so activation itself is not proven.
- Office 2019 is not in the support matrix, so it has no GVLK here.

**4. Adding Visio to installed Microsoft 365 Apps: exit 0, nothing installed.**
- Cause: `Language ID="MatchInstalled"` without `TargetProduct` matches the languages of that same product; Visio is not installed, so none match and the ODT exits 0 having added nothing.
- Fix: add mode lists only the missing products, with `TargetProduct="All"` (Learn "Overview of deploying languages": Visio and Project in the languages of the installed Office).
- Proof: Visio added to an installed M365: exit 0, `ProductReleaseIds` = `O365ProPlusRetail,VisioProRetail`. (A runner with the old config reproduced exit 0 and no Visio.)

**5. A different language answers "already installed".**
- Chosen: add the language, as Learn "Deploy languages to existing installations" says. The installed languages are read from `ProductReleaseIDs\...\<Product>.16\<language>`. Install with another language runs the same Add on the installed build (`Version="MatchInstalled"`) with the installed and the new languages, and checks afterwards that it is there.
- Proof: de-de added to an installed en-us M365: exit 0; the registry lists `de-de` and `en-us`.

## Also
- The "about N MB in the Click-to-Run folder" line now counts the download folder too (the old figure stayed flat for 12 minutes).
- `office.ps1` is split: `office-activate.ps1` is new (KMS), and the ODT-error code moved into `office-manage.ps1`. Files stay under 48 KiB each; the joined script is checked against `MaxJobBody` (512 KiB, the jobs table's limit) instead of 64 KiB.
- Tests: script cases in `office_script_test.go`, `office_manage_test.go`, `office_fix31_test.go` (PowerShell 7 and Windows PowerShell 5.1, the latter run on the runner); `office_gvlk_test.go`; `office/gvlk_test.go`. `office` coverage 97 %. No server logic, web or database change.

## Not done
- Item 6 of the proof (pending restart blocks the next Office job; patching's "restart" says none is pending) is not touched.
- Not proven on a runner: KMS activation (no host), a Microsoft 365 licence for Visio. The lab cleared the pending-rename marker between steps (a runner cannot restart).
