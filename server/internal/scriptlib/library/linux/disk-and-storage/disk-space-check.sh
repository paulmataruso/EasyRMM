#!/usr/bin/env bash
# Lists the free space of every mounted file system and fails when one has less than the threshold.
#
# EasyRMM built-in script linux.disk.space-check. Read-only.
# Exit code 0: every file system has at least the threshold free. Exit code 1: at least one has less.
# Exit code 2: the arguments were not understood.
set -u

threshold=10
while [ $# -gt 0 ]; do
    case "$1" in
        --threshold-percent)
            threshold="${2:-}"
            shift 2 || { echo "The option --threshold-percent needs a value." >&2; exit 2; }
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done
case "$threshold" in
    # More than two digits is refused here: a number too long for the shell's arithmetic would be an error below.
    '' | *[!0-9]* | ???*) echo "The threshold must be a whole number from 1 to 99." >&2; exit 2 ;;
esac
# 08 and 09 are decimal, not bad octal.
threshold=$((10#$threshold))
if [ "$threshold" -lt 1 ] || [ "$threshold" -gt 99 ]; then
    echo "The threshold must be a whole number from 1 to 99." >&2
    exit 2
fi

# Real file systems only: no tmpfs, devtmpfs, overlay or squashfs (snap images are always full).
listing=$(df -P -T -x tmpfs -x devtmpfs -x overlay -x squashfs -x efivarfs 2>/dev/null | tail -n +2)
if [ -z "$listing" ]; then
    echo "Result: no mounted file system to check."
    exit 0
fi

printf '%-28s %-8s %10s %10s %7s  %s\n' "Mounted on" "Type" "Size GB" "Free GB" "Free %" "State"
low=0
total=0
low_list=""
while read -r _device type blocks _used available _capacity mount; do
    [ "$blocks" -gt 0 ] 2>/dev/null || continue
    total=$((total + 1))
    free_percent=$((100 * available / blocks))
    state="ok"
    if [ "$free_percent" -lt "$threshold" ]; then
        state="LOW"
        low=$((low + 1))
        low_list="${low_list:+$low_list, }$mount"
    fi
    printf '%-28s %-8s %10s %10s %7s  %s\n' "$mount" "$type" \
        "$(awk -v b="$blocks" 'BEGIN { printf "%.1f", b / 1048576 }')" \
        "$(awk -v b="$available" 'BEGIN { printf "%.1f", b / 1048576 }')" \
        "$free_percent" "$state"
done <<EOF
$listing
EOF

echo
if [ "$low" -gt 0 ]; then
    echo "Result: below ${threshold}% free: $low_list ($low of $total checked)."
    exit 1
fi
echo "Result: no file system is below ${threshold}% free ($total checked)."
exit 0
