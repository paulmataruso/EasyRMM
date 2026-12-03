#!/usr/bin/env bash
# Shows what this computer is: distribution, kernel, uptime, processor, memory, load, addresses and who is signed in.
#
# EasyRMM built-in script linux.system.summary. Read-only.
# Exit code 0 always. Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

if [ $# -gt 0 ]; then
    echo "Unknown argument: $1" >&2
    exit 2
fi

pair() {
    printf '%-18s %s\n' "$1:" "$2"
}

# The first line of a file, or nothing when it is not there or cannot be read.
first_line() {
    [ -r "$1" ] || return 0
    head -n 1 "$1" 2>/dev/null | tr -d '\000'
}

# A value of /proc/meminfo, in kB.
meminfo() {
    awk -v key="$1:" '$1 == key { print $2; found = 1; exit } END { if (!found) print 0 }' /proc/meminfo 2>/dev/null
}

gigabytes() {
    awk -v kb="$1" 'BEGIN { printf "%.1f", kb / 1048576 }'
}

have() {
    command -v "$1" >/dev/null 2>&1
}

# --- Computer ---
name=$(uname -n)
vendor=$(first_line /sys/class/dmi/id/sys_vendor)
model=$(first_line /sys/class/dmi/id/product_name)
hardware="$vendor $model"
if [ -z "$vendor$model" ]; then
    # Boards without DMI (most ARM computers) name themselves in the device tree.
    hardware=$(first_line /sys/firmware/devicetree/base/model)
fi
hardware=$(printf '%s' "$hardware" | sed 's/^ *//; s/ *$//')

kind="not known (systemd-detect-virt is not installed)"
if have systemd-detect-virt; then
    machine=$(systemd-detect-virt --vm 2>/dev/null)
    container=$(systemd-detect-virt --container 2>/dev/null)
    [ "$machine" = "none" ] && machine=""
    [ "$container" = "none" ] && container=""
    if [ -n "$container" ] && [ -n "$machine" ]; then
        kind="container ($container) on a virtual machine ($machine)"
    elif [ -n "$container" ]; then
        kind="container ($container)"
    elif [ -n "$machine" ]; then
        kind="virtual machine ($machine)"
    else
        kind="physical computer"
    fi
fi

echo "== Computer =="
pair "Name" "$name"
pair "Hardware" "${hardware:-not reported by the firmware}"
pair "Kind" "$kind"
echo

# --- Operating system ---
distribution=""
if [ -r /etc/os-release ]; then
    distribution=$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release | head -n 1 | tr -d '"')
fi
kernel=$(uname -r)

up_seconds=$(awk '{ print int($1) }' /proc/uptime 2>/dev/null)
up_seconds=${up_seconds:-0}
started=$(date -d "@$(($(date +%s) - up_seconds))" '+%Y-%m-%d %H:%M')
up_days=$((up_seconds / 86400))
up_text="$up_days days $((up_seconds % 86400 / 3600)) hours $((up_seconds % 3600 / 60)) minutes"

# The zone's name is where /etc/localtime points; Debian also writes it to /etc/timezone.
zone=$(readlink -f /etc/localtime 2>/dev/null | sed -n 's|^.*/zoneinfo/||p')
[ -n "$zone" ] || zone=$(first_line /etc/timezone)
zone_text="$(date '+%Z'), UTC$(date '+%:z')"
[ -n "$zone" ] && zone_text="$zone ($zone_text)"

echo "== Operating system =="
pair "Distribution" "${distribution:-not known (no /etc/os-release)}"
pair "Kernel" "$kernel"
pair "Architecture" "$(uname -m)"
pair "Last started" "$started"
pair "Up for" "$up_text"
pair "Time zone" "$zone_text"
echo

# --- Processor and memory ---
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

