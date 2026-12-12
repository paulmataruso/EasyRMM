#!/bin/bash
# EasyRMM Linux time: reads the clock, the time zone and the time service of this computer, and sets the NTP servers
# and the time zone. It runs as root, from the agent, as the job of the kind linux_ntp.
#
#   linuxntp.sh status
#   linuxntp.sh apply "<servers separated by spaces>" "<time zone>"
#
# The last line of the output is EASYRMM-LINUXNTP-RESULT-V1 and a JSON object. EASYRMM_NTP_ROOT puts every file this
# script touches under another directory (for tests).
set -u
export LC_ALL=C

ROOT="${EASYRMM_NTP_ROOT:-}"
ACTION="${1:-}"
WANT_SERVERS="${2:-}"
WANT_ZONE="${3:-}"
PREFIX="EASYRMM-LINUXNTP-RESULT-V1"
SOURCES_FILE="easyrmm.sources"
CONF_FILE="easyrmm.conf"
MAX_SERVERS=8

CODE=""
ERROR=""
CHANGED=()
DAEMON="none"

jstr() {
    local s="$1" out="" i c
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    for ((i = 0; i < ${#s}; i++)); do
        c="${s:i:1}"
        case "$c" in
        $'\n') out+='\n' ;;
        $'\r') out+='\r' ;;
        $'\t') out+='\t' ;;
        *) out+="$c" ;;
        esac
    done
    printf '"%s"' "$out"
}

jlist() {
    local first=1 x
    printf '['
    for x in "$@"; do
        [ -n "$x" ] || continue
        [ "$first" = 1 ] || printf ','
        first=0
        jstr "$x"
    done
    printf ']'
}

have() { command -v "$1" >/dev/null 2>&1; }

active() { have systemctl && systemctl is-active --quiet "$1" 2>/dev/null; }

detect_daemon() {
    if active chronyd || active chrony; then
        DAEMON="chrony"
    elif active systemd-timesyncd; then
        DAEMON="timesyncd"
    elif active ntpd || active ntp || active ntpsec; then
        DAEMON="ntpd"
    else
        DAEMON="none"
    fi
}

zone_now() {
    local z=""
    if have timedatectl; then
        z="$(timedatectl show -p Timezone --value 2>/dev/null)"
    fi
    if [ -z "$z" ] && [ -r "$ROOT/etc/timezone" ]; then
        z="$(head -n1 "$ROOT/etc/timezone")"
    fi
    if [ -z "$z" ] && [ -L "$ROOT/etc/localtime" ]; then
        z="$(readlink "$ROOT/etc/localtime")"
        z="${z#*zoneinfo/}"
    fi
    printf '%s' "$z"
}

# chrony_dir prints the folder for EasyRMM's file and the file's name: a sources folder when chrony reads one, else its
# configuration folder.
chrony_dir() {
    local conf d
    for conf in "$ROOT/etc/chrony/chrony.conf" "$ROOT/etc/chrony.conf"; do
        [ -r "$conf" ] || continue
        d="$(awk '$1 == "sourcedir" { print $2; exit }' "$conf")"
        if [ -n "$d" ] && [ -d "$ROOT$d" ]; then
            printf '%s %s\n' "$ROOT$d" "$SOURCES_FILE"
            return 0
        fi
    done
    for d in /etc/chrony/conf.d /etc/chrony.d; do
        if [ -d "$ROOT$d" ]; then
            printf '%s %s\n' "$ROOT$d" "$CONF_FILE"
            return 0
        fi
    done
    return 1
}

# managed_servers prints the servers EasyRMM set, one per line, from its own file.
managed_servers() {
    local f=""
    case "$DAEMON" in
    chrony)
        local dir name
        if read -r dir name < <(chrony_dir); then f="$dir/$name"; fi
        [ -r "$f" ] && awk '$1 == "server" || $1 == "pool" { print $2 }' "$f"
        ;;
    timesyncd)
        f="$ROOT/etc/systemd/timesyncd.conf.d/easyrmm.conf"
        [ -r "$f" ] && awk -F= '$1 == "NTP" { n = split($2, a, " "); for (i = 1; i <= n; i++) print a[i] }' "$f"
        ;;
    esac
    return 0
}

