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

**Install Office** sits next to **Install software** on a Windows device's Software tab, on Jobs and on the Software page. It opens a wizard of five steps:

1. **Edition:** Microsoft 365 Apps, Office LTSC 2024 or Office LTSC 2021, the suite (Professional Plus or Standard for LTSC; enterprise or business for Microsoft 365), Visio and Project, the update channel and a version (Newest, or a build from the list). Microsoft 365 has an option for the EEA and Switzerland (no Teams). From Jobs or the Software page you also choose the computers here.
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
