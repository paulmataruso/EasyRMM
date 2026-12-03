#!/usr/bin/env bash
# Shows when the computer started and fails when it has been up for longer than the limit.
#
# EasyRMM built-in script linux.system.uptime-check. Read-only.
# Exit code 0: it has been up for no longer than the limit. Exit code 1: it has been up for longer.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

max_days=90
while [ $# -gt 0 ]; do
    case "$1" in
        --max-days)
            [ $# -ge 2 ] || { echo "The option --max-days needs a value." >&2; exit 2; }
            max_days="$2"
            shift 2
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done
case "$max_days" in
    '' | *[!0-9]* | ?????*) echo "The value of --max-days must be a whole number from 1 to 3650." >&2; exit 2 ;;
esac
max_days=$((10#$max_days))
if [ "$max_days" -lt 1 ] || [ "$max_days" -gt 3650 ]; then
    echo "The value of --max-days must be a whole number from 1 to 3650." >&2
    exit 2
fi

up_seconds=$(awk '{ print int($1) }' /proc/uptime 2>/dev/null)
case "$up_seconds" in
    '' | *[!0-9]*)
        echo "Result: how long the computer has been up could not be read from /proc/uptime."
        exit 1
        ;;
esac

days() {
    if [ "$1" -eq 1 ]; then echo "1 day"; else echo "$1 days"; fi
}

started=$(date -d "@$(($(date +%s) - up_seconds))" '+%Y-%m-%d %H:%M')
up_days=$((up_seconds / 86400))
printf '%-14s %s\n' "Last started:" "$started"
up_text="$(days "$up_days") $((up_seconds % 86400 / 3600)) hours"
printf '%-14s %s\n' "Up for:" "$up_text $((up_seconds % 3600 / 60)) minutes"
printf '%-14s %s\n' "Limit:" "$(days "$max_days")"
echo

if [ "$up_seconds" -gt $((max_days * 86400)) ]; then
    echo "Result: up for $up_text, which is longer than the limit of $(days "$max_days"); last started $started."
    exit 1
fi
echo "Result: up for $up_text, within the limit of $(days "$max_days"); last started $started."
exit 0
