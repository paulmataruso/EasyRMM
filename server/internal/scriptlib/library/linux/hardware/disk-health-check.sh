#!/usr/bin/env bash
# Shows each disk's own health verdict (SMART) and the state of software RAID arrays, and fails when one is bad.
#
# EasyRMM built-in script linux.hardware.disk-health-check. Read-only.
# Exit code 0: no disk fails its SMART verdict and no array is degraded, or there is nothing here to check.
# Exit code 1: a disk fails its SMART verdict, or a software RAID array is degraded or inactive.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

if [ $# -gt 0 ]; then
    echo "Unknown argument: $1" >&2
    exit 2
fi

have() {
    command -v "$1" >/dev/null 2>&1
}

# "1 disk", "2 disks".
count() {
    if [ "$1" -eq 1 ]; then echo "1 $2"; else echo "$1 $2s"; fi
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

# --- Disks: what each says of itself through SMART ---
echo "== Disks (SMART) =="
disks=0
passed=0
failed=0
failed_list=""
unsupported=0
unread=0
if have smartctl; then
    # "smartctl --scan" names every disk it can ask and how: "/dev/sda -d sat # ...".
    scan=$(timeout 60 smartctl --scan 2>/dev/null | awk '$1 ~ /^\// && $2 == "-d" { print $1, $3 }' | head -n 64)
    rows=""
    while read -r device type; do
        [ -n "$device" ] || continue
        disks=$((disks + 1))
        # -n standby: a disk that sleeps is not woken for this.
        answer=$(timeout 60 smartctl -n standby -H -i -d "$type" "$device" 2>&1)
        code=$?
        model=$(printf '%s\n' "$answer" | sed -n 's/^\(Device Model\|Model Number\|Product\): *//p' | head -n 1 | sed 's/ *$//; s/|/\//g')
        serial=$(printf '%s\n' "$answer" | sed -n 's/^Serial [Nn]umber: *//p' | head -n 1 | sed 's/ *$//')
        ata=$(printf '%s\n' "$answer" | sed -n 's/^SMART overall-health self-assessment test result: *//p' | head -n 1)
        scsi=$(printf '%s\n' "$answer" | sed -n 's/^SMART Health Status: *//p' | head -n 1)
        # Bit 3 of smartctl's exit code says that the disk reports itself as failing.
        if [ $((code & 8)) -ne 0 ] || [ "${ata#FAILED}" != "$ata" ] || { [ -n "$scsi" ] && [ "${scsi#OK}" = "$scsi" ]; }; then
            health="FAILING${scsi:+ ($scsi)}"
            failed=$((failed + 1))
            failed_list="${failed_list:+$failed_list, }$device"
        elif [ "$ata" = "PASSED" ] || [ "${scsi#OK}" != "$scsi" ]; then
            health="passed"
            passed=$((passed + 1))
        elif printf '%s\n' "$answer" | grep -q -i -E 'STANDBY|SLEEP'; then
            health="asleep, not woken"
            unread=$((unread + 1))
        elif printf '%s\n' "$answer" | grep -q -i -E 'lacks SMART capability|does not support SMART|SMART support is: *Unavailable'; then
            health="no SMART (a virtual disk or a plain controller)"
            unsupported=$((unsupported + 1))
        elif printf '%s\n' "$answer" | grep -q -E 'SMART support is: *Disabled'; then
            health="SMART is turned off on the disk"
            unsupported=$((unsupported + 1))
        else
            health="could not be read (smartctl exit code $code)"
            unread=$((unread + 1))
        fi
        rows="${rows}${device}|${type}|${model:--}|${serial:--}|${health}
"
    done <<EOF
$scan
EOF
    if [ "$disks" -eq 0 ]; then
        echo "smartctl found no disk to ask."
    else
        {
            echo "Device|Type|Model|Serial|Health"
            printf '%s' "$rows"
        } | table
    fi
else
    echo "smartmontools is not installed, so the disks cannot be asked."
fi
echo

# --- Software RAID: /proc/mdstat ---
# An array's lines look like this; "[2/1] [U_]" says that one of two members is missing:
#   md0 : active raid1 sdb1[1] sda1[0]
#         976630464 blocks super 1.2 [2/2] [UU]
#         [==>......]  recovery = 12.6% (123456/976630464) finish=127.5min speed=96000K/sec
echo "== Software RAID =="
arrays=0
bad_arrays=0
bad_list=""
array_rows=""
if [ -r /proc/mdstat ]; then
    array_rows=$(awk '
        function flush() {
            if (name == "") return
            health = "ok"
            if (state != "active") health = "INACTIVE"
            else if (pattern ~ /_/ || (total != "" && up != total)) health = "DEGRADED"
            if (faulty > 0) health = health ", " faulty " faulty"
            if (progress != "") health = health ", " progress
            print name "|" (level == "" ? "-" : level) "|" state "|" (total == "" ? "-" : up " of " total) "|" health
            name = ""
        }
        /^md[^ ]* : / {
            flush()
            name = $1; state = $3; level = ""; total = ""; up = ""; pattern = ""; progress = ""; faulty = 0
            for (i = 4; i <= NF; i++) {
                if ($i ~ /^\(/) continue
                if ($i ~ /\[[0-9]+\]/) { if ($i ~ /\(F\)/) faulty++ }
                else if (level == "") level = $i
            }
            next
        }
        name != "" && /blocks/ {
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^\[[0-9]+\/[0-9]+\]$/) { split(substr($i, 2, length($i) - 2), n, "/"); total = n[1]; up = n[2] }
                else if ($i ~ /^\[[U_]+\]$/) pattern = $i
            }
            next
        }
        name != "" && /(recovery|resync|reshape|check) *=/ {
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^(recovery|resync|reshape|check)$/) { progress = $i " " $(i + 2); break }
                if ($i ~ /^(recovery|resync|reshape|check)=/) { progress = $i; break }
            }
            next
        }
        /^$/ || /^unused devices/ { flush() }
        END { flush() }' /proc/mdstat 2>/dev/null)
