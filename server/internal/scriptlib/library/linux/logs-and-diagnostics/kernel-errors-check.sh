#!/usr/bin/env bash
# Looks through the kernel's log for out-of-memory kills, disk, file system and hardware errors and kernel faults.
#
# EasyRMM built-in script linux.logs.kernel-errors-check. Read-only.
# Exit code 0: none of them is in the kernel's log of the period, or the log cannot be read here.
# Exit code 1: at least one is. Exit code 2: the arguments were not understood.
#
# What it looks for, as the kernel writes it (the patterns are in the awk program below):
#   Out-of-memory killer
#     "Out of memory: Killed process 1234 (java)"; before Linux 4.19 "Out of memory: Kill process 1234 (java)";
#     for a memory limit of a control group "Memory cgroup out of memory: Killed process 1234 (java)".
#   Disk input and output
#     "I/O error, dev sda, sector 12345", "Buffer I/O error on dev sda1", "critical medium error, dev sda",
#     "ata1.00: failed command: READ FPDMA QUEUED", "Sense Key : Medium Error", "Unrecovered read error",
#     "nvme0n1: I/O Cmd(0x2) @ LBA 0, 8 blocks, I/O Error", and from software RAID "Disk failure on sdb1".
#     Not counted: the same about a floppy or optical drive (fd0, sr0), which only says that no disc is in it.
#   File systems
#     "EXT4-fs error (device sda1)", "EXT4-fs (sda1): error count since last fsck", "mounting fs with errors",
#     "Remounting filesystem read-only", "Aborting journal on device", "JBD2: Error", "JBD2: Detected IO errors",
#     "XFS (sda1): ... Corruption / Internal error / xfs_do_force_shutdown / Shutting down filesystem / I/O error",
#     "BTRFS error", "BTRFS critical", "BTRFS: error", "FAT-fs (sdb1): error".
#   Hardware (machine checks, memory)
#     "[Hardware Error]", "Machine Check Exception", "Machine check events logged",
#     "EDAC MC0: 1 CE ..." and "EDAC MC0: 1 UE ..." (corrected and uncorrected memory errors).
#   Kernel faults
#     "kernel BUG at", "BUG: unable to handle", "BUG: kernel NULL pointer dereference", "Oops: 0000",
#     "general protection fault, probably for ..." and "general protection fault: 0000" (the kernel's own),
#     "Kernel panic", "BUG: soft lockup", "task ... blocked for more than 120 seconds".
#     Not counted: a program that crashed, which the kernel logs as "traps: name[1234] general protection fault ip:".
set -u
export LC_ALL=C

days=7
while [ $# -gt 0 ]; do
    case "$1" in
        --days)
            [ $# -ge 2 ] || { echo "The option --days needs a value." >&2; exit 2; }
            days="$2"
            shift 2
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done
case "$days" in
    '' | *[!0-9]* | ???*) echo "The value of --days must be a whole number from 1 to 90." >&2; exit 2 ;;
