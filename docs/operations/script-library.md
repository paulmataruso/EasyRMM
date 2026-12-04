# The built-in script library

<!-- Generated from server/internal/scriptlib/library by
     go test ./server/internal/scriptlib/ -run TestCatalog -update-catalog
     Do not edit by hand. -->

EasyRMM ships with 212 scripts for everyday administration: 170 for Windows and 42 for
Linux. They are in the console's **Scripts** module beside your own, marked *Built-in*;
[Scripts and jobs](scripts-and-jobs.md#the-built-in-library) says how they are used. A
built-in script cannot be edited: **Duplicate** makes a copy that is yours.

Every script runs as the agent runs any script: as SYSTEM on Windows and as root on
Linux, with no user signed in. The **Effect** column says what a script does to the
computer:

| Effect | Meaning |
|---|---|
| Reads | It reports and changes nothing. |
| Checks | It reports, changes nothing, and the run fails (exit code 1) when it finds the problem it looks for: use it in a schedule to be told. |
| Changes | It changes the computer; its description says exactly what. *Dry run* means it takes `-WhatIf` (`--dry-run` on Linux) and then only says what it would do. |

Arguments go in the Run dialog one per line: the name on one line and its value on the
next. A script's description in the console lists its arguments and their defaults.

No built-in script, except Install Chocolatey, runs code from the internet; none turns
protection off, reads or sets passwords and keys, clears logs, or installs operating
system updates
([ADR-0094](../architecture/adr/0094-the-built-in-script-library.md)).

## Windows

### System information

| Script | Effect | What it does |
|---|---|---|
| Windows activation check | Checks | Shows whether Windows is licensed: the edition, the licence channel (retail, OEM, volume or evaluation), the activation status, the last five characters of the product key and the time left on a licence that runs out. |
| Environment variables | Reads | Lists the environment variables that are set for the whole computer, and the entries of its PATH one on a line, marking those whose folder does not exist and those that are there twice. Useful when a program is not found, or after an uninstall left its folder in PATH. |
| Pending restart check | Checks | Lists every sign that Windows waits for a restart: component servicing, Windows Update, a computer rename, a domain join, and the file operations that wait for the next start. Useful before maintenance, and to find computers that hold back an update. |
| Rename the computer | Changes, dry run | Gives a computer that is not in an Active Directory domain a new name. The script does not restart the computer; the name takes effect at the next restart. Needs: A computer that is not a member of an Active Directory domain. |
| Scheduled tasks | Reads | Lists the scheduled tasks that a person or a program added: path, state, the account each runs as, last run and its result code, next run, and the program it starts. Useful to find a task that fails, or one that should not be there. |
| Set the time zone | Changes, dry run | Sets the computer's time zone and shows the zone and the local time before and after. Useful for a computer that was set up in the wrong zone, or has moved. |
| Start and shutdown history | Reads | Lists from the System log when the computer started, shut down in good order or went down unexpectedly, and who or what asked for each shutdown or restart. Useful after a complaint that a computer restarted by itself or crashed. |
| Startup programs | Reads | Lists what starts with Windows or when somebody signs in: the Run and RunOnce keys of the computer and of every signed-in user, the Run keys set by policy, and the Startup folders, each with its command and whether it is switched off. Useful to see what slows a sign-in down, or what has installed itself. |
| System summary | Reads | Shows what this computer is: its name and domain, make, model and serial number, Windows edition and build, uptime, processor, memory, disks and who is signed in. |
| Time synchronization check | Checks | Shows the Windows Time service, the source it follows and when the clock was last synchronized, then asks the source for the time and shows how far this computer's clock is off. Useful when sign-ins, certificates or agents fail because the clock is wrong. |
| Uptime check | Checks | Shows when Windows last really started, how long it has been up, how the computer came up the last times and whether fast startup is on. Useful to find computers that have not been restarted for a long time. |

### Hardware

| Script | Effect | What it does |
|---|---|---|
| Battery check | Checks | Shows each battery's health, which is what it holds when full against what it was designed to hold, with its cycle count, charge and state. Useful to find laptops whose battery is due for replacement. |
| Devices with problems | Checks | Lists the devices that Device Manager marks with a problem, such as a missing driver or a device that cannot start, with the device's name and class and what the problem code means in plain words. |
| Disk health check | Checks | Shows each physical disk with its health and status, its kind, the reliability counters the drive reports (wear, temperature, read and write errors, power-on hours) and whether the drive predicts its own failure (SMART). |
| TPM, Secure Boot and firmware | Reads | Shows whether the computer starts with UEFI or a legacy BIOS, the firmware's version and date, whether Secure Boot is on, the TPM (present, ready, specification version, maker) and whether virtualization-based security runs. |
| Hardware inventory | Reads | Lists the computer's hardware: maker, model, serial number, kind of chassis and whether it is a virtual machine, the board, the firmware with its date, the processors, memory, graphics adapters with driver version, disks and hardware network adapters. |
| Memory modules | Reads | Lists each memory module with its slot, size, type (DDR3, DDR4, DDR5), form, speed, maker and part number, then the number of slots, how many are free and the most memory the board takes. Useful before ordering an upgrade. |
| Monitors | Reads | Lists the monitors connected to the computer with maker, model, serial number, year of manufacture, size and kind of connection, as each monitor reports itself. Useful for an inventory of screens without walking to the desk. |
| Windows 11 readiness check | Checks | Sets each hardware requirement of Windows 11 beside what the computer has: a 64-bit processor with two cores and 1 GHz, 4 GB of memory, a 64 GB system disk, UEFI, Secure Boot and a TPM 2.0. Useful to sort the computers that can be upgraded from those that need a setting changed or have to be replaced. |

### Disk and storage

| Script | Effect | What it does |
|---|---|---|
| Check a volume for errors | Checks | Scans a volume's file system for errors while it stays in use, and shows whether Windows has marked the volume as dirty. Useful after a crash or power loss, or when files turn out damaged. |
| Clean up temporary files | Changes, dry run | Deletes old files from the Windows temp folder and from the temp folder of every profile, and empties the Delivery Optimization cache. Reports the space freed in each place. |
| Empty the recycle bin | Changes, dry run | Empties the recycle bin of every user on every fixed drive and reports the space that freed. Useful when a disk is full: what users threw away still takes its space until the bin is emptied. |
| Folder sizes | Reads | Shows the size of each folder directly inside a folder, largest first, and of the files directly in it. Useful to find what fills a disk: run it on the drive, then again on the largest folder. |
| Largest files | Reads | Lists the largest files under a folder with their size, when they were last written and where they are. Useful when a disk is full and the folder sizes do not explain it. |
| Optimize a volume | Changes, dry run | Optimizes a volume the way that fits the drive under it, and says which way that was: a retrim on a solid-state or thin-provisioned drive, a defragmentation on a hard disk. Useful when Windows' own weekly optimization is off or has not run. |
| Shadow copies and restore points | Reads | Shows the shadow copies of each volume (how many, the newest and the oldest), the space they take and may take, and on client Windows the restore points and whether System Protection is on. Useful to see why a disk holds less than its files add up to, and whether there is something to go back to. |
| Disk space check | Checks | Lists the size and free space of every fixed disk volume. |
| Disks, partitions and volumes | Reads | Lists the computer's disks (model, size, partition style, bus, media type, health), the partitions on each (type, size, drive letter) and its volumes (file system, label, size, free space, health). Useful to see how a computer's storage is laid out and whether Windows reports a disk or volume as unhealthy. |

### Network

| Script | Effect | What it does |
|---|---|---|
| Network configuration | Reads | Shows how every connected network adapter is set up: MAC address, speed, IPv4 and IPv6 addresses, default gateway, DNS servers, DHCP server and lease, DNS suffix and network profile. The adapters that are not connected are listed by name. |
| Internet connectivity check | Checks | Checks step by step, with times, that the computer reaches the internet: it has an address and a default gateway, the gateway answers a ping, each DNS server resolves the target's name, and TCP port 443 on the target connects. Shows which step is at fault when a user says the internet is down. |
| DNS lookup | Checks | Looks a name up in DNS from this computer and shows the records that come back, how long it took and which server gave the answer. Useful to see what a computer's own DNS servers say about a name, or to compare them with another server. |
| Flush the DNS cache | Changes, dry run | Empties the computer's DNS cache, so that names are looked up again. Useful after a DNS record changed and the computer still goes to the old address. |
| Hosts file entries | Reads | Lists the entries of the hosts file that are in force, with their line numbers, and when the file was last changed. Useful when a computer reaches a name at the wrong address, or to see whether something redirected names in this file. |
| Listening ports | Reads | Lists, by port number, the TCP ports the computer listens on and its open UDP ports, each with the addresses it is open on, the program that holds it and, for a service host, the services inside it. Useful to find what answers on a port, or what a computer exposes. |
| Mapped drives of every user | Reads | Lists, for every signed-in user, the network drives that are mapped to come back at sign-in: drive letter, path and the account the drive connects as. Useful to see where a user's drive letter points, or which computers still use an old file server. |
| Ping a host | Checks | Pings a host from this computer, once a second, and shows each reply's time, then how many were lost and the shortest, average and longest time. Useful to see whether a host answers at all and how steady the line to it is. |
| Proxy settings | Reads | Shows every place a proxy can be set: the system (WinHTTP) proxy that Windows services use, whether proxy settings are per user or per machine, each signed-in user's settings (proxy server, exceptions, configuration script, automatic detection) and the proxy environment variables. Useful when a program or Windows itself cannot reach the internet and a browser can, or the other way round. |
| Public IP address | Reads | Shows the public IP address the computer reaches the internet from, by asking a web service that answers with the caller's address. Useful to see which site or internet line a computer is behind. |
| Renew the DHCP lease | Changes | Asks the DHCP server to renew the lease of every connected adapter that gets its IPv4 address from DHCP, and shows the lease before and after. Useful after a change on the DHCP server (DNS servers, gateway, options) that the computer should pick up now. |
| Reset the network stack | Changes, dry run | Resets the Winsock catalog and the IPv4 and IPv6 settings to the defaults of Windows, with netsh. This is the last resort for a computer whose network stack is damaged, for example after a removed VPN client or security product left it broken. |
| Set the DNS servers | Changes, dry run | Sets the DNS servers of the computer's network adapters to the addresses given, or puts them back to automatic so that they come from DHCP again. It shows the servers before and after. Useful when a DNS server was replaced, or to undo servers somebody set by hand. |
| Turn Remote Desktop on or off | Changes, dry run | Turns Remote Desktop on or off: whether the computer accepts Remote Desktop connections, and the firewall rules that let them in. It shows the state before and after, and checks that the computer then listens on the Remote Desktop port, or no longer does. Needs: A Windows edition that can host Remote Desktop: Pro, Enterprise, Education or Windows Server. On a Home edition the script says so and changes nothing. |
| Shared folders, sessions and open files | Reads | Lists what the computer shares (name, kind, path and description, with the administrative shares marked), who is connected to it from other computers (computer, user, since when, idle time) and which files they have open. Useful before a file server is restarted, or to find who holds a file open. |
| Test a TCP port | Checks | Tests from this computer whether a TCP port on another computer accepts a connection. It resolves the name and tries each address, and shows per address whether the port is open, refused or unanswered, with the time. Useful to tell a firewall or a stopped service from a name that points the wrong way. |
| TLS certificate of a server | Checks | Connects from this computer to a server, completes a TLS handshake and shows the certificate the server presents: subject, the names it is for, issuer, validity, days left, thumbprint and the TLS version agreed. Useful to see why a program on this computer does not trust a server, or to catch a certificate before it runs out. |
| Trace the route to a host | Reads | Shows every router between this computer and a host, hop by hop, with its address and three answer times. Useful to see where on the way a connection stops or becomes slow. |
| Wi-Fi status | Reads | Shows each Wi-Fi adapter with its driver, state and link speed, the connection as Windows reports it (network name, signal, radio type, channel, security and rates) and the names of the saved networks. Useful when a laptop's wireless connection is slow or keeps dropping. Needs: A Wi-Fi adapter; on a computer without one the script says so and ends well. |

### Users and sessions

| Script | Effect | What it does |
|---|---|---|
| Disable a local account | Changes, dry run | Disables a local user account, so that nobody can sign in with it. Useful when someone has left, or an account is no longer needed but its files should stay. |
| Enable a local account | Changes, dry run | Enables a local user account that is disabled, so that it can be signed in with again. It warns when the account has no password, is expired, or is the built-in Administrator. |
| Local user accounts | Reads | Lists the computer's local user accounts: whether each is enabled, when it last signed in, when its password was set and when that expires. The built-in Administrator and Guest are marked, as are accounts that are locked out, expired or allowed an empty password. |
| Local administrators | Reads | Lists the members of the computer's local administrators group: each member's name, whether it is a user or a group, whether it is local or comes from a domain or Microsoft Entra, and for local users whether the account is enabled. Useful to see who can administer the computer. |
| User profiles | Reads | Lists every user profile on the computer: whose it is, its folder, whether it is loaded now, when it was last loaded and last used, and whether Windows marks it temporary, roaming or corrupted. Useful to find the profiles of people who have left, and profiles that fail to load. |
| Remove a member from the local administrators | Changes, dry run | Takes a user or group out of the computer's local administrators group. Useful to take administrator rights from a user's everyday account, or to clear out a member that is left over and shown only by its SID. |
| Show a message to signed-in users | Changes | Shows a message box with your text on the screen of every signed-in user. Useful to warn people before a restart or maintenance. The box closes by itself after the time given, or when the user clicks OK. |
| Sign-in history | Reads | Lists the sign-ins, sign-outs, disconnects and reconnects of the last days, newest first, with the user and the address each came from, and sums them up by user. Useful to see who used a computer and when, at its own screen or over Remote Desktop. |
| Sign a user out | Changes, dry run | Signs a named user out of the computer, or every user whose session is disconnected. Useful to free a computer or a Remote Desktop server of sessions that were left behind, or before a profile is repaired. Unsaved work in those sessions is lost. |
| Who is signed in | Reads | Shows every session a user is signed in to: the user, whether the session is active or disconnected, whether it is locked, how long it has been idle, since when the user is signed in and from which computer. Useful before a restart or a remote session. |

### Security

| Script | Effect | What it does |
|---|---|---|
| Antivirus products | Reads | Lists the antivirus products registered with the Windows Security Center: each product, whether it is on, whether its definitions are up to date, since when, and its program. Useful to see which product protects the computer, and leftovers of one that was removed. |
| BitLocker check | Checks | Shows the BitLocker state of every volume: whether it is encrypted and how far, whether protection is on, the encryption method and the kinds of key protectors it has, such as TPM, PIN or a recovery password. The state of the TPM is shown with it. |
| Certificates that expire soon | Checks | Lists the computer's own certificates from the stores Personal, Web Hosting and Remote Desktop, the first to expire first: subject, issuer, valid until, days left, whether it has a private key, what it is for, and its thumbprint. Useful before a web site, a Remote Desktop gateway or a mail server stops working because its certificate ran out. |
| Microsoft Defender check | Checks | Shows the state of Microsoft Defender Antivirus: its service and running mode, real-time protection and the other protections, tamper protection, the age and version of its definitions, the engine and platform versions, and the last quick and full scan. |
| Microsoft Defender detections | Checks | Lists what Microsoft Defender detected in the last days: the threat, its severity, when it was found, what became of it, the user and the first few places it was found in. |
| Microsoft Defender exclusions | Reads | Lists what Microsoft Defender is told not to scan: excluded paths, extensions, processes and addresses, the exclusions from attack surface reduction, and the programs allowed through controlled folder access. Useful to see whether an exclusion is wider than it should be. |
| Start a Microsoft Defender scan | Changes | Runs a quick Microsoft Defender scan, waits for it and says what it found. With -Full it starts a full scan in the background and returns at once, since a full scan takes hours. |
| Update Microsoft Defender's definitions | Changes | Makes Microsoft Defender fetch and install its newest definitions now, and shows the versions before and after. Useful when a check found the definitions old, or before a scan. |
| Failed sign-ins | Reads | Lists the failed sign-ins of the last hours from the Security log, grouped by account, source address, workstation, kind of sign-in and reason, with how often and when, and the account lockouts of the same period. Useful to see whether somebody is guessing passwords, or which device keeps locking an account. |
| Windows Firewall check | Checks | Shows each Windows Firewall profile: on or off, what happens to inbound and outbound connections by default, whether the setting is local or comes from policy, and which profile every network connection uses now. Another firewall that registered with Windows is listed too. |
| Inbound firewall rules that allow | Reads | Lists the enabled Windows Firewall rules that let inbound connections in: name, profiles, program, protocol, local port and remote addresses. Without an argument it leaves out the rules of Windows' built-in groups, to show what programs and people added. |
| Shares open to everyone | Checks | Lists the shared folders with whom their permissions let in beyond named accounts: Everyone, Anonymous and Guests, and everybody with an account (Authenticated Users, Users, Domain Users). Both the share's permissions and those of the folder behind it are read, since a file is reached only when both allow it. |
| Security posture check | Checks | Shows the computer's basic security settings on one screen: antivirus, each firewall profile, BitLocker on the system volume, User Account Control, SMB 1, Remote Desktop, Secure Boot, the Guest account, automatic sign-in and the days since the last Windows update. The built-in Administrator, the local administrators, LSA protection and a pending restart are listed as information. |
| Remote Desktop status | Reads | Shows whether Remote Desktop is on and whether the setting is local or comes from policy, its port, Network Level Authentication and security layer, the firewall rules that let it in, the members of the Remote Desktop Users group, and who is signed in now. |
| SMB 1 check | Checks | Shows whether the outdated SMB 1 file sharing protocol is enabled, as server and as client, whether SMB signing is required, and who uses SMB 1 right now. SMB 1 has no protection against tampering and known holes that worms such as WannaCry used. |
| User Account Control check | Checks | Shows the User Account Control settings that matter: whether it is on, how administrators and standard users are prompted, whether the prompt uses the secure desktop, how the built-in Administrator is treated, and whether local administrators keep their rights over the network. |
| Services with unquoted paths | Checks | Lists the services whose program path has a space and no quotes. Windows reads such a path word by word and starts the first program it finds, so whoever can put a file where it looks first has that file run with the service's rights: a known way to become administrator. |

### Software

| Script | Effect | What it does |
|---|---|---|
| Browser extensions of every user | Reads | Lists the Chrome and Edge extensions and the Firefox add-ons in every browser profile of every Windows profile, with name, version and ID, and the extensions that a policy forces in. Useful to find an unwanted or risky extension across users. |
| Install Chocolatey | Changes, dry run | Installs Chocolatey, the package manager, by the publisher's own install script, so that Software installs can use it. Where Chocolatey is already installed, the script only says which version and changes nothing. Needs: Internet access to community.chocolatey.org. |
| Installed software | Reads | Lists the programs installed on the computer with version, publisher and install date, for the machine and for each signed-in user, and whether each is 32- or 64-bit. It is the list that Installed apps shows, without system components and updates. |
| Update Microsoft 365 Apps now | Changes, dry run | Asks Microsoft 365 Apps (Office Click-to-Run) to look for an update now and install it silently in the background, instead of waiting for its schedule. The script does not wait for the update to finish. Needs: Microsoft 365 Apps or Office installed by Click-to-Run, with updates turned on. Without it the script says so and ends well. |
| Microsoft 365 Apps and Office version | Reads | Shows which Microsoft 365 Apps or Office is installed: the products, the version, 32- or 64-bit, the update channel by its name and whether updates are on. Editions of Office that were installed with Windows Installer (MSI) are listed too. |
| Software installed or removed recently | Reads | Lists what Windows Installer installed, updated and removed in the last days, with the account that did it, and the installed programs whose install date is in the period. Useful when a computer started to misbehave and the question is what changed. |
| Remove a Store app for every user | Changes, dry run | Removes one Store app, by its exact package name, for every user of the computer and from the apps that new users get, and checks afterwards that it is gone. When no app has the name, nothing is removed and the apps with that text in their name are listed. |
| Runtimes installed | Reads | Lists the runtimes that programs depend on, with version and place: .NET Framework, .NET runtimes and SDKs, Visual C++ redistributables, Java of any vendor, PowerShell 7 and Python. Useful before installing a program that needs one, and to find runtimes that are out of date. |
| Store apps | Reads | Lists the Store apps installed for any user with version, publisher and how many users have each, and then the apps that every new user gets. Frameworks and the apps that are part of Windows itself are counted, not listed. |
| Uninstall a program | Changes, dry run | Uninstalls one program, named exactly as Installed software lists it, without asking anything, and checks afterwards that it is gone from the list. When no program or more than one has the name, nothing is uninstalled and the candidates are listed. |
| Install a package with winget | Changes, dry run | Installs one package from the winget source by its exact package ID, silently and for every user of the computer. A package that is already installed is left alone, and that counts as success. Needs: App Installer (winget), which Windows 10, Windows 11 and Windows Server 2025 have, and internet access. |
| Uninstall a package with winget | Changes, dry run | Uninstalls one program by its exact winget package ID, silently, and checks afterwards that winget no longer lists it. A package that is not installed counts as success, as long as the winget source knows the ID. Needs: App Installer (winget), which Windows 10, Windows 11 and Windows Server 2025 have, and internet access to the winget source. |
| Upgrade a package with winget | Changes, dry run | Upgrades one installed program to the newest version the winget source has, by its exact package ID, silently. A program that is at the newest version already is left alone, and that counts as success. Needs: App Installer (winget), which Windows 10, Windows 11 and Windows Server 2025 have, and internet access. |
| Software updates from winget | Reads | Lists the programs that winget, the Windows package manager, could upgrade: name, package ID, installed version and the newer version. Nothing is installed. Needs: App Installer (winget), which Windows 10, Windows 11 and Windows Server 2025 have, and internet access to the winget source. Without winget the script says so and ends well. |

### Updates and servicing

| Script | Effect | What it does |
|---|---|---|
| Updates that failed | Checks | Lists the updates whose installation failed in the last days: when, how often, the error code, and whether the update was installed afterwards. Useful to find computers on which an update keeps failing. |
| Installed updates | Reads | Lists the updates that were installed, removed or failed in the last days: date, KB number, result and title, from Windows Update's history and, for what the history does not have, from the list of hotfixes. Useful to see what changed on a computer before a problem began. |
| Last update check | Checks | Shows when a Windows update was last installed, with the newest updates from Windows Update's history and the list of hotfixes, and the Windows build. Useful to find computers that have stopped getting updates. |
| Updates waiting to be installed | Reads | Searches the computer's own update source (Windows Update, or the WSUS server that policy names) for software updates that are not installed yet, and lists KB number, severity, how much the download can come to, whether each is downloaded already and needs a restart, and the title. Useful to see what a computer is missing, straight from the source it uses. |
| Windows Update services check | Checks | Shows the state and start type of the services that updating Windows needs (Windows Update, Background Intelligent Transfer, Cryptographic Services, Windows Modules Installer, Update Orchestrator, Delivery Optimization), and how much the update download folder holds. Useful when updates do not install at all. |
| Windows Update settings | Reads | Shows what governs updates on this computer: where they come from (Windows Update or a WSUS server), what Group Policy and device management set, how automatic updating is set, deferrals and the version Windows is kept at, whether updates are paused, the active hours, when Windows last searched for and last installed an update, and the Delivery Optimization mode. Useful to see why a computer does not get an update that others get. |

### Services and processes

| Script | Effect | What it does |
|---|---|---|
| Scheduled tasks that failed | Checks | Lists the enabled scheduled tasks whose last run failed, with when that was, the result code and what the usual codes mean. Useful to find a backup, a maintenance job or an updater that has quietly stopped working. |
| Services | Reads | Lists the computer's services with their state, startup type (with delayed and trigger start), the account each runs as and its process ID. Useful to find a service's real name before starting, stopping or restarting it. |
| Services that run as a named account | Reads | Lists the services that run as a local, domain or managed service account instead of Local System, Local Service or Network Service, with their state and startup type. Useful before such an account's password is changed, and to find services that run with more rights than they need. |
| Performance snapshot | Reads | Measures the computer for a short while and shows the processor (use and queue), memory (in use, available, committed, paging), each disk (throughput, response time, queue), each network adapter (throughput) and the five heaviest processes. Useful as the first look at a computer that is reported as slow. |
| Processes | Reads | Lists the running processes with their process ID, the user and session each runs in, when it started, its processor time, memory and program file. Useful to see what runs on a computer and to find a process ID. |
| Restart a service | Changes, dry run | Stops a service and starts it again, together with the running services that depend on it, and says which went with it. Useful when a service hangs or has to read its settings again. |
| Run a scheduled task now | Changes, dry run | Starts a scheduled task at once, whatever its schedule, watches it for up to 20 seconds and says whether it runs or how it ended. Useful to try a task after repairing it, or to bring a job forward. |
| Set a service's startup type | Changes, dry run | Sets how a service starts: automatically, automatically with a delay, by hand or not at all, and shows the startup type before and after. |
| Start a service | Changes, dry run | Starts a service and waits up to a minute until it runs. A service that already runs is left alone. |
| Stop a service | Changes, dry run | Stops a service, and before it the running services that depend on it, and says which went with it. It waits up to a minute until they have stopped. |
| End a process | Changes, dry run | Ends the process with a given ID, or every process of a given name, and says how many it ended. Useful for a program that hangs or will not close. |
| Automatic services that are not running | Checks | Lists the services that are set to start automatically and are not running, with the code each one ended with. Useful as a first look when something on the computer has stopped working, and as a scheduled check. |
| Top processes | Reads | Shows the processes that use the most processor time over a short sample and the ones that use the most memory, each with the user it runs as. Useful when a computer is slow and the question is what is keeping it busy. |

### Printing

| Script | Effect | What it does |
|---|---|---|
| Add a network printer | Changes, dry run | Adds a network printer for every user of the computer, printing straight to the printer's address over a standard TCP/IP port. Useful to set up the same printer on many computers once its driver is on them. Needs: The printer's driver, installed already. |
| Clear the print queue | Changes, dry run | Removes the print jobs that are waiting. For one printer it removes that printer's jobs. For all printers it stops the print spooler, deletes the spool files of every waiting job and starts the spooler again, which also clears jobs that are stuck and cannot be deleted in any other way. |
| Print errors in the event log | Reads | Sums up the errors and warnings the print service recorded in the last days, grouped by event and printer, with how often each happened, when last, and what it says. Useful to see which printer or driver keeps failing. |
| Print queue check | Checks | Lists the print jobs waiting on every printer of the computer: printer, document, user, size, status and how long each has waited. Useful to find a queue that is stuck before the users call. |
| Printers, drivers and ports | Reads | Lists the computer's printers with their driver, port, sharing, status and waiting jobs; the ports they print to, with address and protocol; the printer drivers installed, with type, version and maker; and the state of the print spooler. |
| Remove a printer | Changes, dry run | Removes one printer from the computer, by its exact name. Useful to take away a printer that was replaced or added by mistake. |
| Restart the print spooler | Changes | Restarts the print spooler, the Windows service all printing goes through, and reports its state before and after and how many jobs are waiting. Useful when printers show as offline, jobs do not move or a printer cannot be added. |
| Printers each user has connected | Reads | Lists, for each signed-in user, the network printers that user has connected and the user's default printer, and the printer connections that are made for every user of the computer. Useful because a user's own printer connections are invisible to everyone else, including the other printing scripts. |

### Power and restart

| Script | Effect | What it does |
|---|---|---|
| Cancel a pending restart or shutdown | Changes | Calls off a restart or shutdown that is counting down, whoever planned it. When none is planned, it says so and succeeds. |
| Power plan and sleep settings | Reads | Shows the active power plan and, on mains and on battery, when the display turns off and the computer sleeps or hibernates, what the lid and the power button do, and whether hibernation and fast startup are on. Useful when a computer sleeps at the wrong time, or does not. |
| Restart the computer | Changes, dry run | Restarts the computer after a delay and says at what time that will be. Whoever is signed in sees a warning with the message. |
| Restart if Windows is waiting for one | Changes, dry run | Restarts the computer after a delay, but only when Windows is waiting for a restart: after updates, after servicing, or for a new computer name or domain. Otherwise it does nothing and succeeds, which makes it fit for a nightly schedule. |
| Turn fast startup on or off | Changes, dry run | Turns fast startup on or off. With fast startup, "Shut down" saves Windows' core to disk instead of ending it, so the next start is quicker but is no fresh start; turning it off helps where updates, drivers or dual boot need a real shutdown. |
| Turn hibernation on or off | Changes, dry run | Turns hibernation on or off. Off removes the hibernation file, which frees gigabytes on the system drive, and ends fast startup, which needs hibernation; on makes the file again. |
| Set the power plan | Changes, dry run | Makes Balanced, High performance or Power saver the active power plan and shows the plan before and after. |
| Set the sleep and display timeouts | Changes, dry run | Sets after how many idle minutes the computer sleeps and the display turns off, for mains power or for battery power, and shows the times before and after. |
| Shut the computer down | Changes, dry run | Shuts the computer down completely after a delay and says at what time that will be. Someone has to switch it on again: until then it cannot be reached from the console. |
| What woke the computer | Reads | Shows what woke the computer from sleep last, which scheduled tasks and devices are allowed to wake it, and its recent sleeps and wakes from the event log. Useful for a computer that wakes at night or will not stay asleep. |

### Maintenance and repair

| Script | Effect | What it does |
|---|---|---|
| Clear browser caches | Changes, dry run | Clears the cache folders of Google Chrome, Microsoft Edge and Mozilla Firefox in every user's profile and reports the space that freed. Useful when pages show old content or do not load right, or to win back disk space. |
| Clear the Microsoft Teams cache | Changes, dry run | Clears the cache of Microsoft Teams in every user's profile, for the new Teams and for classic Teams. Useful when Teams does not start, shows old content, or does not show messages, pictures or status as it should. |
| Component store check | Checks | Checks the health of the Windows component store (DISM /ScanHealth), which updates and repairs take their files from. Useful when updates fail to install or the System File Checker cannot repair a file. |
| Clean up the component store | Changes | Removes from the Windows component store (the WinSxS folder) the versions of components that newer updates have replaced, and reports the free disk space before and after. Useful to win back space on the Windows drive after many updates. |
| Repair the component store | Changes | Repairs the Windows component store (DISM /RestoreHealth): damaged files in it are replaced with good copies. Useful after the component store check found it repairable, or when the System File Checker could not repair a file. |
| Create a restore point | Changes | Creates a System Restore point on client Windows, to go back to if a change that follows goes wrong: a driver, an installation, a setting. Needs: Client Windows with System Protection turned on for the system drive. |
| Repair Microsoft 365 Apps | Changes, dry run | Runs Office's own quick repair for Microsoft 365 Apps and other Click-to-Run editions of Office, without a window. Useful when Word, Excel, Outlook or another Office program crashes, does not start or misses features. Needs: Microsoft 365 Apps or another Click-to-Run edition of Office; where there is none the script says so without failing. |
| Rebuild the Windows Search index | Changes, dry run | Makes Windows Search throw its index away and build it anew. Useful when searching in the Start menu, File Explorer or Outlook finds nothing or misses files that are there. |
| Reset Windows Update's components | Changes, dry run | Sets Windows Update's download store (SoftwareDistribution) and its catalog store (catroot2) aside, so that Windows builds both anew. Useful when updates keep failing to download or install, or the search for updates never ends. |
| Synchronize the clock now | Changes | Makes Windows synchronize its clock with its time source now, and shows how far off the clock was before and after, and which source it follows. Useful when a computer's clock is wrong: sign-ins, certificates and alerts depend on it. |
| System file check | Changes | Runs the System File Checker (sfc /scannow): it compares every protected Windows system file with the good copy in the component store and replaces the ones that are damaged or missing. Useful when Windows itself misbehaves: crashes, features that do not start, updates that fail. |
| WMI repository check | Checks | Checks that WMI (Windows Management Instrumentation) works: its service runs, it answers a handful of queries in good time, and Windows finds its repository consistent. Useful when inventory, monitoring or management tools get no answer from a computer. |

### Logs and diagnostics

| Script | Effect | What it does |
|---|---|---|
| EasyRMM agent health | Checks | Shows the EasyRMM agent, its remote-access agent (MeshAgent) and its patching engine on this computer: whether each service is installed and running, its startup type, program and version; the scheduled task that starts the agent's service when a start failed; and what the Service Control Manager logged about these services in the last 7 days. |
| Application crashes and hangs | Reads | Lists the programs that crashed or stopped responding in the last days, grouped by program and faulting module: how often, when last, the versions and the exception code. Shows which program, or which module inside it, is the one that keeps failing. |
| Blue screens and unexpected shutdowns | Checks | Lists the stop errors (blue screens) with their stop code, the restarts without a clean shutdown and the unexpected shutdowns of the last days, and the crash dump files on disk with their date and size. |
| Start-up times | Reads | Lists the last start-ups that Windows measured: when, how long in all, how long until the desktop, and whether Windows counted the start as slow or slower than usual. Useful when someone says the computer takes long to start. |
| Disk and file system errors | Checks | Lists the System log's events of the last days that mean trouble with a disk, a storage controller or a file system: bad blocks, controller errors and resets, a drive that predicts its own failure, file system corruption and lost writes, grouped by event and disk. Early signs, such as an operation that was tried again, are listed too. |
| Event log sizes and retention | Reads | Shows for the System, Application and Security logs the size, the limit, how full they are, what happens when they are full, the number of records and how far back they reach, and lists the largest other event logs. Useful to see whether a log is too small to keep the history that is needed. |
| Recent errors in the event logs | Reads | Lists the critical and error events of the System and Application logs of the last hours, grouped by source and event ID, with how often each happened, when last, and the first line of the latest one. Useful as the first look at a computer that misbehaves. |
| Reliability history | Reads | Shows Windows' stability index, the latest and the lowest of the period, and what the reliability history recorded: application failures, Windows failures, failed updates and installations, updates and software changes. It is what the Reliability Monitor shows, as text. |
| Search an event log | Reads | Lists the newest events of one event log that match an event ID, a source, a level or a text: time, level, source, ID and the start of the message. Without a filter it lists the newest events of the log. |
| Service failures | Reads | Lists the services that did not start, timed out, stopped unexpectedly or failed in the last days: per service what happened in plain words, how often, when last, the error, and whether the service runs now. |

### Domain and directory

| Script | Effect | What it does |
|---|---|---|
| Domain controller health check | Checks | Checks a domain controller: that the directory's services run (Active Directory Domain Services, Net Logon, the Kerberos Key Distribution Center, Windows Time, Active Directory Web Services, DNS Server where it is installed, and the service that replicates SYSVOL), that SYSVOL and NETLOGON are shared, that SYSVOL replication is in its normal state, and what dcdiag finds wrong. Needs: A domain controller. |
| Microsoft Entra join status | Reads | Shows how the computer is joined: to Microsoft Entra (formerly Azure AD), to a domain or to both (hybrid), with the tenant, the device ID, whether the device authenticates, and whether it is enrolled in device management (MDM, such as Intune). Use it when single sign-on, conditional access or enrolment does not work on the computer. |
| Group Policy applied to the computer | Reads | Lists the Group Policy objects in the computer's scope with where each is linked, its version and whether it applies, and shows when the computer's policy and each kind of policy were last processed and with what result. Use it to see why a setting did not arrive on a computer. |
| Locked-out accounts | Reads | Lists the user accounts of the domain that are locked out now: account, name, locked since, failed attempts and the last failed attempt. On the domain controller that holds the PDC emulator role it also shows which computer each lockout of the last 24 hours came from. Needs: A computer in a domain with the ActiveDirectory PowerShell module: a domain controller, or a computer with the remote administration tools. |
| Domain membership check | Checks | Shows whether the computer is in a domain and, when it is, the domain, the domain controller it finds, its site, the age of its computer account's password and whether its secure channel to the domain works. Use it when domain accounts cannot sign in on the computer or it has lost its trust relationship with the domain. |
| Passwords that expire soon | Reads | Lists the enabled users of the domain whose password expires within a number of days, soonest first, and separately those whose password has expired already and those who must change it at their next sign-in. Use it to warn people before they are locked out of mail, VPN or remote access. Needs: A computer in a domain with the ActiveDirectory PowerShell module: a domain controller, or a computer with the remote administration tools. |
| Members of privileged groups | Reads | Lists who is in the domain's privileged groups, with the members of nested groups: Domain Admins, Enterprise Admins, Schema Admins, Administrators, Account Operators, Server Operators, Print Operators, Backup Operators, Group Policy Creator Owners and DnsAdmins. For each member it shows the account, name, how it is a member, whether it is enabled, its last sign-in, when its password was set and whether the password never expires. Use it to review who can administer the domain. Needs: A computer in a domain with the ActiveDirectory PowerShell module: a domain controller, or a computer with the remote administration tools. |
| Refresh Group Policy | Changes | Makes the computer read its Group Policy again now and reapply all of it, instead of waiting for the next refresh. Use it after a policy was changed and the computer should have it at once. |
| Active Directory replication check | Checks | Lists every inbound replication link of the domain controller: the partner it replicates from, the directory partition, the last attempt, the last success, the last result and the failures in a row. Use it to find a controller that no longer receives changes. Needs: A domain controller with the ActiveDirectory PowerShell module, which the remote administration tools for Active Directory Domain Services install. |
| Computer accounts not seen recently | Reads | Lists the enabled computer accounts of the domain that have not signed in for a number of days, oldest first: name, operating system, last sign-in, when the account was created and where it lies in the directory. Use it to find the accounts of computers that are gone. Needs: A computer in a domain with the ActiveDirectory PowerShell module: a domain controller, or a computer with the remote administration tools. |
| User accounts not used recently | Reads | Lists the enabled user accounts of the domain that have not signed in for a number of days, or never, oldest first: account, name, last sign-in, when the account was created, whether its password never expires and where it lies in the directory. Use it to find the accounts of people who have left and service accounts nobody uses. Needs: A computer in a domain with the ActiveDirectory PowerShell module: a domain controller, or a computer with the remote administration tools. |
| Unlock a domain account | Changes, dry run | Unlocks a domain user account that is locked out after too many wrong passwords, so that the user can sign in again without waiting for the lockout to run out. Needs: A computer in a domain with the ActiveDirectory PowerShell module: a domain controller, or a computer with the remote administration tools. On a domain controller the script acts with the controller's own rights; on another computer the computer's account must have been given the right to unlock accounts. |

### Server roles

| Script | Effect | What it does |
|---|---|---|
| Certificate authority check | Checks | Checks the certification authority of Active Directory Certificate Services on this computer: whether its service runs, its name and kind, when its own certificate expires, and whether the newest revocation list it published is still current. Needs: Active Directory Certificate Services with a certification authority. On a computer without it the script says that it does not apply. |
| DHCP scopes check | Checks | Lists each IPv4 scope of this DHCP server with its state, range, addresses in use and free, and percent used; says whether the server is authorized in Active Directory; and lists its failover partners with their state. Needs: The DHCP Server role, with its PowerShell tools. On a computer without the role the script says that it does not apply. |
| DNS zones and forwarders | Reads | Lists the zones of this DNS server with their kind, where they are stored, whether they take dynamic updates, are signed and have aging on; and the server's forwarders, scavenging settings and whether recursion is on. Needs: The DNS Server role, with its PowerShell tools. On a computer without the role the script says that it does not apply. |
| Hyper-V checkpoints check | Checks | Lists the checkpoints that somebody made of this host's virtual machines, with their age. A forgotten checkpoint grows until its disk is full and slows the machine down. Needs: The Hyper-V role, with its PowerShell module. On a computer without it the script says that it does not apply. |
| Hyper-V virtual machines | Reads | Shows this Hyper-V host's processors, memory and virtual switches, and each virtual machine: state, running since, processor use, memory assigned and wanted, generation, integration services, replication health and number of checkpoints. Needs: The Hyper-V role, with its PowerShell module. On a computer without it the script says that it does not apply. |
| Recycle an IIS application pool | Changes, dry run | Recycles one application pool of IIS: its worker processes finish the requests they have and are replaced by new ones. Useful when a web application hangs or has grown too large, without stopping the site. Needs: The Web Server (IIS) role. On a computer without it the script says that it does not apply. |
| IIS sites and application pools | Reads | Lists the web sites of IIS with their state, application pool, folder and bindings, the certificate each HTTPS binding uses and when it expires, and the application pools with their state, .NET version, pipeline and the kind of account they run as. Needs: The Web Server (IIS) role. On a computer without it the script says that it does not apply. |
| Server roles and features | Reads | Lists the roles, role services and features installed on a Windows Server, and any that wait for a restart. On Windows that is not a server it says so and lists the optional Windows features that are turned on. |
| Windows Server Backup check | Checks | Shows the state of Windows Server Backup: the last backup and its result, the last successful one, the next one, how many versions are kept, and what the schedule covers and where it writes. Needs: The Windows Server Backup feature. On a computer without it the script says that it does not apply. |
| Shared folders and their permissions | Reads | Lists the folders this computer shares, without the administrative shares: the folder, whether access-based enumeration and encryption are on, the share permissions, and the NTFS permissions on the shared folder itself with what each applies to and whether it is inherited. Shows who can reach what, at both levels. |
| SQL Server instances | Reads | Lists the SQL Server instances on this computer: product, edition, version and patch level, TCP port, the state, startup type and account of each instance's service, and the agent and browser services. It reads the registry and the services and does not sign in to SQL Server. Needs: SQL Server. On a computer without it the script says that it does not apply. |

## Linux

### System information

| Script | Effect | What it does |
|---|---|---|
| Pending restart check | Checks | Says whether the computer waits for a restart after updates, and why. On Debian and Ubuntu it reads the restart request that packages leave and lists them; on the RHEL family it asks needs-restarting where that is installed. On both it compares the running kernel with the newest installed one. |
| System summary | Reads | Shows what this computer is: its distribution and kernel, whether it is physical or virtual, when it started, its processor, memory, swap and load, how full the root file system is, its addresses and who is signed in. Useful as the first look at a computer. |
| Time synchronization check | Checks | Says whether the clock is synchronized, which time service keeps it (chrony, systemd-timesyncd or ntpd), from which source and how far it is off. A clock that drifts breaks sign-in, certificates and the times in logs. |
| Uptime check | Checks | Shows when the computer last started and how long it has been up. Useful for finding computers that have not been restarted for a long time, and so run an old kernel. |

### Hardware

| Script | Effect | What it does |
|---|---|---|
| Disk health check | Checks | Shows the health verdict that each disk gives of itself (SMART), where smartmontools is installed, and the state of every software RAID array. Useful for finding a disk that is about to fail before it does. |
| Hardware inventory | Reads | Lists the computer's hardware: maker, model, serial number and firmware, the processor, the memory, the disks with size, model and serial number, and the network adapters with MAC address and speed. Useful for an asset record or before ordering parts. |

### Disk and storage

| Script | Effect | What it does |
|---|---|---|
| Clean the package cache | Changes, dry run | Deletes the package files that apt, dnf or yum downloaded and kept after installing them, and says how much space that freed. Useful when the file system that holds /var is filling up. |
| Inode check | Checks | Lists the number of inodes and how many are free on every mounted file system, leaving out temporary and image file systems. A file system without free inodes takes no new file even when space is free, which millions of small files cause. |
| Largest folders | Reads | Lists the folders directly inside a folder by the disk space they take, largest first, with each one's share of the whole. Useful for finding what fills a disk: run it on the full file system's folder, then again on the largest folder it names. |
| Mounts check | Checks | Lists the mounted file systems, read-write or read-only, and compares them with /etc/fstab. Useful after a restart or a disk fault: a data disk or a network share that did not come back, or a file system that the kernel made read-only after an error. |
| Disk space check | Checks | Lists the size and free space of every mounted file system, leaving out temporary and image file systems. |

### Network

| Script | Effect | What it does |
|---|---|---|
| Network configuration | Reads | Shows the network interfaces with their state, MAC address and addresses, the default routes, the DNS servers in use (also those behind systemd-resolved), the search domains, and the computer's host name and full name. Useful as the first look at a connection problem. |
| Internet connectivity check | Checks | Tests the way to the internet in three steps: whether there is a default route, whether a name resolves, and whether a TCP connection to port 443 of it opens, over IPv4 and over IPv6. Each step that fails says where the fault is: routing, DNS or a firewall. |
| DNS lookup | Checks | Looks a name up in DNS, as this computer sees it or at a server you name, and shows the records that come back. Useful for checking that a record is what it should be from where the computer stands. |
| Listening ports | Reads | Lists the TCP and UDP ports this computer listens on: protocol, port, address, whether the address can be reached from the network or only from the computer itself, and the program behind it. Useful for seeing what a computer offers to others, and what holds a port. |
| Test a TCP port | Checks | Tests whether a TCP port of another computer accepts a connection from this one, and says how the attempt ended: accepted, refused, or no answer. Useful for telling a service that is down from a firewall in the way. |
| TLS certificate of a server | Checks | Fetches the TLS certificate that a server presents to this computer and shows its subject, the names it is for, its issuer, until when it is valid and how many days are left. Useful for catching a certificate before it expires, and for seeing why this computer does not trust a server. Needs: The openssl command, which nearly every Linux installation has. |

### Users and sessions

| Script | Effect | What it does |
|---|---|---|
| User accounts | Reads | Lists the accounts that can sign in: root and the ordinary accounts with a sign-in shell, each with its user ID, groups, home, password state and age, expiry and last recorded sign-in. Any account other than root with user ID 0, and any account without a password, is marked. |
| Failed sign-ins | Reads | Lists the failed SSH sign-ins of the last hours, grouped by user and source address, with how many there were and when the last one was, and the addresses with the most. Useful to see whether a server is being guessed at, and by whom. |
| Who is signed in | Reads | Shows the sessions that are open now (user, terminal, from which address, since when) and the last ten sign-ins. Useful before a restart, and to see who has been on a computer. |
| SSH authorized keys | Reads | Lists the SSH keys that may sign in to each account without a password: the key's type, size, fingerprint and comment, and the restrictions it carries (from which addresses, which command). Useful to find keys nobody remembers and to check who still has access. |
| Who may use sudo | Reads | Shows who can administer the computer through sudo: the members of the administrative groups (sudo, wheel, admin and every group a rule names) and the rules of /etc/sudoers and the files it includes, with the rules that ask for no password marked. It also says whether sudo's own check of those files passes. |

### Security

| Script | Effect | What it does |
|---|---|---|
| Firewall status | Reads | Shows which firewall is in use (firewalld, ufw, or nftables or iptables rules without a front end), whether it is on, what it does with connections no rule names, and what it lets in. On a computer without an active firewall it says so. |
| SELinux and AppArmor status | Reads | Shows whether SELinux or AppArmor confines programs on this computer. For SELinux: the mode now, the mode asked for at the next start and the policy. For AppArmor: how many profiles are enforced and how many are only watched, with the names of the latter. |
| SSH server settings check | Checks | Shows the SSH server's settings as the server itself reports them: root sign-in, password and key sign-in, empty passwords, ports, who is allowed and how many tries a connection gets. It checks the two settings that most often let an attacker in. |

### Software

| Script | Effect | What it does |
|---|---|---|
| Containers | Reads | Lists the containers of Docker and Podman with their image, state, ports and since when, and marks those that keep restarting. It also lists the images and shows how much disk space images, containers and volumes take. Needs: Docker or Podman; on a computer with neither the script says so. |
| Installed packages | Reads | Lists the installed packages with their version and architecture, from dpkg on Debian and Ubuntu and from rpm on the RHEL family, and how many there are. Snap and Flatpak packages are listed too where they are in use. |
| Packages installed, upgraded or removed recently | Reads | Lists the packages that were installed, upgraded or removed in the last days, newest first, and the runs of apt or dnf that did it. Useful when something stopped working and the question is what changed. |

### Updates and servicing

| Script | Effect | What it does |
|---|---|---|
| Automatic updates status | Reads | Shows whether the computer installs updates by itself: unattended-upgrades on Debian and Ubuntu, dnf-automatic on the RHEL family. It says whether the tool is installed and switched on, what it is set to do (which updates, whether it restarts the computer) and when it last ran. |
| Last update check | Checks | Shows when packages were last upgraded on this computer, and the last few times before that, from dpkg's log or from the history of dnf or yum. Useful to find computers that nobody has patched for a long time. |
| Updates waiting to be installed | Reads | Lists the packages that can be upgraded, with the installed and the available version, and says how many of them are security updates. It goes by the package lists the computer already has and says how old those are. |

### Services and processes

| Script | Effect | What it does |
|---|---|---|
| Failed services check | Checks | Lists the systemd units (services, mounts, timers and the like) that are in the failed state, each with when and why it failed and its last three log lines. |
| Restart a service | Changes, dry run | Restarts one service and then confirms that it is running and stays up for a few seconds. When the service does not come up, its last log lines are shown. Needs: A computer that uses systemd. |
| Service status | Reads | Shows one service's state: whether it runs and since when, whether it starts with the computer, its main process, how often systemd had to restart it, the memory it uses and its last 15 log lines. Needs: A computer that uses systemd. |
| Timers and cron jobs | Reads | Lists everything the computer runs on a schedule: systemd timers with their next and last run and what they start, the jobs of /etc/crontab and /etc/cron.d, the scripts of the hourly, daily, weekly and monthly cron folders, and every user's own crontab. |
| Top processes | Reads | Lists the processes that use the most processor time right now, measured over two seconds, and those that hold the most memory, each with its user, its program and the service or session it belongs to. The load, the processors' use and the memory in use come first, a line each. |

### Power and restart

| Script | Effect | What it does |
|---|---|---|
| Cancel a pending restart or shutdown | Changes | Calls off a restart or shutdown that is scheduled and has not begun yet, and tells the users who are signed in. When nothing is scheduled it says so. |
| Restart the computer | Changes, dry run | Schedules a restart of the computer after a delay, with a message that the system shows on the terminals of the users who are signed in. The output says at what time the computer restarts and who is signed in. |
| Restart if a restart is needed | Changes, dry run | Restarts the computer after a delay, but only when installed updates wait for a restart. When no restart is needed it changes nothing. Useful after patching, to restart only the computers that need it. |

### Logs and diagnostics

| Script | Effect | What it does |
|---|---|---|
| Kernel errors check | Checks | Looks through the kernel's log for the signs of real trouble: processes killed for lack of memory, disk input and output errors, file system errors, hardware errors (machine checks, memory) and kernel faults. It shows the latest lines of each kind. |
| Recent errors in the journal | Reads | Lists what logged errors lately, from the systemd journal: each unit or program with the number of its error entries, when the latest was, and what it said. Useful as the first look at a computer that misbehaves: it shows where to read on. |
| Search the journal | Reads | Searches the systemd journal and shows the latest lines that match: by a text, by a unit, by priority, or any of them together. Useful for reading what a service logged, or for finding when a message first appeared. |