mem_total=$(meminfo MemTotal)
mem_available=$(meminfo MemAvailable)
swap_total=$(meminfo SwapTotal)
swap_free=$(meminfo SwapFree)
mem_used=$((mem_total - mem_available))
memory_text="$(gigabytes "$mem_used") GB used of $(gigabytes "$mem_total") GB ($(gigabytes "$mem_available") GB available)"
if [ "$swap_total" -gt 0 ]; then
    swap_text="$(gigabytes $((swap_total - swap_free))) GB used of $(gigabytes "$swap_total") GB"
else
    swap_text="none"
fi
read -r load1 load5 load15 _ </proc/loadavg

echo "== Processor and memory =="
pair "Processor" "${processor:-not known}"
pair "Sockets" "$sockets"
pair "Cores" "$cores"
pair "Logical" "$logical"
pair "Memory" "$memory_text"
pair "Swap" "$swap_text"
pair "Load" "$load1 $load5 $load15 (1, 5 and 15 minutes, on $logical logical processors)"
echo

# --- Root file system ---
echo "== Root file system =="
root_line=$(df -P -T / 2>/dev/null | tail -n +2 | head -n 1)
if [ -n "$root_line" ]; then
    read -r root_device root_type root_blocks _ root_available _ <<EOF
$root_line
EOF
    root_percent=0
    [ "$root_blocks" -gt 0 ] 2>/dev/null && root_percent=$((100 * root_available / root_blocks))
    pair "Device" "$root_device ($root_type)"
    pair "Size" "$(gigabytes "$root_blocks") GB"
    pair "Free" "$(gigabytes "$root_available") GB ($root_percent%)"
else
    echo "The root file system's size could not be read."
fi
echo

# --- Addresses ---
echo "== Addresses =="
addresses=""
if have ip; then
    addresses=$(ip -o addr show scope global 2>/dev/null | awk '{ printf "%-18s %s\n", $2, $4 }')
elif have hostname; then
    addresses=$(hostname -I 2>/dev/null | tr ' ' '\n' | sed '/^$/d')
fi
if ! have ip && ! have hostname; then
    echo "Not known: the ip command (iproute2) is not installed."
elif [ -z "$addresses" ]; then
    echo "No address beyond this computer itself."
else
    address_count=$(printf '%s\n' "$addresses" | wc -l)
    printf '%s\n' "$addresses" | head -n 40
    [ "$address_count" -gt 40 ] && echo "... and $((address_count - 40)) more."
fi
echo

# --- Signed in ---
echo "== Signed in =="
# systemd's login manager knows the sessions on every current distribution; the older utmp file, which "who" reads,
# is no longer written by all of them.
sessions=""
if have loginctl; then
    for id in $(loginctl list-sessions --no-legend 2>/dev/null | awk '{ print $1 }'); do
        properties=$(loginctl show-session "$id" -p Name -p Class -p State -p Type -p TTY -p Service -p RemoteHost -p Timestamp 2>/dev/null)
        property() {
            printf '%s\n' "$properties" | sed -n "s/^$1=//p" | head -n 1
        }
        # Only people: not the display manager's greeter, and not the per-user service manager.
        [ "$(property Class)" = "user" ] || continue
        [ "$(property State)" = "closing" ] && continue
        # A terminal where there is one; otherwise what opened the session (sshd without a terminal, a desktop).
        where=$(property TTY)
        [ -n "$where" ] || where=$(property Service)
        [ -n "$where" ] || where=$(property Type)
        from=$(property RemoteHost)
        since=$(property Timestamp)
        sessions="${sessions}$(printf '%-18s %-12s since %s%s' "$(property Name)" "$where" "${since#* }" "${from:+ from $from}")
"
    done
fi
if [ -z "$sessions" ] && have who; then
    sessions=$(who 2>/dev/null)
fi
if ! have loginctl && ! have who; then
    echo "Not known: neither loginctl nor who is installed."
elif [ -z "$sessions" ]; then
    echo "Nobody is signed in."
else
    printf '%s\n' "$sessions" | sed '/^$/d' | head -n 40
fi
echo

echo "Result: $name, ${distribution:-Linux}, kernel $kernel, up for $up_days days."
exit 0
