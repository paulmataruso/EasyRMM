#!/usr/bin/env bash
# Says whether the clock is synchronized, by which time service, from which source and how far it is off.
#
# EasyRMM built-in script linux.system.time-sync-check. Read-only.
# Exit code 0: the clock is synchronized, or nothing here can tell. Exit code 1: the clock is not synchronized.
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

pair() {
    printf '%-18s %s\n' "$1:" "$2"
}

# --- What the kernel says: it keeps a flag that the time service sets and that lapses when the service stops. ---
kernel_flag=""
if have timedatectl; then
    kernel_flag=$(timeout 20 timedatectl show -p NTPSynchronized --value 2>/dev/null)
    if [ -z "$kernel_flag" ]; then
        # systemd before 239 has no "show"; its status says "NTP synchronized: yes".
        kernel_flag=$(timeout 20 timedatectl status 2>/dev/null | sed -n 's/^ *\(System clock\|NTP\) synchronized: *//p' | head -n 1)
    fi
fi
case "$kernel_flag" in
    yes | no) ;;
    *) kernel_flag="" ;;
esac

# --- Which time service runs ---
unit=""
if have systemctl; then
    for candidate in chronyd chrony systemd-timesyncd ntpd ntp ntpsec openntpd; do
        if systemctl is-active --quiet "$candidate.service" 2>/dev/null; then
            unit="$candidate.service"
            break
        fi
    done
elif have pgrep; then
    for candidate in chronyd ntpd; do
        if pgrep -x "$candidate" >/dev/null 2>&1; then
            unit="$candidate"
            break
        fi
    done
fi
case "$unit" in
    chrony*) service="chrony" ;;
    systemd-timesyncd*) service="systemd-timesyncd" ;;
    openntpd*) service="OpenNTPD" ;;
    ntp*) service="ntpd" ;;
    *) service="" ;;
esac

# --- What the service says ---
source_text=""
stratum=""
offset=""
status=""
# "yes" or "no" when the service itself says whether it follows a source; empty when it does not tell.
service_says=""
case "$service" in
    chrony)
        if have chronyc; then
            tracking=$(timeout 20 chronyc -n tracking 2>/dev/null)
            if [ -n "$tracking" ]; then
                source_text=$(printf '%s\n' "$tracking" | sed -n 's/^Reference ID *: *[0-9A-Fa-f]* *(\(.*\)).*$/\1/p' | head -n 1)
                stratum=$(printf '%s\n' "$tracking" | awk -F ': *' '/^Stratum/ { print $2; exit }')
                offset=$(printf '%s\n' "$tracking" | awk '/^System time/ { printf "%.3f ms %s", $4 * 1000, $6; exit }')
                leap=$(printf '%s\n' "$tracking" | awk -F ': *' '/^Leap status/ { print $2; exit }')
                case "$leap" in
                    "Not synchronised") service_says="no" ;;
                    "") ;;
                    *) service_says="yes" ;;
                esac
                [ -n "$leap" ] && status="leap status $leap"
            fi
        fi
        ;;
    systemd-timesyncd)
        status=$(systemctl show systemd-timesyncd.service -p StatusText 2>/dev/null | sed 's/^StatusText=//')
        details=$(timeout 20 timedatectl timesync-status 2>/dev/null)
        if [ -n "$details" ]; then
            source_text=$(printf '%s\n' "$details" | sed -n 's/^ *Server: *//p' | head -n 1)
            stratum=$(printf '%s\n' "$details" | sed -n 's/^ *Stratum: *//p' | head -n 1)
            offset=$(printf '%s\n' "$details" | sed -n 's/^ *Offset: *//p' | head -n 1)
        fi
        ;;
    ntpd)
        if have ntpq; then
            # The source ntpd follows is the line that starts with an asterisk; its ninth column is the offset in ms.
            peers=$(timeout 20 ntpq -pn 2>/dev/null)
            if [ -n "$peers" ]; then
                peer=$(printf '%s\n' "$peers" | awk '/^\*/ { print substr($1, 2), $3, $9; exit }')
                if [ -n "$peer" ]; then
                    read -r source_text stratum offset <<EOF
$peer
EOF
                    offset="$offset ms"
                    service_says="yes"
                else
                    service_says="no"
                    status="ntpd follows no source"
                fi
            fi
        fi
        ;;
esac

status=${status%.}
if [ "$service_says" = "no" ]; then
    # Without a source, the stratum and the offset the service prints mean nothing.
    stratum=""
    offset=""
fi

container=""
if have systemd-detect-virt; then
    container=$(systemd-detect-virt --container 2>/dev/null)
    [ "$container" = "none" ] && container=""
fi

echo "== Clock =="
pair "Time now" "$(date '+%Y-%m-%d %H:%M:%S %Z') (UTC $(date -u '+%H:%M:%S'))"
flag_text="not known (timedatectl did not answer)"
[ -n "$kernel_flag" ] && flag_text="$kernel_flag (the kernel's flag)"
pair "Synchronized" "$flag_text"
if [ -n "$service" ]; then
    pair "Time service" "$service ($unit)"
else
    pair "Time service" "none is running"
fi
[ -n "$source_text" ] && pair "Source" "$source_text"
[ -n "$stratum" ] && pair "Stratum" "$stratum"
[ -n "$offset" ] && pair "Offset" "$offset"
[ -n "$status" ] && pair "Service says" "$status"
echo

if [ "$kernel_flag" = "no" ] || [ "$service_says" = "no" ]; then
    if [ -n "$service" ]; then
        echo "Result: the clock is not synchronized, though the time service $service is running${status:+ (it says: $status)}."
    else
        echo "Result: the clock is not synchronized, and no time service is running."
    fi
    exit 1
fi
if [ -z "$kernel_flag" ] && [ -z "$service_says" ]; then
    echo "Result: nothing here can tell whether the clock is synchronized (no answer from timedatectl, chronyc or ntpq)."
    exit 0
fi
if [ -n "$service" ]; then
    echo "Result: the clock is synchronized by $service${source_text:+ from $source_text}${offset:+, offset $offset}."
elif [ -n "$container" ]; then
    echo "Result: the clock is synchronized; this is a container ($container), whose clock is kept by its host."
else
    echo "Result: the clock is synchronized, but no time service is running here to keep it so."
fi
exit 0
