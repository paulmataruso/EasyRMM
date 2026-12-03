#!/usr/bin/env bash
# Lists the systemd units that are in the failed state, each with its last log lines, and fails when there is one.
#
# EasyRMM built-in script linux.services.failed-units-check. Read-only.
# Exit code 0: no unit has failed, or this computer does not use systemd. Exit code 1: at least one unit has failed.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

if [ $# -gt 0 ]; then
    echo "Unknown argument: $1" >&2
    exit 2
fi

max_units=30

if ! command -v systemctl >/dev/null 2>&1 || [ ! -d /run/systemd/system ]; then
    echo "Result: this computer does not use systemd, so there are no units to check."
    exit 0
fi

# One property of a unit, as systemd shows it ("" when it has none).
unit_property() { systemctl show "$1" -p "$2" 2>/dev/null | sed -n "s/^$2=//p" | head -n 1; }

# "running" when all is well, "degraded" when a unit has failed; other words while starting or stopping.
system_state=$(systemctl is-system-running 2>/dev/null)
failed=$(systemctl list-units --state=failed --all --no-legend --plain --no-pager 2>/dev/null | awk 'NF { print $1 }')
count=$(printf '%s\n' "$failed" | grep -c .)

echo "== Failed units =="
echo "The system as a whole: ${system_state:-unknown}."
echo
if [ "$count" -eq 0 ]; then
    echo "None."
    echo
    echo "Result: no systemd unit is in the failed state."
    exit 0
fi

shown=0
while IFS= read -r unit; do
    [ -n "$unit" ] || continue
    shown=$((shown + 1))
    [ "$shown" -le "$max_units" ] || break
    description=$(unit_property "$unit" Description)
    result=$(unit_property "$unit" Result)
    status=$(unit_property "$unit" ExecMainStatus)
    # Timestamps read "Wed 2026-12-02 08:59:24 UTC".
    since=$(unit_property "$unit" InactiveEnterTimestamp | awk '{ print $2, substr($3, 1, 5) }')
    enabled=$(systemctl is-enabled "$unit" 2>/dev/null)
    echo "$unit${description:+: $description}"
    reason="${result:-unknown}"
    case "$status" in
        '' | 0) ;;
        *) reason="$reason, exit status $status" ;;
    esac
    echo "    Failed: ${since:-time unknown}. Why: $reason. Starts with the computer: ${enabled:-unknown}."
    echo "    Its last log lines:"
    lines=$(journalctl --no-pager -q -o short-iso -n 3 -u "$unit" 2>/dev/null | awk '{ $2 = ""; sub(/  /, " "); print }' | cut -c 1-300)
    if [ -n "$lines" ]; then
        printf '%s\n' "$lines" | sed 's/^/        /'
    else
        echo "        (none in the journal)"
    fi
    echo
done <<EOF
$failed
EOF
[ "$count" -le "$max_units" ] || echo "... and $((count - max_units)) more failed units that are not listed."

names=$(printf '%s\n' "$failed" | head -n 5 | paste -sd' ' -)
[ "$count" -le 5 ] || names="$names ..."
if [ "$count" -eq 1 ]; then
    echo "Result: 1 systemd unit is in the failed state: $names."
else
    echo "Result: $count systemd units are in the failed state: $names."
fi
exit 1
