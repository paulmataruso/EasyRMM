#!/usr/bin/env bash
# Restarts the computer after a delay, but only when installed updates wait for a restart.
#
# EasyRMM built-in script linux.power.restart-if-pending. Changes the computer: when a restart is needed, it is
# scheduled after the delay, with a message to the users who are signed in; when none is needed, nothing is
# changed. With --dry-run it only says what it would do.
# Exit code 0: the restart is scheduled (or would be), or none is needed. Exit code 1: one is needed and the
# system refused to schedule it. Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

delay=1
dry_run="no"
while [ $# -gt 0 ]; do
    case "$1" in
        --delay-minutes)
            delay="${2:-}"
            shift 2 || { echo "The option --delay-minutes needs a value." >&2; exit 2; }
            ;;
        --dry-run)
            dry_run="yes"
            shift
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done
case "$delay" in
    '' | *[!0-9]*) echo "--delay-minutes must be a whole number from 0 to 1440." >&2; exit 2 ;;
esac
if [ "${#delay}" -gt 5 ] || [ "$((10#$delay))" -gt 1440 ]; then
    echo "--delay-minutes must be a whole number from 0 to 1440." >&2
    exit 2
fi
delay=$((10#$delay))

have() {
    command -v "$1" >/dev/null 2>&1
}

# --- Is a restart needed? ------------------------------------------------------------------------------------
# The same signs as the pending restart check of System information (linux.system.pending-restart-check):
# what the package manager says, and a running kernel that is older than the newest installed one.
needed=0
asked=0
reasons=""
need() {
    needed=1
    reasons="${reasons:+$reasons; }$1"
}

# The kernels that are installed, oldest first. Debian and Ubuntu put them in /boot, the RHEL family also in
# /lib/modules. The RHEL family's rescue kernel is a copy and is left out.
installed_kernels() {
    local file version
    for file in /boot/vmlinuz-* /lib/modules/*/vmlinuz; do
        [ -e "$file" ] || continue
        case "$file" in
            /boot/vmlinuz-*) version=${file#/boot/vmlinuz-} ;;
            *) version=${file#/lib/modules/}; version=${version%/vmlinuz} ;;
        esac
        version=${version%.efi.signed}
        case "$version" in
            *rescue* | *.old | *.bak | *.dpkg-*) continue ;;
        esac
        printf '%s\n' "$version"
    done | sort -u -V
}

echo "== Is a restart needed? =="
if have dpkg-query; then
    # Debian and Ubuntu: a package that needs a restart leaves this file, and its name in the list beside it.
    asked=1
    if [ -e /var/run/reboot-required ]; then
        echo "Installed updates ask for a restart (/var/run/reboot-required is there)."
        if [ -s /var/run/reboot-required.pkgs ]; then
            echo "Packages that asked:"
            sort -u /var/run/reboot-required.pkgs | head -n 50 | sed 's/^/  /'
        fi
        need "installed updates ask for it"
    else
        echo "No package has asked for a restart (/var/run/reboot-required is not there)."
    fi
elif have rpm; then
    if have needs-restarting; then
        # RHEL family: needs-restarting compares when the core packages were installed with when the computer
        # started. Exit code 1 with a list of packages means a restart is needed. The packages are its indented
        # lines: "  * glibc" from dnf, "  kernel -> 3.10.0" from yum.
        answer=$(timeout 120 needs-restarting -r 2>&1)
        code=$?
        packages=$(printf '%s\n' "$answer" | sed -n 's/^[ *]\{1,\}\([A-Za-z0-9][^ ]*\).*$/\1/p')
        if [ "$code" -eq 0 ]; then
            asked=1
            echo "needs-restarting: no core package was updated since the computer started."
        elif [ "$code" -eq 1 ] && [ -n "$packages" ]; then
            asked=1
            echo "needs-restarting: core packages were updated since the computer started:"
            printf '%s\n' "$packages" | head -n 50 | sed 's/^/  /'
            need "core packages were updated since it started"
        else
            echo "needs-restarting could not tell (exit code $code):"
            printf '%s\n' "$answer" | head -n 5 | sed 's/^/  /'
        fi
    else
        echo "needs-restarting is not installed (package dnf-utils or yum-utils), so only the kernel is compared."
    fi
else
    echo "This computer has neither dpkg nor rpm, so only the kernel is compared."
fi

running=$(uname -r)
newest=$(installed_kernels | tail -n 1)
printf '%-26s %s\n' "Running kernel:" "$running"
if [ -z "$newest" ]; then
    printf '%-26s %s\n' "Newest installed kernel:" "none found (a container runs on its host's kernel)"
else
    asked=1
    printf '%-26s %s\n' "Newest installed kernel:" "$newest"
    if [ "$newest" != "$running" ] && [ "$(printf '%s\n%s\n' "$running" "$newest" | sort -V | tail -n 1)" = "$newest" ]; then
        need "the running kernel $running is older than the installed $newest"
    fi
fi
echo

if [ "$needed" -eq 0 ]; then
    if [ "$asked" -eq 0 ]; then
        echo "Result: nothing here can tell whether a restart is needed, so the computer was not restarted; nothing was changed."
    else
        echo "Result: no restart is needed; nothing was changed."
    fi
    exit 0
fi

# --- The restart ---------------------------------------------------------------------------------------------
if ! have shutdown; then
    echo "Result: a restart is needed ($reasons), but this computer has no shutdown command to schedule it; nothing was changed."
    exit 1
fi

# What systemd has scheduled: sets scheduled_mode (reboot, poweroff, halt) and scheduled_at, both "" when nothing is.
read_schedule() {
    local file=/run/systemd/shutdown/scheduled usec
    scheduled_mode=""
    scheduled_at=""
    [ -r "$file" ] || return 0
    scheduled_mode=$(sed -n 's/^MODE=//p' "$file" | head -n 1)
    usec=$(sed -n 's/^USEC=//p' "$file" | head -n 1)
    case "$usec" in
        '' | *[!0-9]*) return 0 ;;
    esac
    scheduled_at=$(date -d "@$((usec / 1000000))" '+%Y-%m-%d %H:%M %Z')
}

when=$(date -d "+$delay minutes" '+%Y-%m-%d %H:%M %Z')
in_minutes="in $delay minutes"
[ "$delay" -ne 1 ] || in_minutes="in 1 minute"
[ "$delay" -ne 0 ] || in_minutes="at once"
message="This computer restarts at $(date -d "+$delay minutes" '+%H:%M') to finish installing updates. Please save your work."
read_schedule

echo "== Restart =="
printf '%-22s %s\n' "A restart is needed:" "$reasons"
printf '%-22s %s\n' "Restart at:" "$when ($in_minutes)"
printf '%-22s %s\n' "Message to users:" "$message"
if [ -n "$scheduled_mode" ]; then
    printf '%-22s %s\n' "Scheduled before:" "$scheduled_mode at ${scheduled_at:-an unknown time}; this is replaced"
fi
echo "The system shows the message on the terminals of the users who are signed in: at once when the restart is less"
echo "than 15 minutes away, otherwise as it comes near (hourly, then more often, then every minute)."
echo

if [ "$dry_run" = "yes" ]; then
    echo "Result: nothing was changed (dry run): a restart is needed ($reasons), and the computer would restart at $when."
    exit 0
fi

if ! answer=$(shutdown -r -- "+$delay" "$message" 2>&1); then
    printf '%s\n' "$answer" | head -n 5
    echo
    echo "Result: a restart is needed ($reasons), but the system refused to schedule it; nothing was changed."
    exit 1
fi
[ -z "$answer" ] || printf '%s\n\n' "$(printf '%s\n' "$answer" | head -n 5)"

if [ "$delay" -eq 0 ]; then
    echo "Result: a restart was needed ($reasons); the computer is restarting now."
    exit 0
fi
read_schedule
if [ -e /run/systemd/shutdown/scheduled ] && [ "$scheduled_mode" != "reboot" ]; then
    echo "Result: the restart was asked for, but what the system has scheduled is \"${scheduled_mode:-nothing}\"; look at it by hand."
    exit 1
fi
echo "Result: a restart was needed ($reasons); the computer restarts at ${scheduled_at:-$when} ($in_minutes), and the script that cancels a pending restart undoes this."
exit 0