esac
days=$((10#$days))
if [ "$days" -lt 1 ] || [ "$days" -gt 90 ]; then
    echo "The value of --days must be a whole number from 1 to 90." >&2
    exit 2
fi

have() {
    command -v "$1" >/dev/null 2>&1
}

# The journal keeps the kernel's messages across restarts. Without it there is only the kernel's own buffer
# (dmesg), which starts at the last start and forgets its oldest lines.
if have journalctl && [ -n "$(journalctl -q --no-pager _TRANSPORT=kernel -n 1 -o cat 2>/dev/null)" ]; then
    origin="the journal"
    period="of the last $days days"
    [ "$days" -eq 1 ] && period="of the last day"
    read_log() {
        journalctl -q --no-pager _TRANSPORT=kernel --since "-${days}d" -o short-iso 2>/dev/null
    }
elif have dmesg && dmesg >/dev/null 2>&1; then
    origin="the kernel's own buffer, which keeps only its latest lines"
    period="since the last start"
    read_log() {
        dmesg --time-format iso 2>/dev/null || dmesg 2>/dev/null
    }
else
    echo "Result: the kernel's log cannot be read here: the journal holds no kernel messages and dmesg is not allowed (as in a container)."
    exit 0
fi

# One pass: each line is counted under the first kind it fits, and the latest three of each kind are kept.
findings=$(read_log | awk '
    function note(kind) {
        count[kind]++
        line = $0
        if (length(line) > 300) line = substr(line, 1, 297) "..."
        third[kind] = second[kind]; second[kind] = first[kind]; first[kind] = line
    }
    { lines++ }
    /[Oo]ut of memory: Kill(ed)? process/ { note("memory"); next }
    /(I\/O error, dev |Buffer I\/O error on dev )(fd|sr)[0-9]/ { next }
    /I\/O error, dev [a-z]/ || /Buffer I\/O error on dev/ || /critical (medium|target) error, dev/ { note("disk"); next }
    /ata[0-9.]+: failed command:/ || /Medium Error/ || /Unrecovered read error/ { note("disk"); next }
    /nvme[0-9a-z]+: I\/O Cmd.*I\/O Error/ || /Disk failure on [a-z]/ { note("disk"); next }
    /EXT[234]-fs error/ || /EXT4-fs \([^)]*\): error count since last fsck/ || /mounting fs with errors/ { note("filesystem"); next }
    /Remounting filesystem read-only/ || /Aborting journal on device/ || /JBD2: (Error|Detected IO errors)/ { note("filesystem"); next }
    /XFS \([^)]*\): .*(Corruption|corruption|Internal error|xfs_do_force_shutdown|Shutting down filesystem|I\/O [Ee]rror)/ { note("filesystem"); next }
    /BTRFS (error|critical)/ || /BTRFS: error/ || /FAT-fs \([^)]*\): error/ { note("filesystem"); next }
    /\[Hardware Error\]/ || /Machine Check Exception/ || /Machine check events logged/ || /EDAC [^:]*: [0-9]+ [CU]E / { note("hardware"); next }
    /kernel BUG at / || /BUG: unable to handle/ || /BUG: kernel NULL pointer dereference/ || /Oops: [0-9]/ { note("fault"); next }
    /general protection fault(,|: )/ || /Kernel panic/ || /BUG: soft lockup/ || /blocked for more than [0-9]+ seconds/ { note("fault"); next }
    END {
        print "lines|" lines + 0
        split("memory disk filesystem hardware fault", kinds, " ")
        for (i = 1; i <= 5; i++) {
            kind = kinds[i]
            print "count|" kind "|" count[kind] + 0
            if (third[kind] != "") print "line|" kind "|" third[kind]
            if (second[kind] != "") print "line|" kind "|" second[kind]
            if (first[kind] != "") print "line|" kind "|" first[kind]
        }
    }')

lines_read=$(printf '%s\n' "$findings" | sed -n 's/^lines|//p')
count_of() {
    printf '%s\n' "$findings" | sed -n "s/^count|$1|//p"
}
section() {
    local kind=$1 title=$2 found
    found=$(count_of "$kind")
    echo "== $title =="
    if [ "${found:-0}" -eq 0 ]; then
        echo "None."
    else
        [ "$found" -gt 3 ] && echo "$found lines; the latest 3:"
        printf '%s\n' "$findings" | sed -n "s/^line|$kind|//p"
    fi
    echo
}

echo "Read: the kernel's log $period, ${lines_read:-0} lines, from $origin."
echo
section memory "Out-of-memory killer"
section disk "Disk input and output errors"
section filesystem "File system errors"
section hardware "Hardware errors (machine checks, memory)"
section fault "Kernel faults"

summary=""
add() {
    local found
    found=$(count_of "$1")
    [ "${found:-0}" -gt 0 ] || return 0
    if [ "$found" -eq 1 ]; then
        summary="${summary:+$summary, }1 $2"
    else
        summary="${summary:+$summary, }$found $2s"
    fi
}
add memory "out-of-memory kill"
add disk "disk input and output error line"
add filesystem "file system error line"
add hardware "hardware error line"
add fault "kernel fault line"
if [ -n "$summary" ]; then
    echo "Result: the kernel's log $period has $summary."
    exit 1
fi
echo "Result: no out-of-memory kill and no disk, file system, hardware or kernel fault in the kernel's log $period."
exit 0
