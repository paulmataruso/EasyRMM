#!/usr/bin/env bash
# Enforces per-package statement coverage floors from a Go cover profile.
#
# Floors are deliberately per package: security-critical packages carry a
# higher bar, and a high average elsewhere cannot hide an untested
# authorization module. Raise floors as coverage improves; never lower one to
# make a build pass.
set -euo pipefail

profile="${1:-coverage.txt}"
module="github.com/paulmataruso/easyrmm"

# package (relative to the module)        minimum %
floors=(
  # Security-critical: authorization, secrets, sessions/CSRF, tenant access.
  "server/internal/rbac                    90"
  "server/internal/secrets                 90"
  "server/internal/httpapi                 95"
  "server/internal/access                  95"
  "server/internal/auth                    85"
  "server/internal/users                   88"
  "server/internal/tenancy                 88"
  "server/internal/audit                   85"
  # Agent identity: enrollment, request signatures, and their HTTP surface.
  "internal/agentproto                     95"
  # The registry editor's shared rules (ADR-0067): what is refused and masked.
  "internal/registryrules                  95"
  # The event viewer's shared rules (ADR-0068): what is sensitive, the query, the server's check of a result.
  "internal/eventrules                     90"
  "server/internal/agents                  87"
  # The development-only dev scope guard.
  "server/internal/devscope                95"
  # The Office install contract (ADR-0105): product IDs, channels, the OS support matrix and the request rules; measured 98.5 on 2026-12-07.
  "server/internal/office                  90"
  # The WinUtil catalog, runner request and results (ADR-0109); measured 88.9 on 2026-12-10 with the integration tests and PowerShell 7.
  "server/internal/winutil                 85"
  # Its console routes; the handlers that reach the service are covered by the integration and browser tests; measured 61.4 on 2026-12-10.
  "server/internal/httpapi/winutilapi      55"
  # The server's copy of the Office files for the "From EasyRMM" source: download, resume, hashes, disk guards, serving; measured 76.7 on 2026-12-10.
  "server/internal/officepayload           70"
  # The Chocolatey package search: an outbound lookup through the address policy (ADR-0106); measured 93.8 on 2026-12-07.
  "server/internal/pkgsearch               90"
  # The package index (ADR-0112): parsers, fetchers, the swap, search, the refresh; measured with the integration tests.
  "server/internal/pkgindex                85"
  "server/internal/pkgmanagers             85"
  # Reads the signatures operators upload (ADR-0049).
  "server/internal/agents/authenticode     90"
  "server/internal/httpapi/agentapi        88"
  # The agents' WebSocket channel (ADR-0059).
  "server/internal/agentchannel            90"
  # Agent settings (ADR-0058): the catalogue, precedence, enforcement, the writes and their API.
  "server/internal/agentsettings           90"
  "server/internal/agentprotection         80"
  "server/internal/httpapi/agentsettingsapi 80"
  # Warranty lookups and the operating system lifecycle table (ADR-0118); measured with the integration tests.
  "server/internal/oslife                  90"
  "server/internal/warranty                70"
  # Everything else.
  "server/internal/database                85"
  "server/internal/config                  90"
  "server/internal/apperr                  85"
  "server/internal/mailer                  90"
  "server/internal/webui                   95"
  "server/internal/app                     81"
  # The certificate service (ADR-0055): storage, scheduler, gate, checks, MeshCentral's slot.
  "server/internal/tlscert                 85"
  "server/internal/httpapi/tlsapi          85"
  "server/internal/httpapi/updaterapi      80"
  # Device changes routes (package CH): list, keep, revert with step-up, tested against a real database.
  "server/internal/httpapi/changesapi      80"
  "server/internal/httpapi/authapi         85"
  "server/internal/httpapi/tenancyapi      85"
  "server/internal/httpapi/usersapi        85"
  "server/internal/httpapi/auditapi        85"
  # The server's own log in the console (ADR-0124): measured with the integration tests, 95 and 97.
  "server/internal/serverlog               90"
  "server/internal/httpapi/serverlogapi    90"
  "server/internal/httpapi/remoteapi       85"
  "server/internal/httpapi/devicesapi      85"
  "server/internal/httpapi/enrollapi       85"
  "server/internal/devices                 88"
  # Scripts and jobs, inventory, monitoring and alerts, and their APIs.
  "server/internal/jobs                    85"
  # The Windows management modules' catalog, parameter checks and results (ADR-0073).
  "server/internal/winmod                  90"
  # Active Directory (ADR-0075): catalog, result types, replication alert.
  "server/internal/winmod/activedirectory 90"
  # The server-role modules (ADR-0076): guards, catalogs and alert kinds.
  "server/internal/winmod/rolekit         80"
  "server/internal/winmod/dns             85"
  "server/internal/winmod/dhcp            88"
  "server/internal/winmod/certauth        88"
  "server/internal/winmod/fileshares      85"
  "server/internal/winmod/printsrv        88"
  # Group Policy (ADR-0083): catalog and guards, the report parser, backups, approvals; measured with the integration tests.
  "server/internal/winmod/grouppolicy     80"
  "server/internal/winmod/adfs            80"
  "server/internal/winmod/nps             90"
  "server/internal/winmod/adlds           80"
  "server/internal/winmod/adrms           80"
  # The firewall modules (ADR-0089, ADR-0090) and the guard that keeps the agents reachable. Measured with the integration
  # tests on 2026-12-05: linuxfw 93.7, winmod/firewall 92.7, agentreach 97.2. (The two API packages have no tests yet, so no floor.)
  "server/internal/linuxfw                90"
  "server/internal/winmod/firewall        88"
  "server/internal/agentreach             95"
  "server/internal/fwcatalog              95"
  # Linux keep-or-revert (ADR-0101): the Go side is small; the shell library is covered by its tests against stand-ins.
  "internal/linuxrevert                   85"
  # Device changes (package CH): the one-open-change gate, keep and revert, the settle watcher. Measured with the integration tests: 86.
  "server/internal/changes                85"
  # Firewall policy wizard, server side (FW3S): spec, preview gate, apply, undo. Measured with the integration tests: 92.
  "server/internal/fwpolicy               85"
  # The Windows half of the firewall wizard (FW3W): rules built from the specification, the recorder, the server side of the jobs. Measured with the integration tests: 80.8.
  "server/internal/winmod/firewall/policy 78"
  "server/internal/winmod/hyperv          85"
  "server/internal/winmod/hyperv/core     85"
  "server/internal/winmod/hyperv/hvlib    85"
  "server/internal/winmod/hyperv/lifecycle 85"
  "server/internal/winmod/hyperv/ops      85"
  # Hyper-V wave 1 packages (skeletons from P0; each builder fills theirs and keeps the floor).
  "server/internal/winmod/hyperv/create   85"
  "server/internal/winmod/hyperv/settings 85"
  "server/internal/winmod/hyperv/checkpoints 85"
  "server/internal/winmod/hyperv/storage  85"
  "server/internal/winmod/hyperv/network  85"
  # WP-X: the external switch changes' registration and settling (the host's word only); measured with the integration tests: 86.4.
  "server/internal/winmod/hyperv/network/switchchange 80"
  "server/internal/winmod/hyperv/transfer 85"
  "server/internal/winmod/hyperv/host     85"
  "server/internal/winmod/hyperv/cluster  85"
  "server/internal/winmod/hyperv/trust    85"
  # The vTPM guardian package (ADR-0115 section 8, W3-6a): its catalogue, typed results and the checks of its scripts. Measured 100.
  "server/internal/winmod/hyperv/guardian 85"
  # The move between hosts (ADR-0115 section 3, W3-3a): its catalogue, typed results, the checks of its scripts and the lab's answers. Measured 100.
  "server/internal/winmod/hyperv/migrate  85"
  # Hyper-V failure safety (ADR-0099 section 14): records, gate, watcher, holds, alerts; measured with the jobs integration tests.
  "server/internal/hyperv                  70"
  # What decides whether a computer may leave its organization with an open operation (read by the move and the removal tests).
  "server/internal/hyperv/blockers         85"
  # The agent install in a VM (ADR-0104, WP-A6): token, operation, watcher, enrollment hook, link. Measured 87.6 with the integration tests.
  "server/internal/hyperv/agentinstall     85"
  # The operations list and the two writes beside it; the records, the gate and the actions are covered through jobs and winmod.
  # Measured 88.1 percent with the handler tests (list, get, close-offline refusals and step-up, other-organization 404, run-now).
  "server/internal/httpapi/hypervapi       80"
  # Hyper-V access (ADR-0104): the contract the relay, the install and the viewer share, its generated copies and the
  # pre-connection parser.
  "internal/hvaccess                       90"
  # The administrative-template engine (ADR-0083 section 3): ADMX and ADML parsing, Registry.pol, the plan of a choice, search and diff.
  "server/internal/admx                    82"
  # The files of a GPO's Security Settings and scripts (ADR-0083 section 4): INF, audit CSV, script lists.
  "server/internal/secedit                 90"
  # The Group Policy Preferences files (ADR-0083 section 4): the XML tree, items, filters.
  "server/internal/gpp                     90"
  # Snapshots of the Windows modules: reads, scheduled reads, retention (ADR-0073).
  "server/internal/modsnap                 75"
  # Windows hardening (ADR-0054): the ownership reader's package and the
  # related-controls tables, their generator and extraction.
  "internal/winpolicy                      95"
  "server/internal/jobs/hardening/controls 95"
  "server/internal/jobs/hardening/controls/extract 95"
  # Its command: run is tested, main only parses flags.
  "server/internal/jobs/hardening/controls/cmd/gencontrols 50"
  # The compliance engine (ADR-0078): licence classes and the edition rule, the
  # content check, the control library, the packs and their loader, the scan and the
  # roll-up. Measured with the integration tests.
  "server/internal/compliance              95"
  "server/internal/compliance/content      80"
  "server/internal/compliance/library      88"
  "server/internal/compliance/packs        78"
  "server/internal/compliance/rollup       95"
  "server/internal/compliance/scan         92"
  "server/internal/compliance/engine       70"
  "server/internal/compliance/fix          72"
  # The assessment workspace (ADR-0078, C5): the score range and its gate, the roll-up, the workflow
  # and the freeze, evidence, the plan of action, exports and the OSCAL writer.
  "server/internal/compliance/assess       75"
  "server/internal/compliance/assess/export 85"
  "server/internal/compliance/assess/oscal 90"
  "server/internal/compliance/content/templates 75"
  # Security posture (ADR-0082) and the two compliance alerts.
  "server/internal/posture                 83"
  "server/internal/compliance/alerts       65"
  "server/cmd/packlint                     85"
  "server/internal/inventory               85"
  "server/internal/monitoring              85"
  # The one notification sender and its address policy (ADR-0053).
  "server/internal/notify                  78"
  "server/internal/addrpolicy              88"
  "server/internal/httpapi/jobsapi         90"
  # Scheduled tasks (feature 11): the scheduler, windows, pacing and the actions.
  "server/internal/schedule                80"
  "server/internal/httpapi/inventoryapi    90"
  "server/internal/httpapi/alertsapi       90"
  # Disk health: what agents read, judged by the server's rules (ADR-0065).
  "server/internal/hardware                90"
  "server/internal/httpapi/hardwareapi     95"
  # Audit forwarding: every tenant's records leave the server through it.
  "server/internal/auditfwd                88"
  "server/internal/httpapi/auditfwdapi     90"
  # The mail server: it holds a password, and its limits keep invitations
  # and password resets going (ADR-0053).
  "server/internal/mailserver              88"
  "server/internal/httpapi/mailserverapi   90"
  # Microsoft 365's tokens: an application's secret or private key signs
  # them in to every mailbox it is given.
  "server/internal/m365                    90"
  # The customer record: customers' staff as contacts, personal data each
  # organization and site keeps to itself (ADR-0066).
  "server/internal/docs                    90"
  "server/internal/httpapi/docsapi         90"
  # Reports: their CSV exports take tenants' data out of EasyRMM.
  "server/internal/reports                 90"
  "server/internal/httpapi/reportsapi      90"
  "server/internal/devicecounts            80"
  # EasyPatch: it holds a token that installs software on every linked
  # endpoint, and decides which EasyRMM user may act on which endpoint.
  "server/internal/easypatch               90"
  # The hash list of everything installed (ADR-0070).
  "server/internal/agentfiles              85"
  "server/internal/httpapi/easypatchapi    95"
  # Single sign-on: a way in that skips the password, and sometimes the
  # second factor.
  "server/internal/sso                     85"
  "server/internal/httpapi/ssoapi          90"
  # The updater's hold: it decides whether the server answers anything
  # (ADR-0052).
  "server/internal/updater                 95"
  # The console's side of the host watchdog: events in, settings out, the
  # heartbeat (ADR-0097).
  "server/internal/hostwatchdog            70"
  # Outbound connections a Super Administrator configures: no cloud
  # metadata or link-local addresses.
  "server/internal/netguard                95"
  # Agent updates: they replace the program every endpoint runs.
  "server/internal/httpapi/agentupdatesapi 90"
  # Removing devices: it deletes a device and has its agents uninstall
  # themselves (ADR-0050).
  "server/internal/httpapi/removalapi      90"
  # Repairing agents (ADR-0069): the server hands instructions to agents
  # that run as SYSTEM or root.
  "server/internal/recovery                85"
  "server/internal/httpapi/repairsapi      90"
  # Remote access: the MeshCentral client, and the service and gateway that
  # decide who reaches MeshCentral.
  "server/internal/meshcentral             85"
  "server/internal/remote                  88"
  "server/cmd/easyrmm-server               80"
  # Saved RDP credentials (ADR-0079): a sealed password per device, opened
  # only for the gateway, and the routes that save and delete it.
  # Quick Assist (ADR-0080): links, tickets, sessions, the runner.
  "server/internal/quickassist             75"
  "server/internal/httpapi/quickassistapi  80"
  "internal/qaticket                       80"
  "agent/quickassist                       45"
  # The Direct engine (ADR-0095): the portable part; the Windows capture and input are tested on Windows.
  "agent/quickassist/direct                80"
  # The Quick Assist splash (ADR-0080): the state machine; the Win32 window is proven on Windows.
  "agent/quickassist/splash                90"
  # The SSH manager (ADR-0102): the live paths (sshd, systemd, the network) are proven on the test machines.
  "agent/sshmgr                            80"
  "internal/qadirect                       90"
  "server/internal/rdpcreds                88"
  "server/internal/httpapi/rdpcredsapi     90"
  # The host updater (ADR-0052): it runs as root, verifies what it
  # installs, and replaces the whole deployment.
  "updater/internal/release                90"
  "updater/internal/fetch                  90"
  "updater/internal/host                   80"
  "updater/cmd/easyrmm-updater             75"
  # The endpoint agent. Its end-to-end run in a container is not
  # instrumented; these floors come from its unit tests.
  "agent/channel                           90"
  "agent/client                            90"
  "agent/runner                            90"
  # The session wallpaper (ADR-0111): the state file, restore either way, concurrent sessions; measured 90.3 on 2026-12-10 (the Windows calls are in files this run does not build).
  "agent/bginfo                            85"
  # Wallpaper designs (ADR-0142): the document and renderer the agent and server share, and the server's library.
  "internal/wallpaperdesign                95"
  "server/internal/wallpaper               75"
  "server/internal/httpapi/wallpaperapi    85"
  # Signed settings (ADR-0058): the agent's catalogue, verify, save and apply.
  "agent/settings                          95"
  "agent/logconfig                         75"
  # The log collector (ADR-0060): readers, spool, uploader and, with the Windows service host, the part that runs
  # off Windows; its Windows half runs in the windows job (the collector service test).
  "agent/logcollect                        78"
  "agent/host                              85"
  # Windows tamper protection (ADR-0116); the Windows half runs on the Windows runners. Measured 88.7 off Windows.
  "agent/tamper                            85"
  # Defender exclusions (ADR-0070); the Windows half runs in the windows-defender job.
  "agent/defender                          83"
  "agent/meshagent                         80"
  "agent/state                             75"
  # The enrollment file (ADR-0056); its Windows half runs in the windows job.
  "agent/enrollfile                        85"
  "agent/cmd/easyrmm-agent                 75"
  "agent/jobs                              80"
  # The registry builtin's engine (ADR-0067); its Windows half runs on the Windows runners.
  "agent/registry                          80"
  # The event viewer builtin's engine (ADR-0068); its Windows half runs on the Windows runners.
  "agent/winevent                          75"
  "agent/update                            80"
  "agent/removal                           85"
  # Moving an agent between addresses (ADR-0061): the check, the switch and the fall-back.
  "agent/move                              85"
  # The record of the names each server's .env gives it (ADR-0061); measured with the integration tests.
  "server/internal/serverenv               80"
  "server/internal/namemoves               80"
  # Get help (ADR-0121): the agent's pipe broker (its Windows pipe runs only on Windows), the service and its
  # routes; measured 92.4, 78.7 and 78 with the integration tests on 2026-12-23.
  "agent/help                              85"
  "server/internal/helpdesk                75"
  "server/internal/httpapi/helpapi         70"
  # The TacticalRMM import (ADR-0123): the client's fixed calls, the import and the move runs against a stand-in TRMM,
  # and the routes; measured 86.3 and 99.3 with the integration tests on 2026-12-23.
  "server/internal/trmmimport              85"
  "server/internal/httpapi/trmmimportapi   95"
  "agent/easypatch                         85"
  "agent/inventory                         90"
  "agent/metrics                           90"
  # Finding and choosing PowerShell 7 (ADR-0064): the platform-neutral part;
  # the Windows part is tested as LocalSystem on CI's Windows runners.
  "agent/powershell                        95"
  # Parses what disks answer (ADR-0065); the transports' system calls run
  # only in the machine tests.
  "agent/hardware                          97"
  "agent/redfish                           85"
  # The BMC reader: asks for the site's controllers, reads each, sends the readings (ADR-0098).
  "agent/bmcreader                         85"
  # Agent logs (ADR-0069): the agent's buffer, shipper and tails, the
  # redaction both sides share, and the server's storage and console routes.
  # Packet capture (ADR-0110): the agent's tcpdump and pktmon runners, limits and upload; the server's store, viewer relay and routes. Measured 75.4, 86.4 and (through the app's test) about 84 on 2026-12-10.
  "agent/capture                           72"
  "server/internal/capture                 82"
  "server/internal/httpapi/captureapi      75"
  "agent/logship                           85"
  "internal/logredact                      88"
  "server/internal/agentlogs               85"
  "server/internal/httpapi/agentlogsapi    80"
  # The keystore and recovery-key escrow (ADR-0081): the cryptography the agent
  # and the keystore share, the keystore process (its TPM, passphrase and file
  # modes, recovery bundles, wraps and checks), the server's side of the socket
  # and the escrow states, the agent's escrow code (its Windows WMI reader has no
  # test off Windows), and the console route.
  "internal/escrowcrypto                   90"
  "server/internal/keystored               75"
  "server/internal/keystore                78"
  "server/internal/httpapi/keystoreapi     85"
  # The organization's SSH key library (ADR-0102, S2b): keys sealed at once, shown only with step-up.
  "server/internal/sshkeys                 85"
  "server/internal/httpapi/sshkeysapi      80"
  # Linux SSH module (S2a): catalogue, guards, key hooks, change settling. Measured with the integration tests: 87.
  "server/internal/winmod/linuxssh         85"
  # The route that lists a computer's backed-up SSH keys (ADR-0102); measured 100 with handler tests.
  "server/internal/httpapi/linuxsshapi     95"
  # AD CS backup and restore (ADR-0103): the service (policies, backups, restores, links, approvals) measured 67.0 with the integration tests; the
  # script result types measured 92.0; the routes measured 77.1 with handler tests. Raise the service's floor as the restore's paths gain tests.
  "server/internal/cabackups               65"
  "server/internal/winmod/certauth/cabackup 90"
  "server/internal/httpapi/cabackupsapi    75"
  "agent/escrow                            85"
  # Agent trust (ADR-0055, slice 5b1): the instruction's verification and
  # widening on the agent, and the server's questions, answers and console view.
  "agent/trust                             90"
  "server/internal/tlstrust                85"
  # The job key ring (ADR-0057): the move from settings, the key chosen for each device, the reports and the instruction log.
  "server/internal/jobkeys                 88"
  "server/internal/httpapi/tlstrustapi     75"
  # The incident steps after a leak (ADR-0057, amended 2026-12-03): replacing EasyRMM's own authority and its API.
  "server/internal/tlsauthority            80"
  "server/internal/httpapi/incidentapi     60"
  "server/internal/enginecreds             80"
  # DNS-01 challenge credentials (ADR-0055, slice 5b4): the service and its routes are
  # tested against a real database with a recording DNS provider.
  "server/internal/tlsdns                 90"
  "server/internal/httpapi/tlsdnsapi      90"
)

