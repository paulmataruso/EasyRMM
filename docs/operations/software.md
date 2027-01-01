# Installing, updating and removing software

EasyRMM installs, updates and removes software on devices with the EasyRMM
agent by driving each device's package manager. Each request is a job, like
running a script ([Scripts and jobs](scripts-and-jobs.md)): it waits for
offline devices, reports each device's status, exit code and output, and
can be stopped. The output, like a script's, needs `job.view_sensitive`
([Who sees output and arguments](scripts-and-jobs.md#who-sees-output-and-arguments)). The design is in
[ADR-0028](../architecture/adr/0028-software-deployment.md).

| Package manager | Runs on | The package is named by |
|---|---|---|
| winget | Windows 10 (1809 and later), Windows 11, Windows Server 2025 | Its ID, as `winget search` shows it: `Mozilla.Firefox`, `7zip.7zip`, `Git.Git` |
| Chocolatey | Windows, once Chocolatey is installed | Its ID in the [community repository](https://community.chocolatey.org/packages) or your own feed: `7zip`, `googlechrome` |
| Linux package manager | Linux with apt-get, dnf, yum or zypper | The distribution's package name: `jq`, `nginx`, `postgresql-client` |

You need the **software.manage** permission on every device: technicians,
site administrators and organization administrators hold it; read-only
users do not.

## Your own installers (private packages)

Upload an installer that is in no public repository on **Software → Catalog → Upload package**: `.msi`, `.msix` or `.exe` for
Windows, `.deb` or `.rpm` for Linux, up to 500 MB. (There is no macOS agent, so no `.pkg`.) The library belongs to one
organization, and uploading, editing and deleting need `software.manage` on it. The design is in
[ADR-0119](../architecture/adr/0119-private-software-installers.md).

| Setting | What it does |
|---|---|
| Program name | As devices list it once installed. An `.msix` takes its package name from the file |
| Silent install arguments | `.msi` and `.exe`. Passed as written. An `.exe` with none runs with `/S`; an `.msi` always gets `/qn /norestart` first. Not for secrets: they are kept with the job |
| Uninstall command | `.exe` only. The full path of a program on the computer, in quotes if it holds spaces, with its arguments. Without it EasyRMM cannot remove an `.exe` |
| Installed when | The program name is in the inventory (default), or a file or a registry key (`HKLM\…`) exists. The computer checks a file or key before installing, and again afterwards |
| SHA-256 | Recorded at upload and checked by each computer before anything runs |

For a Windows installer the package shows **who signed it**. For an `.exe` the signature is checked against the file; for an
`.msi` or `.msix` only the name is read, and Windows checks it on the computer. Neither means the signer is trusted, and an
unsigned installer is not refused.

**Deploy** (the arrow on a package) installs, updates or uninstalls it on chosen devices, a site or a device group, now or once
at a chosen time (a scheduled task, listed under Scheduled tasks). Devices that cannot take it are listed with the reason
(unsupported platform, no agent, agent too old, no permission). **Results** (the list icon) shows each device: installed,
removed, failed, pending or unavailable (offline), with the exit code and a link to the job's output. To keep a package installed
as computers appear, add a policy for it.

A package cannot be deleted while a policy, a scheduled task or an unfinished job uses it. The same file uploaded twice is
stored once. Installers are kept under `/srv/easyrmm/server/packages`, which is part of the
[backup](backup-restore.md).

## Asking for an action

* **One device**: on the device's **Software** tab, **Install software**.
  On Debian, Ubuntu and RPM-based devices, each package also has **Update**
  and **Uninstall**.
* **Many devices**: **Jobs → Install software**. Choose the package
  manager first; the device list then shows the devices of its platform
  where you may manage software. Changing to a package manager for the
  other platform clears the devices chosen.

Then choose:

* **Action**: *Install*, *Update* or *Uninstall*.
  * *Install* takes an optional **version** (`1.7.1-3`, `128.0`); empty
    installs the newest. Installing something already installed succeeds:
    Chocolatey leaves it as it is (use *Update* to move it to the newest
    version), and winget updates it if the `winget` source has a newer
    version.
  * *Update* fails on a device that does not have the package, and succeeds
    on one that is already current.
  * *Uninstall* succeeds on a device that does not have the package.
* **Package**: its name as the package manager writes it: letters, digits
  and `. _ -` (winget and Linux also `+`, Linux also `:`), with no spaces.
* **Timeout**: one hour unless changed, up to four.
* **Wait for offline devices**: 1 hour to 7 days (24 hours by default).

A job can target up to 500 devices. Every device must have the EasyRMM
agent, run the package manager's platform, and be one where you hold
software.manage; otherwise nothing runs and the reason names the device.

The job's page shows the action, the package, and the script that ran.
**Run again** asks for the same action on the same devices.

Each device's action is recorded in the audit log as *Software action*,
with the package manager, action, package and version.

## Installing Microsoft Office

**Install Office** is on the Software page's **Microsoft Office** tab (with **Add Office package**, which saves a named choice), and next to **Install software** on a Windows device's Software tab. It opens a wizard of five steps:

1. **Edition:** Microsoft 365 Apps, Office LTSC 2024 or Office LTSC 2021, the suite (Professional Plus or Standard for LTSC; enterprise or business for Microsoft 365), Visio and Project, the update channel and a version (Newest, or a build from the list). Microsoft 365 has an option for the EEA and Switzerland (no Teams). From the Software page you also choose the computers here.
2. **Languages, architecture and apps:** up to ten languages (the first is the display language), 64-bit or 32-bit, and apps to leave out.
3. **Activation:** Microsoft 365 needs nothing (users sign in; shared computer activation is a checkbox for remote desktop hosts). Office LTSC activates with KMS: leave the host empty to find it through DNS, or give a host name or IPv4 address and a port (1688 when empty).
4. **Older Office:** keep it, or remove old Windows Installer Office, the installed Click-to-Run Office, or both; and whether to close open Office apps (unsaved work is lost).
5. **Review:** every choice in words, each computer with the answer of the support matrix (a refused computer is shown with the reason, and the job is not started until it is left out), the licence checkbox, the timeout and the wait.

Each computer downloads about 3 GB straight from Microsoft; above 10 computers the review suggests installing in groups. The review asks the server (`POST /api/v1/jobs/software/office-check`) which computers it would refuse; that request makes no job.

### When a computer cannot reach Microsoft's download page

Each computer first fetches the Office Deployment Tool (ODT) from Microsoft, and checks that Microsoft signed it. If your computers cannot reach that page, upload the tool once:

1. Download `officedeploymenttool_*.exe` from Microsoft on any computer.
2. On the Software page choose **Upload package**, pick the `.exe` and tick **This is the Office Deployment Tool**. One tool per organization; it is not offered as a program to install.
3. In the Office wizard's review, an **Use the uploaded Office Deployment Tool** checkbox appears when a chosen computer's organization has one. Without it a computer tries Microsoft's download first and uses the uploaded tool only if that fails. With it, the computer never tries the download and only needs `officecdn.microsoft.com`.

The server sends the tool to each computer with the job (a copy per computer, removed when its run ends) and the computer checks the same Authenticode rules as for the download (Microsoft Corporation, code signing, a Microsoft root) before running it, so an altered or unsigned upload is refused. The computer's agent must be recent enough to receive job files; the wizard says so when one is not.

### Saving a choice, and Office that is already installed

* **Save these choices.** On the Software page, the **Microsoft Office** tab lists the saved choices and keeps a named choice (products,
  channel, languages, activation) that a policy can install by scope. A saved choice used by a policy or a scheduled task
  may not close open Office apps or remove older Office: nobody is there to say yes. The name you give it is its identifier.
  When a policy is applied, a computer whose last Office job stopped at a check (exit code 2: refused) or at a running install
  (exit code 5) is left out and shown as **Blocked** until it reports a newer inventory.
* **The Office row.** A Windows device's Software tab shows one row for the Click-to-Run Office on it, with **Update**,
  **Repair** (quick repair), **Change channel** and **Uninstall**. The row is drawn from the computer's installed-program
  list, which the agent reports at each check-in. So it shows the products, the version and the bitness, but **not the update
  channel**, and it cannot tell a partly installed Office; **Change channel** asks for the channel, and the job says so if
  Office is only partly installed (then run **Uninstall**, then **Install** again). A live read from the computer for every
  page view was left out on purpose.

### What changed in rc.34

Five Office jobs that failed or did nothing on a real computer now work:

* **Change channel** works. It no longer asks the new channel for the build the computer already has (Microsoft's server answered
  400); it takes the newest build of the new channel. A failed job now says the first real error from Office's own log, its code
  and a plain cause, not the end of the log.
* **A cancelled install no longer leaves Office "partly installed".** Office's background service keeps working after a job is
  cancelled. **Install** now waits for it to finish. **Uninstall** on such a computer finishes the interrupted install from the files
  already downloaded, removes it, and says how many MB it cleared. Update, Repair and Change tell you to run Uninstall or Install.
* **Office LTSC with KMS gets its key.** The Microsoft volume key for the product is given to the install, or added to an install
  that has none. The KMS host and port are written and read back. A failed activation says why in one sentence (no host reachable,
  DNS failed, the host's count is too low, and so on). **Install** on an installed, not activated Office tries the activation again.
* **Adding Visio or Project to installed Microsoft 365 Apps** installs it. Before, the job ended "successfully" with nothing added.
* **Install with another language** adds that language to the installed Office and checks that it arrived, instead of answering
  "already installed".

Real KMS activation was not proven (the test runners have no KMS host).
* **Who may.** Every Office action needs `software.manage` on the computer, uninstall included. There is no extra
  sign-in step: nothing in an Office job is secret.
* **Microsoft's release list.** The newest builds in the wizard come from Microsoft's public release feed, which the server
  reads every few hours. If you turn off **Outbound lookups** (below), the wizard offers the newest build only.

## Office deployments, and installing on check-in

An **Office deployment** is a saved Office choice for a scope. On the Software page's **Microsoft Office** tab choose **New deployment**: the same steps as Add Office package (edition, apps, channel, languages, activation), then a last step with:

* **Name, organization and where it applies:** the whole organization, one site, or one device group.
* **Where the computers get the Office files.** *From Microsoft* (the default): each computer downloads 2 to 5 GB from Microsoft's servers. *From EasyRMM*: the server downloads the files once, keeps them, and sends them to each computer through its agent, so a customer needs no file share, no domain and no extra server. See below.
* **Install automatically on new computers**, off until you turn it on. Off, you install by hand with **Install now**.
* The licence terms. A saved deployment never closes open Office apps and never removes older Office: nobody is there to say yes. Do those as a one-off **Install Office**.

Licence modes are the ones of the wizard: Microsoft 365 users sign in, and Office LTSC uses KMS (the published KMS client key of each product is written for you; the host is found through DNS when left empty). A MAK (a typed volume key) is not part of this release.

**Install now** (the play button on a deployment) lists the Windows computers of its scope with whether each has the Office it names, and installs on all that need it or on the ones you tick. It makes one Office job, as you, so it needs `software.manage` on every computer. A computer whose last unattended run was refused is left out of a whole-scope install and shown as *Blocked*; ticking it tries again. Install now also clears what the automatic install remembers about that computer.

### From EasyRMM

When a deployment uses it, saving it starts the download of that channel's newest build (or the pinned build) for the chosen bitness and languages to the server's data folder (`office-payload`). The deployment shows *Downloading n% of x GB*, then *Files ready on the server*. Nothing installs until it is ready; *Try again* appears if the download failed (an error such as a full disk is in the tooltip). The server

* downloads each file once and resumes after a break, checks its size against Microsoft's and records its SHA-256;
* shares the files of one build between language sets, so a second language costs only that language;
* keeps at most 40 GB, refuses a download that would not fit or that would leave under 2 GB free on the disk, and drops a payload nobody asked for in 30 days;
* needs about 3 to 4 GB per build and bitness.

On the computer the agent fetches the files from the server (signed, resumable) into a working folder of its own, checks every file against the size and SHA-256 in the signed job, and gives the Office Deployment Tool that folder as its source with Microsoft's servers as a fallback for anything missing. The Office Deployment Tool checks the hashes inside Microsoft's manifests again, so a damaged copy cannot install. The folder is removed when the job ends. The agent must be recent enough to list `office.payload.v1`; the job waits for an older one to be updated.

The files are public Microsoft content; nothing about an organization is stored with them. Delivery Optimization still works for the computers' own Windows updates, but not for these files: with a large site, *From Microsoft* on Windows Enterprise or Education (which shares between peers) can use less internet than 3 GB per computer from the server.

### Installing on check-in

A computer that checks in (sends new inventory) is looked at for what its scope installs on check-in: packages from software policies (the **Software** tab of an organization, site or device group) with **Install on check-in** ticked (install policies only), and Office deployments with the switch on. If it lacks one, an install job is made for it.

* **Inheritance.** A package can be listed at the organization, a site and a device group; for one computer the most specific scope that names it decides. A group inherits its site's and the organization's list. To opt a site or group out of what the organization installs, add a policy for the same package at that site or group with **Install on check-in** off. For Office, the most specific scope that has any deployment decides, and all of its automatic ones apply; a deployment with the switch off at a site stops the organization's. **Installs on check-in**, at the top of the **Software** tab of an organization, site or device group, shows what it installs, what it inherits and what is opted out. A policy made on that tab applies to that level; one set above it is listed as inherited and changed where it was set.
* **No loop.** A failed or unfinished install is not repeated at the next check-in: the engine waits 1 hour, then 6, 24, 48 and 72, and stops after 5 tries (*Gave up*; **Install now** or **Apply** starts it afresh). A package the inventory cannot show (winget and Chocolatey list display names) is installed once; a run that succeeded counts as done. Office is judged as everywhere else, from the program list, and a refused Office run is *Blocked* until the computer reports new inventory. At most 5 automatic installs of a site run at once; the others wait for a later check-in.
* **Who and audit.** The installs are made by the server as `auto-install`; each one is an audit entry (`software.autoinstall`: the policy or deployment, its scope, the try number and the job) beside the usual software action entry. Setting up a policy or deployment needs `software.manage`.

## Searching for a package

Every **Package ID** field (Add package, Install software, the policy editors) suggests packages as you type, after two
characters and a short pause. Pick one, or keep what you typed: a package that is not listed, a private one for instance, is
still accepted.

* **Chocolatey** is searched by the server, in the public community catalog at `community.chocolatey.org`. Only the words you
  typed are sent: nothing about your organizations or computers, and they are not logged.
* **apt, dnf and winget** are searched on a computer, with that computer's own package manager, so the answer is what that
  computer can install. The picker chooses an online computer of the right platform where you manage software, and says which
  ("Results from web01's repositories"). **Search on another computer** lets you choose. With apt, the answer is as fresh as the
  computer's last `apt update`. A search on a computer shows no publisher, and dnf shows no version, so the list leaves out what is empty.
* A search on a computer is a short job that is not listed under Jobs and is removed a minute after it ends. One person can
  start 30 a minute.
* **Outbound lookups.** Settings, General, **Outbound lookups** (a Super Administrator, on by default) turns off the server's
  own lookups: the Chocolatey search and the reading of Microsoft's Office release list. Searching on a computer still works,
  and so does typing the ID.

## What runs on the device

EasyRMM sends one of its own scripts and passes the action, package and
version to it as arguments. Nothing you type becomes part of a script. The
agent runs it as LocalSystem on Windows and as root on Linux, as it runs
any script.

* **winget** runs from the App Installer package's folder (LocalSystem has
  no winget of its own), from the `winget` source only, never prompting,
  and installs for every user of the computer (`--scope machine`).
  Packages that only install per user cannot be installed this way.
  "Restart needed" counts as success, with a message in the output.
* **Chocolatey** runs `choco install|upgrade|uninstall <id> -y`. "Restart
  needed" (exit codes 1641 and 3010) counts as success, with a message.
* **Linux** uses the first of apt-get, dnf, yum and zypper it finds.
  apt-get refreshes its package lists first, waits up to 10 minutes for
  another apt or dpkg to finish, and keeps configuration files you
  changed. Restarting services or the computer is left to you.

After the job ends, the agent reports its installed software again at its
next check-in, so the device's Software tab shows the change within a
minute or so.

## Troubleshooting

| What you see | What to check |
|---|---|
| *Failed*, exit code 2, "winget is not installed on this computer" | Windows Server 2019 and 2022 do not include winget. Use Chocolatey, or install App Installer |
| *Failed*, exit code 2, "Chocolatey is not installed on this computer" | Run the built-in script *Install Chocolatey* from the [script library](script-library.md), then try again |
| *Failed*, exit code 2, "This computer has none of the package managers EasyRMM uses" | The Linux device has none of apt-get, dnf, yum or zypper (Alpine and Arch are not supported) |
| *Failed*, exit code 3, "*package* is not installed." | *Update* applies to installed packages. Use *Install* |
| *Failed*, exit code 1, "The winget source has no package with the ID *ID*." | The ID is wrong, or the package is not in the `winget` source. Check `winget search --exact --id <ID>` on a computer with winget |
| *Succeeded*, but the program is still there after a Chocolatey *Uninstall* | Many Chocolatey packages, such as `notepadplusplus`, only point at the package that installs the program (`notepadplusplus.install`); removing the first leaves the second. Uninstall the `.install` package too |
| *Failed* with winget's "No applicable installer found" | The package has no installer for the whole computer. Install it another way |
| *Failed* with apt's "Unable to locate package" | The name is wrong, or its repository is not configured on the device |
| *Timed out* | Large installers can take more than an hour; ask again with a longer timeout. The package manager may have been stopped part-way: check the device |