# to_ms prints a number with its unit (1.2ms, 3s, 250us) in milliseconds.
to_ms() {
    awk -v v="$1" 'BEGIN {
        if (match(v, /^[+-]?[0-9]+(\.[0-9]+)?/)) {
            n = substr(v, 1, RLENGTH) + 0; u = substr(v, RLENGTH + 1)
            if (u == "us") n = n / 1000; else if (u == "s") n = n * 1000; else if (u == "min") n = n * 60000
            printf "%.3f", n
        }
    }'
}

emit_status() {
    local zone sync="null" enabled="null" source="" offset="null" stratum="null" v line
    detect_daemon
    zone="$(zone_now)"
    if have timedatectl; then
        v="$(timedatectl show -p NTPSynchronized --value 2>/dev/null)"
        case "$v" in yes) sync=true ;; no) sync=false ;; esac
        v="$(timedatectl show -p NTP --value 2>/dev/null)"
        case "$v" in yes) enabled=true ;; no) enabled=false ;; esac
    fi
    case "$DAEMON" in
    chrony)
        if have chronyc; then
            line="$(chronyc tracking 2>/dev/null)"
            v="$(printf '%s\n' "$line" | awk -F': *' '$1 ~ /^Reference ID/ { print $2 }')"
            case "$v" in *"("*")"*) source="${v#*(}"; source="${source%)*}" ;; esac
            v="$(printf '%s\n' "$line" | awk -F': *' '$1 ~ /^Stratum/ { print $2 + 0 }')"
            [ -n "$v" ] && stratum="$v"
            v="$(printf '%s\n' "$line" | awk -F': *' '$1 ~ /^System time/ { split($2, a, " "); s = a[1] * 1000; if (a[3] == "slow") s = -s; printf "%.3f", s }')"
            [ -n "$v" ] && offset="$v"
            case "$line" in *"Leap status     : Not synchronised"*) sync=false ;; esac
        fi
        ;;
    timesyncd)
        if have timedatectl; then
            line="$(timedatectl timesync-status 2>/dev/null)"
            v="$(printf '%s\n' "$line" | awk -F': *' '$1 ~ /^ *Server/ { split($2, a, " "); print a[1] }')"
            source="$v"
            v="$(printf '%s\n' "$line" | awk -F': *' '$1 ~ /^ *Offset/ { print $2 }')"
            v="$(to_ms "$v")"
            [ -n "$v" ] && offset="$v"
            v="$(printf '%s\n' "$line" | awk -F': *' '$1 ~ /^ *Stratum/ { print $2 + 0 }')"
            [ -n "$v" ] && stratum="$v"
        fi
        ;;
    esac
    local servers
    mapfile -t servers < <(managed_servers)
    printf '%s {"ok":%s,"action":%s,"code":%s,"error":%s,"daemon":%s,"timezone":%s,"synchronized":%s,"ntpEnabled":%s,"source":%s,"managedServers":%s,"offsetMs":%s,"stratum":%s,"systemTimeUtc":%s,"changed":%s}\n' \
        "$PREFIX" "$([ -z "$CODE" ] && echo true || echo false)" "$(jstr "$ACTION")" "$(jstr "$CODE")" "$(jstr "$ERROR")" \
        "$(jstr "$DAEMON")" "$(jstr "$zone")" "$sync" "$enabled" "$(jstr "$source")" "$(jlist "${servers[@]}")" "$offset" "$stratum" \
        "$(jstr "$(date -u +%Y-%m-%dT%H:%M:%SZ)")" "$(jlist "${CHANGED[@]}")"
}

refuse() {
    CODE="$1"
    ERROR="$2"
    emit_status
    exit 0
}

valid_server() {
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$ ]]
}

write_atomic() {
    # write_atomic <path> <content>: a temporary file in the same folder, then a rename.
    local path="$1" tmp
    tmp="$(mktemp "$path.XXXXXX")" || return 1
    if printf '%s' "$2" >"$tmp" && chmod 0644 "$tmp" && mv -f "$tmp" "$path"; then
        return 0
    fi
    rm -f "$tmp"
    return 1
}

