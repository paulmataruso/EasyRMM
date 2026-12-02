#!/usr/bin/env bash
# Lists the computer's hardware: maker, model and serial number, processor, memory modules, disks and network adapters.
#
# EasyRMM built-in script linux.hardware.inventory. Read-only.
# Exit code 0 always. Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

if [ $# -gt 0 ]; then
    echo "Unknown argument: $1" >&2
    exit 2
fi

have() {
    command -v "$1" >/dev/null 2>&1
}

pair() {
    printf '%-18s %s\n' "$1:" "$2"
}

# "1 disk", "2 disks".
count() {
    if [ "$1" -eq 1 ]; then echo "1 $2"; else echo "$1 $2s"; fi
}

# The first line of a file without spaces around it, or nothing when it is not there or cannot be read.
first_line() {
    [ -r "$1" ] || return 0
    head -n 1 "$1" 2>/dev/null | tr -d '\000' | sed 's/^ *//; s/ *$//'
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

# --- System: what the firmware says of itself (DMI), which a root user can read from /sys. ---
dmi=/sys/class/dmi/id
vendor=$(first_line "$dmi/sys_vendor")
model=$(first_line "$dmi/product_name")
serial=$(first_line "$dmi/product_serial")
if [ -z "$vendor$model" ]; then
    # Boards without DMI (most ARM computers) name themselves in the device tree.
    model=$(first_line /sys/firmware/devicetree/base/model)
    serial=$(first_line /sys/firmware/devicetree/base/serial-number)
fi

case "$(first_line "$dmi/chassis_type")" in
    3 | 4 | 5 | 6 | 7 | 15 | 16 | 24) chassis="desktop" ;;
    13) chassis="all in one" ;;
    35 | 36) chassis="mini PC" ;;
    8 | 9 | 10 | 14) chassis="laptop" ;;
    30 | 31 | 32 | 11) chassis="tablet or convertible" ;;
    17 | 23) chassis="server" ;;
    25 | 28 | 29) chassis="blade or multi-system" ;;
    33 | 34) chassis="embedded" ;;
    *) chassis="" ;;
esac

firmware="$(first_line "$dmi/bios_vendor") $(first_line "$dmi/bios_version")"
firmware=$(printf '%s' "$firmware" | sed 's/^ *//; s/ *$//')
# The firmware's date is month/day/year.
firmware_date=$(first_line "$dmi/bios_date" | awk -F / 'NF == 3 { printf "%s-%s-%s", $3, $1, $2 }')
board="$(first_line "$dmi/board_vendor") $(first_line "$dmi/board_name")"
board=$(printf '%s' "$board" | sed 's/^ *//; s/ *$//')

echo "== System =="
pair "Manufacturer" "${vendor:-not reported by the firmware}"
pair "Model" "${model:-not reported by the firmware}"
pair "Serial number" "${serial:-not reported by the firmware}"
[ -n "$chassis" ] && pair "Chassis" "$chassis"
[ -n "$board" ] && pair "Board" "$board"
[ -n "$firmware" ] && pair "Firmware" "$firmware${firmware_date:+ ($firmware_date)}"
echo

# --- Processor ---
processor=$(awk '/^model name/ { sub(/^[^:]*:[ \t]*/, ""); print; exit }' /proc/cpuinfo 2>/dev/null)
if [ -z "$processor" ] && have lscpu; then
    processor=$(lscpu 2>/dev/null | awk '/^Model name:/ { sub(/^[^:]*:[ \t]*/, ""); print; exit }')
fi
logical=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null)
if [ "${logical:-0}" -eq 0 ] 2>/dev/null; then
    logical=$(nproc --all 2>/dev/null)
fi
logical=${logical:-1}
sockets=$(awk '/^physical id/ { ids[$NF] = 1 } END { n = 0; for (i in ids) n++; print n }' /proc/cpuinfo 2>/dev/null)
cores=$(awk '/^physical id/ { p = $NF } /^core id/ { ids[p ":" $NF] = 1 } END { n = 0; for (i in ids) n++; print n }' /proc/cpuinfo 2>/dev/null)
# A virtual machine or an ARM board may not say which socket and core a processor is.
[ "${sockets:-0}" -gt 0 ] 2>/dev/null || sockets=1
[ "${cores:-0}" -gt 0 ] 2>/dev/null || cores=$logical

echo "== Processor =="
pair "Processor" "${processor:-not known}"
pair "Architecture" "$(uname -m)"
pair "Sockets" "$sockets"
pair "Cores" "$cores"
pair "Logical" "$logical"
echo

