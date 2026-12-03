#!/usr/bin/env bash
# Restarts one service and confirms that it is running afterwards.
#
# EasyRMM built-in script linux.services.restart. Changes the computer: the service is stopped and started again
# (or started, when it was not running). Nothing else is touched. With --dry-run it only says what it would do.
# Exit code 0: the service was restarted and is running (or would be restarted).
# Exit code 1: there is no such service, it may not be restarted from here, or it did not come up.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

name=""
dry_run="no"
while [ $# -gt 0 ]; do
    case "$1" in
        --name)
            [ $# -ge 2 ] || { echo "The option --name needs a value." >&2; exit 2; }
            name="$2"
            shift 2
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
if [ -z "$name" ]; then
    echo "The option --name is required: the service to restart, such as nginx or nginx.service." >&2
    exit 2
fi
# A unit's name is made of letters, digits and : - _ . \ @, and nothing else. It is handed to systemctl as an
# argument of its own, never as part of a command line.
case "$name" in
    -* | *[!A-Za-z0-9:_.@\\-]*)
        echo "--name is not a service's name: letters, digits and : - _ . \\ @ only, not starting with a dash." >&2
        exit 2
        ;;
esac
if [ "${#name}" -gt 255 ]; then
    echo "--name is too long: a unit's name has at most 255 characters." >&2
    exit 2
fi
# Services only: restarting a mount, a target or a socket is another matter.
case "$name" in
    *.service) unit=$name ;;
    *.socket | *.timer | *.target | *.mount | *.automount | *.path | *.slice | *.scope | *.swap | *.device)
        echo "--name must be a service: this script does not restart a ${name##*.}." >&2
        exit 2
        ;;
    *) unit="$name.service" ;;
esac

if ! command -v systemctl >/dev/null 2>&1 || [ ! -d /run/systemd/system ]; then
    echo "Result: this computer does not use systemd, so this script cannot restart \"$name\"."
    exit 1
fi

# The unit's properties, read anew each time they are asked for.
property() { systemctl show "$unit" -p "$1" 2>/dev/null | sed -n "s/^$1=//p" | head -n 1; }

load=$(property LoadState)
case "$load" in
    '' | not-found)
        echo "Result: there is no service named $unit on this computer; nothing was changed."
        exit 1
        ;;
    masked)
        echo "Result: $unit is masked: an administrator has forbidden starting it; nothing was changed."
        exit 1
        ;;
esac
# The unit's own name, where it was asked for by another of its names.
id=$(property Id)
[ -n "$id" ] || id=$unit
unit=$id

# The EasyRMM agent runs this script. Its unit is easyrmm-agent.service; whatever it is called on this computer,
# it is the service this script's own process belongs to (the last .service in /proc/self/cgroup). Restarting
# it would stop this script half-way and leave the run without a result.
own_unit=$(awk -F '/' '{ for (i = NF; i > 0; i--) if ($i ~ /\.service$/) { print $i; exit } }' /proc/self/cgroup 2>/dev/null)
if [ "$unit" = "easyrmm-agent.service" ] || { [ -n "$own_unit" ] && [ "$unit" = "$own_unit" ]; }; then
    echo "$unit is the service that runs this script (the EasyRMM agent). Restarting it from here would stop the"
    echo "script before it could say what happened."
    echo
    echo "Result: refused: the EasyRMM agent cannot restart itself from a script; nothing was changed."
    exit 1
fi
if [ "$(property RefuseManualStart)" = "yes" ]; then
    echo "Result: systemd does not allow $unit to be started by hand (it belongs to the system's own start-up); nothing was changed."
    exit 1
fi

before=$(property ActiveState)
before_sub=$(property SubState)
before_pid=$(property MainPID)
[ "$before_pid" != "0" ] || before_pid=""
type=$(property Type)
echo "== $unit =="
printf '%-18s %s\n' "Description:" "$(property Description)"
printf '%-18s %s\n' "Before:" "$before ($before_sub)${before_pid:+, main process $before_pid}"

if [ "$dry_run" = "yes" ]; then
    echo
    case "$before" in
        active | reloading | activating) echo "Result: nothing was changed (dry run): $unit would be stopped and started again." ;;
        *) echo "Result: nothing was changed (dry run): $unit is not running ($before) and would be started." ;;
    esac
    exit 0
fi

# systemctl waits until the service has stopped and started, at most as long as the service's own time limits.
message=$(timeout 300 systemctl restart -- "$unit" 2>&1)
code=$?

# A service that takes long to start may still be starting; give it up to half a minute.
state=$(property ActiveState)
waited=0
while [ "$waited" -lt 30 ]; do
    case "$state" in
        activating | deactivating | reloading) ;;
        *) break ;;
    esac
    sleep 1
    waited=$((waited + 1))
    state=$(property ActiveState)
done
# One that starts and falls over at once would pass a single look: look again after a few seconds.
if [ "$state" = "active" ]; then
    sleep 3
    state=$(property ActiveState)
fi
sub=$(property SubState)
pid=$(property MainPID)
[ "$pid" != "0" ] || pid=""
result=$(property Result)
restarts=$(property NRestarts)
printf '%-18s %s\n' "Now:" "$state ($sub)${pid:+, main process $pid}"
[ -z "$message" ] || printf '%-18s %s\n' "systemctl said:" "$(printf '%s\n' "$message" | head -n 3 | paste -sd' ' -)"
echo

show_log() {
    echo "Its last log lines:"
    journalctl --no-pager -q -o short-iso -n 10 -u "$unit" 2>/dev/null | awk '{ $2 = ""; sub(/  /, " "); print "    " $0 }' | cut -c 1-300
    echo
}

if [ "$code" -eq 124 ]; then
    show_log
    echo "Result: $unit did not finish restarting within five minutes; it is $state now."
    exit 1
fi
case "$restarts" in
    '' | *[!0-9]*) restarts=0 ;;
esac
if [ "$state" = "active" ] && [ "$code" -eq 0 ] && [ "$restarts" -eq 0 ]; then
    case "$before" in
        active | reloading | activating) echo "Result: $unit was restarted and is running (main process ${pid:-unknown})." ;;
        *) echo "Result: $unit was not running ($before); it was started and is running now (main process ${pid:-unknown})." ;;
    esac
    exit 0
fi
# A service that does one thing and ends (Type=oneshot) is not "active" afterwards; it is fine when it ended well.
if [ "$type" = "oneshot" ] && [ "$code" -eq 0 ] && [ "$state" = "inactive" ] && [ "$result" = "success" ]; then
    echo "Result: $unit was run again and ended without error; it is a service that does its work and ends."
    exit 0
fi
show_log
if [ "$state" = "active" ] && [ "$restarts" -gt 0 ]; then
    echo "Result: $unit was restarted but does not stay up: systemd has had to start it again $restarts times since."
else
    echo "Result: $unit did NOT come up after the restart: it is $state (${result:-unknown})."
fi
exit 1
