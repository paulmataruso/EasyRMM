#!/usr/bin/env bash
# Lists the mounted file systems and fails when one that /etc/fstab names is not mounted or has become read-only.
#
# EasyRMM built-in script linux.disk.mounts-check. Read-only.
# Exit code 0: every file system that /etc/fstab says to mount is mounted, and none is read-only against it.
# Exit code 1: one is not mounted, or is mounted read-only although /etc/fstab says read-write.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

if [ $# -gt 0 ]; then
    echo "Unknown argument: $1" >&2
    exit 2
fi

# "1 entry", "2 entries".
entries_text() {
    if [ "$1" -eq 1 ]; then echo "1 entry"; else echo "$1 entries"; fi
}

# /etc/fstab and /proc/self/mounts write a space in a path as \040 (and so on, in octal). This prints the path.
readable() {
    printf '%b' "${1//\\/\\0}"
}

# Whether a comma-separated list of mount options has the option.
has_option() {
    case ",$1," in
        *",$2,"*) return 0 ;;
    esac
    return 1
}

# Prints lines of fields separated by "|" as a table whose columns are as wide as their widest value.
table() {
    awk -F '|' '
        {
            for (i = 1; i <= NF; i++) {
                cell[NR, i] = $i
                if (length($i) > width[i]) width[i] = length($i)
            }
            if (NF > columns) columns = NF
        }
        END {
            for (r = 1; r <= NR; r++) {
                line = ""
                for (i = 1; i <= columns; i++) line = line sprintf("%-" width[i] "s  ", cell[r, i])
                sub(/ +$/, "", line)
                print line
            }
        }'
}

if [ ! -r /proc/self/mounts ]; then
    echo "Result: what is mounted cannot be read here (/proc/self/mounts)."
    exit 1
fi

# --- What is mounted now. The kernel's own list: its options start with "ro" when a file system is read-only,
# also when the kernel made it so after an error. Where several are mounted on one folder, the last is on top. ---
declare -A mounted_type mounted_options
mounted_rows=""
mounted_count=0
while read -r device point type options _; do
    mounted_type["$point"]=$type
    mounted_options["$point"]=$options
    # Real file systems only: nothing the kernel makes up, no container layers, no package images.
    case "$type" in
        proc | sysfs | devtmpfs | devpts | tmpfs | ramfs | rootfs | cgroup | cgroup2 | pstore | bpf | securityfs) continue ;;
        debugfs | tracefs | configfs | fusectl | mqueue | hugetlbfs | autofs | binfmt_misc | rpc_pipefs | nsfs) continue ;;
        efivarfs | selinuxfs | squashfs | overlay | nfsd | sunrpc | fuse.lxcfs | fuse.gvfsd-fuse | fuse.portal) continue ;;
        fuse.snapfuse | fuse.squashfuse) continue ;;
    esac
    mode="read-write"
    has_option "$options" ro && mode="read-only"
    mounted_count=$((mounted_count + 1))
    [ "$mounted_count" -le 100 ] && mounted_rows="${mounted_rows}$(readable "$point")|${type}|${mode}|$(readable "$device")
"
done </proc/self/mounts

echo "== Mounted file systems =="
if [ "$mounted_count" -eq 0 ]; then
    echo "None, besides the kernel's own and container layers."
else
    {
        echo "Mounted on|Type|Mode|Device"
        printf '%s' "$mounted_rows"
    } | table
    [ "$mounted_count" -gt 100 ] && echo "... and $((mounted_count - 100)) more."
fi
echo

# --- What /etc/fstab says should be mounted ---
echo "== /etc/fstab =="
expected=0
missing=0
missing_list=""
read_only=0
read_only_list=""
fstab_rows=""
if [ -r /etc/fstab ]; then
    while read -r spec point type options _; do
        case "$spec" in
            '' | \#*) continue ;;
        esac
        [ -n "$point" ] || continue
        # Swap is not mounted on a folder.
        [ "$type" = "swap" ] && continue
        case "$point" in
            none | swap) continue ;;
        esac
        options=${options:-defaults}
        # The same folder as the kernel names it: without a slash at the end.
        [ "$point" != "/" ] && point=${point%/}
        now_type=${mounted_type["$point"]:-}
        now_options=${mounted_options["$point"]:-}
        on_demand=0
        if has_option "$options" x-systemd.automount || has_option "$options" comment=systemd.automount; then
            on_demand=1
        fi
        if has_option "$options" noauto && [ "$on_demand" -eq 0 ]; then
            # Mounted by hand or by a program when needed: either state is fine.
            if [ -n "$now_type" ]; then state="mounted (fstab: not at start)"; else state="not mounted, as fstab says (noauto)"; fi
        elif [ -z "$now_type" ]; then
            expected=$((expected + 1))
            missing=$((missing + 1))
            missing_list="${missing_list:+$missing_list, }$(readable "$point")"
            state="NOT MOUNTED"
            has_option "$options" nofail && state="NOT MOUNTED (nofail: the computer starts without it)"
            [ "$on_demand" -eq 1 ] && state="NOT MOUNTED (and not waiting to be mounted when first used)"
        elif [ "$now_type" = "autofs" ]; then
            expected=$((expected + 1))
            state="mounted when first used (waiting)"
        elif has_option "$now_options" ro && ! has_option "$options" ro; then
            expected=$((expected + 1))
            read_only=$((read_only + 1))
            read_only_list="${read_only_list:+$read_only_list, }$(readable "$point")"
            state="READ-ONLY, though fstab says read-write"
        else
            expected=$((expected + 1))
            state="mounted"
            has_option "$now_options" ro && state="mounted read-only, as fstab says"
        fi
        fstab_rows="${fstab_rows}$(readable "$point")|${type}|${state}|$(readable "$spec")
"
    done </etc/fstab
fi
if [ -z "$fstab_rows" ]; then
    if [ -r /etc/fstab ]; then
        echo "It names no file system to mount."
    else
        echo "There is no /etc/fstab."
    fi
else
    {
        echo "Mount on|Type|State|Device"
        printf '%s' "$fstab_rows" | head -n 200
    } | table
fi
echo

if [ "$missing" -gt 0 ] || [ "$read_only" -gt 0 ]; then
    problems=""
    [ "$missing" -gt 0 ] && problems="not mounted though /etc/fstab says so: $missing_list"
    [ "$read_only" -gt 0 ] && problems="${problems:+$problems; }read-only though /etc/fstab says read-write: $read_only_list"
    echo "Result: $problems."
    exit 1
fi
if [ "$expected" -eq 0 ]; then
    echo "Result: /etc/fstab names no file system that should be mounted now; $mounted_count are mounted."
    exit 0
fi
echo "Result: every file system that /etc/fstab says to mount is mounted ($(entries_text "$expected")), and none is read-only against it."
exit 0