# Floors for packages that a work package of Hyper-V access (ADR-0104) has not built yet. A floor on a package whose
# folder is missing would fail with "no coverage data", so each one applies from the day its folder exists and is skipped
# before; the package that creates the folder needs no edit here. (server/internal/httpapi/hypervapi stays at its
# measured floor above: the access routes are added to it, and raising it to 80 waits for the handlers' own tests.)
pending=(
  "server/internal/winmod/hyperv/access    85"
  "server/internal/winmod/remote           85"
  "server/internal/winmod/hyperv/install   85"
  "server/internal/hyperv/relay            85"
  "server/internal/hyperv/agentinstall     85"
  "agent/hvrelay                           85"
  "agent/hvssh                             85"
  "internal/guacproto                      90"
  # The Remote Desktop app front end (ADR-0107): the gateway protocol package (G3) and the routes outside MeshCentral (G4a).
  "server/internal/rdgw                    90"
  "server/internal/httpapi/rdgwapi        80"
  # The signature on the Remote Desktop app's files (G4b): measured 98.5 on 2026-12-08.
  "server/internal/rdpsign                 90"
  # Time across the fleet (ADR-0086, amendment 1): the policies, the fleet view, the sweep and the Linux job (measured 90.2 with the
  # integration tests), their routes (89.5) and the NTP module's catalogue and alert kinds (97.5 unit, higher with the integration tests).
  "server/internal/ntpfleet               85"
  "server/internal/httpapi/ntpapi         85"
  "server/internal/winmod/ntp             90"
)
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
for entry in "${pending[@]}"; do
  read -r pkg _ <<<"$entry"
  # A folder with only test data (rdgw holds the gateway's captures before the gateway lands) has no coverage to measure.
  if ls "$repo/$pkg"/*.go >/dev/null 2>&1; then
    floors+=("$entry")
  else
    echo "floor pending: $pkg is not built yet"
  fi
done

if [[ ! -f "$profile" ]]; then
  echo "coverage profile $profile not found" >&2
  exit 1
fi

# Sum statements and covered statements per package directory. With
# -coverpkg every test binary reports every package, so the same block can
# appear several times: count each block once, covered if any run hit it.
summary=$(awk -v mod="$module/" '
  /^mode:/ { next }
  {
    block = $1
    stmts[block] = $2
    if ($3 > 0) hit[block] = 1
  }
  END {
    for (b in stmts) {
      split(b, loc, ":"); file = loc[1]
      sub(mod, "", file)
      n = split(file, parts, "/"); dir = parts[1]
      for (i = 2; i < n; i++) dir = dir "/" parts[i]
      total[dir] += stmts[b]
      if (b in hit) covered[dir] += stmts[b]
    }
    for (d in total) printf "%s %.1f\n", d, (covered[d] / total[d]) * 100
  }
' "$profile" | sort)

echo "Package coverage:"
echo "$summary" | awk '{ printf "  %-40s %6.1f%%\n", $1, $2 }'

fail=0
for entry in "${floors[@]}"; do
  read -r pkg min <<<"$entry"
  actual=$(echo "$summary" | awk -v p="$pkg" '$1 == p { print $2 }')
  if [[ -z "$actual" ]]; then
    echo "FAIL: no coverage data for $pkg (floor ${min}%)" >&2
    fail=1
    continue
  fi
  if awk -v a="$actual" -v m="$min" 'BEGIN { exit !(a + 0 < m + 0) }'; then
    echo "FAIL: $pkg coverage ${actual}% is below the ${min}% floor" >&2
    fail=1
  fi
done

if [[ $fail -ne 0 ]]; then
  exit 1
fi
echo "Coverage floors met."
