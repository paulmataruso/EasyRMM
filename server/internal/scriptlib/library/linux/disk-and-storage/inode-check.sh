#!/usr/bin/env bash
# Lists the free inodes of every mounted file system and fails when one has fewer than the threshold.
#
# EasyRMM built-in script linux.disk.inode-check. Read-only.
# Exit code 0: every file system has at least the threshold of its inodes free. Exit code 1: at least one has fewer.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

threshold=10
while [ $# -gt 0 ]; do
    case "$1" in
        --threshold-percent)
            [ $# -ge 2 ] || { echo "The option --threshold-percent needs a value." >&2; exit 2; }
            threshold="$2"
            shift 2
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done
case "$threshold" in
    '' | *[!0-9]* | ???*) echo "The threshold must be a whole number from 1 to 99." >&2; exit 2 ;;
esac
threshold=$((10#$threshold))
if [ "$threshold" -lt 1 ] || [ "$threshold" -gt 99 ]; then
    echo "The threshold must be a whole number from 1 to 99." >&2
    exit 2
fi

# An inode is what a file system keeps for each file and folder. A file system that has run out of them takes no
# new file, however much space is free: millions of small files (sessions, mail queues, caches) do that.
# Real file systems only, as in the disk space check: no tmpfs, devtmpfs, overlay, squashfs or efivarfs.
listing=$(df -P -T -i -x tmpfs -x devtmpfs -x overlay -x squashfs -x efivarfs 2>/dev/null | tail -n +2)

low=0
total=0
low_list=""
rows=""
while read -r _device type inodes _used free _percent mount; do
    # A file system that does not count inodes (btrfs, FAT, some network ones) reports none or a dash.
    [ "$inodes" -gt 0 ] 2>/dev/null || continue
    [ "$free" -ge 0 ] 2>/dev/null || continue
    total=$((total + 1))
    free_percent=$((100 * free / inodes))
    state="ok"
    if [ "$free_percent" -lt "$threshold" ]; then
        state="LOW"
        low=$((low + 1))
        low_list="${low_list:+$low_list, }$mount"
    fi
    rows="${rows}$(printf '%-28s %-8s %12s %12s %7s  %s' "$mount" "$type" "$inodes" "$free" "$free_percent" "$state")
"
done <<EOF
$listing
EOF

if [ "$total" -eq 0 ]; then
    echo "Result: no mounted file system counts inodes, so there is nothing to check."
    exit 0
fi

printf '%-28s %-8s %12s %12s %7s  %s\n' "Mounted on" "Type" "Inodes" "Free" "Free %" "State"
printf '%s' "$rows"
echo
if [ "$low" -gt 0 ]; then
    echo "Result: below ${threshold}% free inodes: $low_list ($low of $total checked)."
    exit 1
fi
echo "Result: no file system is below ${threshold}% free inodes ($total checked)."
exit 0