# --- Memory ---
echo "== Memory =="
usable_kb=$(awk '$1 == "MemTotal:" { print $2; exit }' /proc/meminfo 2>/dev/null)
memory_gb=$(awk -v kb="${usable_kb:-0}" 'BEGIN { printf "%.1f", kb / 1048576 }')
pair "Usable" "$memory_gb GB"
modules=""
if have dmidecode; then
    # One record per memory slot (DMI type 17). An empty slot has the size "No Module Installed".
    modules=$(dmidecode -t 17 2>/dev/null | awk '
        function value(line) { sub(/^[^:]*:[ \t]*/, "", line); gsub(/\|/, "/", line); sub(/[ \t]+$/, "", line); return line }
        function flush() {
            if (!in_device) return
            if (size ~ /^[0-9]/) {
                split(size, part, " ")
                megabytes = part[1]
                if (part[2] == "GB") megabytes = part[1] * 1024
                if (part[2] == "TB") megabytes = part[1] * 1048576
                if (part[2] == "kB") megabytes = part[1] / 1024
                total += megabytes
                filled++
                print "M|" slot "|" size "|" type "|" speed "|" maker "|" part_number
            } else {
                empty++
            }
            in_device = 0
        }
        /^Memory Device/ { flush(); in_device = 1; size = slot = type = speed = maker = part_number = ""; next }
        /^Handle / { flush(); next }
        in_device && /^[ \t]*Size:/ { size = value($0) }
        in_device && /^[ \t]*Locator:/ { slot = value($0) }
        in_device && /^[ \t]*Type:/ { type = value($0) }
        in_device && /^[ \t]*Speed:/ { speed = value($0) }
        in_device && /^[ \t]*Manufacturer:/ { maker = value($0) }
        in_device && /^[ \t]*Part Number:/ { part_number = value($0) }
        END { flush(); printf "T|%d|%d|%.1f\n", filled, empty, total / 1024 }')
fi
module_rows=$(printf '%s\n' "$modules" | sed -n 's/^M|//p')
module_totals=$(printf '%s\n' "$modules" | sed -n 's/^T|//p')
module_count=0
if [ -n "$module_rows" ]; then
    IFS='|' read -r module_count empty_slots installed_gb <<EOF
$module_totals
EOF
    pair "Installed" "$installed_gb GB in $(count "$module_count" module), $(count "$empty_slots" slot) empty"
    memory_gb=$installed_gb
    echo
    {
        echo "Slot|Size|Type|Speed|Maker|Part number"
        printf '%s\n' "$module_rows" | head -n 64
    } | table
    [ "$module_count" -gt 64 ] && echo "... and $((module_count - 64)) more modules."
elif have dmidecode; then
    echo "The firmware does not list the memory modules."
else
    echo "The memory modules are listed where dmidecode is installed."
fi
echo

# --- Disks ---
echo "== Disks =="
disk_count=0
if have lsblk; then
    listing=$(lsblk -d -n -b -P -o NAME,TYPE,SIZE,ROTA,TRAN,MODEL,SERIAL 2>/dev/null)
    # An old lsblk does not know every column.
    [ -n "$listing" ] || listing=$(lsblk -d -n -b -P -o NAME,TYPE,SIZE,ROTA,MODEL 2>/dev/null)
    rows=""
    while IFS= read -r line; do
        name="" type="" size=0 rotating="" bus="" disk_model="" disk_serial=""
        [[ $line =~ NAME=\"([^\"]*)\" ]] && name=${BASH_REMATCH[1]}
        [[ $line =~ TYPE=\"([^\"]*)\" ]] && type=${BASH_REMATCH[1]}
        [[ $line =~ SIZE=\"([0-9]*)\" ]] && size=${BASH_REMATCH[1]}
        [[ $line =~ ROTA=\"([^\"]*)\" ]] && rotating=${BASH_REMATCH[1]}
        [[ $line =~ TRAN=\"([^\"]*)\" ]] && bus=${BASH_REMATCH[1]}
        [[ $line =~ MODEL=\"([^\"]*)\" ]] && disk_model=${BASH_REMATCH[1]}
        [[ $line =~ SERIAL=\"([^\"]*)\" ]] && disk_serial=${BASH_REMATCH[1]}
        # Disks only: no loop devices, optical drives, compressed memory (zram) or empty card readers.
        [ "$type" = "disk" ] || continue
        case "$name" in
            zram* | ram* | nbd* | fd[0-9]*) continue ;;
        esac
        [ "${size:-0}" -gt 0 ] 2>/dev/null || continue
        case "$rotating" in
            1) kind="rotating" ;;
            0) kind="solid state" ;;
            *) kind="-" ;;
        esac
        disk_model=$(printf '%s' "$disk_model" | sed 's/ *$//; s/|/\//g')
        disk_count=$((disk_count + 1))
        rows="${rows}${name}|$(awk -v b="$size" 'BEGIN { printf "%.1f", b / 1073741824 }')|${kind}|${bus:--}|${disk_model:--}|${disk_serial:--}
"
    done <<EOF
$listing
EOF
    if [ "$disk_count" -eq 0 ]; then
        echo "No disk was found."
    else
        {
            echo "Name|Size GB|Kind|Bus|Model|Serial"
            printf '%s' "$rows" | head -n 100
        } | table
        [ "$disk_count" -gt 100 ] && echo "... and $((disk_count - 100)) more disks."
    fi
else
    echo "The disks are listed where lsblk (util-linux) is installed."
fi
echo

# --- Network adapters: the interfaces that belong to a device, which leaves out bridges, bonds and tunnels. ---
echo "== Network adapters =="
adapter_count=0
rows=""
for path in /sys/class/net/*; do
    [ -e "$path/device" ] || continue
    adapter_count=$((adapter_count + 1))
    speed=$(first_line "$path/speed")
    case "$speed" in
        '' | *[!0-9]* | 0) speed="-" ;;
        *) speed="$speed Mb/s" ;;
    esac
    driver=$(readlink -f "$path/device/driver" 2>/dev/null)
    mac=$(first_line "$path/address")
    state=$(first_line "$path/operstate")
    rows="${rows}${path##*/}|${mac:--}|${state:--}|${speed}|${driver##*/}
"
done
if [ "$adapter_count" -eq 0 ]; then
    echo "No hardware network adapter (a container has only virtual interfaces)."
else
    {
        echo "Name|MAC|State|Speed|Driver"
        printf '%s' "$rows" | head -n 100
    } | table
    [ "$adapter_count" -gt 100 ] && echo "... and $((adapter_count - 100)) more adapters."
fi
echo

identity=$(printf '%s' "$vendor $model" | sed 's/^ *//; s/ *$//')
echo "Result: ${identity:-a computer whose firmware does not name it}${serial:+, serial $serial}: $sockets x ${processor:-processor not known} ($(count "$cores" core)), $memory_gb GB memory, $(count "$disk_count" disk), $(count "$adapter_count" "network adapter")."
exit 0