fi
if [ -n "$array_rows" ]; then
    arrays=$(printf '%s\n' "$array_rows" | wc -l)
    bad_list=$(printf '%s\n' "$array_rows" | awk -F '|' '$5 ~ /DEGRADED|INACTIVE/ { printf "%s%s", sep, $1; sep = ", " }')
    bad_arrays=$(printf '%s\n' "$array_rows" | awk -F '|' '$5 ~ /DEGRADED|INACTIVE/ { n++ } END { print n + 0 }')
    {
        echo "Array|Level|State|Members|Health"
        printf '%s\n' "$array_rows" | head -n 100
    } | table
else
    echo "No software RAID array."
fi
echo

if [ "$failed" -gt 0 ] || [ "$bad_arrays" -gt 0 ]; then
    problems=""
    [ "$failed" -gt 0 ] && problems="$(count "$failed" disk) failing by SMART ($failed_list)"
    [ "$bad_arrays" -gt 0 ] && problems="${problems:+$problems; }$(count "$bad_arrays" "software RAID array") degraded or inactive ($bad_list)"
    echo "Result: $problems."
    exit 1
fi
if ! have smartctl && [ "$arrays" -eq 0 ]; then
    echo "Result: nothing was checked: smartmontools is needed to check disks, and there is no software RAID array."
    exit 0
fi
summary=""
if have smartctl; then
    if [ "$passed" -gt 0 ]; then
        summary="$(count "$passed" disk) passed SMART"
        [ "$unsupported" -gt 0 ] && summary="$summary, $unsupported without SMART"
        [ "$unread" -gt 0 ] && summary="$summary, $unread not read"
    elif [ "$disks" -eq 0 ]; then
        summary="smartctl found no disk"
    else
        summary="no disk gave a SMART verdict ($disks asked; virtual disks give none)"
    fi
else
    summary="the disks were not asked (smartmontools is not installed)"
fi
if [ "$arrays" -gt 0 ]; then
    summary="$summary; $(count "$arrays" "software RAID array") complete"
fi
echo "Result: $summary."
exit 0