set_zone() {
    local z="$1" cur
    [[ "$z" =~ ^[A-Za-z0-9_+/-]{1,64}$ ]] || refuse invalid_timezone "That is not a time zone name (use the form Europe/Berlin)."
    [ -f "$ROOT/usr/share/zoneinfo/$z" ] || refuse invalid_timezone "This computer does not know the time zone $z."
    cur="$(zone_now)"
    [ "$cur" = "$z" ] && return 0
    have timedatectl || refuse no_timedatectl "This computer has no timedatectl, so EasyRMM cannot set its time zone."
    timedatectl set-timezone "$z" >/dev/null 2>&1 || refuse command_failed "timedatectl could not set the time zone."
    CHANGED+=("timezone")
}

set_servers() {
    local list="$1" s n=0 want="" lines="" current
    local -a arr
    read -r -a arr <<<"$list"
    for s in "${arr[@]}"; do
        valid_server "$s" || refuse invalid_server "\"$s\" is not a host name or address."
        n=$((n + 1))
        want+="$s "
    done
    [ "$n" -ge 1 ] && [ "$n" -le "$MAX_SERVERS" ] || refuse invalid_server "Give between 1 and $MAX_SERVERS time servers."
    want="${want% }"
    detect_daemon
    # The same servers in another order are the same policy.
    current="$(managed_servers | sort | tr '\n' ' ')"
    [ "${current% }" = "$(printf '%s\n' "${arr[@]}" | sort | tr '\n' ' ' | sed 's/ $//')" ] && return 0
    case "$DAEMON" in
    chrony)
        local dir name old=""
        read -r dir name < <(chrony_dir) || refuse unsupported_time_service "chrony here reads no drop-in folder, so EasyRMM does not change its sources."
        for s in "${arr[@]}"; do lines+="server $s iburst prefer"$'\n'; done
        [ -r "$dir/$name" ] && old="$(cat "$dir/$name")"
        write_atomic "$dir/$name" "# Written by EasyRMM. Do not edit; change the policy in the console."$'\n'"$lines" || refuse command_failed "The chrony source file could not be written."
        if have chronyc && ! { chronyc reload sources >/dev/null 2>&1 || systemctl restart chronyd >/dev/null 2>&1 || systemctl restart chrony >/dev/null 2>&1; }; then
            if [ -n "$old" ]; then write_atomic "$dir/$name" "$old"$'\n'; else rm -f "$dir/$name"; fi
            refuse command_failed "chrony did not take the new sources; the old ones are back."
        fi
        ;;
    timesyncd)
        local d="$ROOT/etc/systemd/timesyncd.conf.d" f old=""
        f="$d/easyrmm.conf"
        mkdir -p "$d" || refuse command_failed "The timesyncd drop-in folder could not be made."
        [ -r "$f" ] && old="$(cat "$f")"
        write_atomic "$f" "# Written by EasyRMM. Do not edit; change the policy in the console."$'\n'"[Time]"$'\n'"NTP=$want"$'\n' || refuse command_failed "The timesyncd file could not be written."
        if ! systemctl restart systemd-timesyncd >/dev/null 2>&1; then
            if [ -n "$old" ]; then write_atomic "$f" "$old"$'\n'; else rm -f "$f"; fi
            refuse command_failed "systemd-timesyncd did not restart; the old servers are back."
        fi
        have timedatectl && timedatectl set-ntp true >/dev/null 2>&1
        ;;
    *)
        refuse unsupported_time_service "This computer runs no chrony or systemd-timesyncd. EasyRMM sets the sources of those two only and installs nothing."
        ;;
    esac
    CHANGED+=("servers")
}

case "$ACTION" in
status)
    emit_status
    ;;
apply)
    [ -n "$WANT_SERVERS$WANT_ZONE" ] || refuse nothing_to_do "Nothing was asked for."
    [ -z "$WANT_ZONE" ] || set_zone "$WANT_ZONE"
    [ -z "$WANT_SERVERS" ] || set_servers "$WANT_SERVERS"
    emit_status
    ;;
*)
    refuse unknown_action "Unknown action."
    ;;
esac
