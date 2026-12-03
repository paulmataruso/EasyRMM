#!/usr/bin/env bash
# Shows whether the system installs updates by itself (unattended-upgrades or dnf-automatic), what it is set to do and when it last ran.
#
# EasyRMM built-in script linux.updates.automatic-updates-status. Read-only: it changes no setting and starts nothing.
# Exit code 0 always: a computer without automatic updates is said so, not failed.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

if [ $# -gt 0 ]; then
    echo "Unknown argument: $1" >&2
    exit 2
fi

have_systemd="no"
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    have_systemd="yes"
fi

# One property of a unit, as systemd shows it ("" when it has none).
unit_property() { systemctl show "$1" -p "$2" 2>/dev/null | sed -n "s/^$2=//p" | head -n 1; }

# "enabled, active" for a unit, or "not installed".
unit_state() {
    local enabled active
    [ "$(unit_property "$1" LoadState)" = "loaded" ] || { echo "not installed"; return 0; }
    enabled=$(systemctl is-enabled "$1" 2>/dev/null)
    active=$(systemctl is-active "$1" 2>/dev/null)
    echo "${enabled:-unknown}, ${active:-unknown}"
}

# Whether a timer is waiting to fire.
timer_on() { [ "$have_systemd" = "yes" ] && systemctl is-active --quiet "$1" 2>/dev/null; }

# When a timer last fired and fires next: "last 2026-12-02 06:03, next 2026-12-03 06:12".
timer_times() {
    local last next
    last=$(unit_property "$1" LastTriggerUSec | awk '{ print $2, substr($3, 1, 5) }')
    next=$(unit_property "$1" NextElapseUSecRealtime | awk '{ print $2, substr($3, 1, 5) }')
    case "$last" in
        [0-9]*) ;;
        *) last="never since it was set up" ;;
    esac
    case "$next" in
        [0-9]*) ;;
        *) next="not scheduled" ;;
    esac
    echo "last fired $last, next $next"
}

snap_note() {
    # Snap packages are outside the package manager: snapd refreshes them on its own schedule.
    command -v snap >/dev/null 2>&1 || return 0
    local times
    times=$(snap refresh --time 2>/dev/null) || return 0
    [ -n "$times" ] || return 0
    echo "== Snap packages =="
    echo "snapd refreshes snap packages by itself, on its own schedule:"
    printf '%s\n' "$times" | sed 's/^/    /'
    echo
}

if command -v apt-config >/dev/null 2>&1 && command -v dpkg-query >/dev/null 2>&1; then
    # --- Debian and Ubuntu: unattended-upgrades, started every day by apt's timers --------------------------
    echo "== Automatic updates (unattended-upgrades) =="
    case "$(dpkg-query -W -f '${db:Status-Abbrev}' unattended-upgrades 2>/dev/null)" in
        ii*) installed="yes" ;;
        *) installed="no" ;;
    esac
    if [ "$installed" = "no" ]; then
        echo "The package unattended-upgrades is not installed."
        echo
        snap_note
        echo "Result: this computer does not install updates by itself: unattended-upgrades is not installed."
        exit 0
    fi

    # apt's settings as apt itself reads them, from every file in /etc/apt/apt.conf.d.
    settings=$(apt-config dump 2>/dev/null)
    setting() { printf '%s\n' "$settings" | sed -n "s/^$1 \"\(.*\)\";\$/\1/p" | tail -n 1; }
    list_setting() { printf '%s\n' "$settings" | sed -n "s/^$1:: \"\(.*\)\";\$/\1/p"; }
    periodic=$(setting 'APT::Periodic::Enable')
    refresh=$(setting 'APT::Periodic::Update-Package-Lists')
    run=$(setting 'APT::Periodic::Unattended-Upgrade')
    reboot=$(setting 'Unattended-Upgrade::Automatic-Reboot')
    reboot_time=$(setting 'Unattended-Upgrade::Automatic-Reboot-Time')
    mail=$(setting 'Unattended-Upgrade::Mail')
    origins=$(
        list_setting 'Unattended-Upgrade::Allowed-Origins'
        list_setting 'Unattended-Upgrade::Origins-Pattern'
    )

    # Switched on means: apt's daily work is not disabled, it is told to run the upgrade, and (with systemd) the
    # timer that starts it is waiting.
    why_off=""
    case "$run" in
        '' | 0) why_off="the setting APT::Periodic::Unattended-Upgrade is ${run:-not set}" ;;
    esac
    [ "$periodic" != "0" ] || why_off="apt's daily work is disabled (APT::Periodic::Enable is 0)"
    if [ -z "$why_off" ] && [ "$have_systemd" = "yes" ] && ! timer_on apt-daily-upgrade.timer; then
        why_off="the timer that starts it (apt-daily-upgrade.timer) is off"
    fi

    printf '%-34s %s\n' "Package installed:" "yes"
    printf '%-34s %s\n' "Runs the upgrade every (days):" "${run:-not set} (APT::Periodic::Unattended-Upgrade; 0 or not set is never)"
    printf '%-34s %s\n' "Refreshes the lists every (days):" "${refresh:-not set} (APT::Periodic::Update-Package-Lists)"
    if [ "$have_systemd" = "yes" ]; then
        printf '%-34s %s\n' "Timer for the lists:" "apt-daily.timer: $(unit_state apt-daily.timer); $(timer_times apt-daily.timer)"
        printf '%-34s %s\n' "Timer for the upgrade:" "apt-daily-upgrade.timer: $(unit_state apt-daily-upgrade.timer); $(timer_times apt-daily-upgrade.timer)"
    fi
    case "$reboot" in
        true) printf '%-34s %s\n' "Restarts when an update needs it:" "yes, at ${reboot_time:-once the upgrade is done}" ;;
        *) printf '%-34s %s\n' "Restarts when an update needs it:" "no" ;;
    esac
    printf '%-34s %s\n' "Sends mail to:" "${mail:-nobody}"
    echo
    echo "Installs updates that come from (the patterns of its configuration):"
    if [ -n "$origins" ]; then
        printf '%s\n' "$origins" | sed 's/^/    /'
    else
        echo "    nothing: no origin is allowed, so it installs nothing."
    fi
    echo

    # When it last ran: the stamps that a finished run leaves, else the last entry of its own log.
    last_run=""
    for stamp in /var/lib/apt/periodic/unattended-upgrades-stamp /var/lib/apt/periodic/upgrade-stamp; do
        [ -e "$stamp" ] || continue
        when=$(date -r "$stamp" '+%Y-%m-%d %H:%M')
        [ "$when" \< "$last_run" ] || last_run=$when
    done
    log=/var/log/unattended-upgrades/unattended-upgrades.log
    if [ -z "$last_run" ] && [ -r "$log" ]; then
        last_run=$(awk '$1 ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/ { when = $1 " " substr($2, 1, 5) } END { print when }' "$log")
        [ -z "$last_run" ] || last_run="$last_run (the last entry of its log; no run has finished)"
    fi
    echo "Last run: ${last_run:-none on record}"
    if [ -r "$log" ] && [ -s "$log" ]; then
        echo "The end of its log ($log):"
        tail -n 6 "$log" | cut -c 1-220 | sed 's/^/    /'
    fi
    echo
    snap_note

    if [ -n "$why_off" ]; then
        echo "Result: unattended-upgrades is installed but switched off: $why_off."
    else
        every="every $run days"
        [ "$run" != "1" ] || every="every day"
        echo "Result: automatic updates are on (unattended-upgrades, $every); last run: ${last_run:-none on record}."
    fi
    exit 0
fi

if command -v rpm >/dev/null 2>&1 && { command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; }; then
    # --- RHEL family: dnf-automatic, started by one of its timers -------------------------------------------
    echo "== Automatic updates (dnf-automatic) =="
    package=""
    config=""
    if rpm -q dnf-automatic >/dev/null 2>&1; then
        package="dnf-automatic"
        config=/etc/dnf/automatic.conf
    elif rpm -q dnf5-plugin-automatic >/dev/null 2>&1; then
        package="dnf5-plugin-automatic"
        config=/etc/dnf/dnf5-plugins/automatic.conf
        [ -r "$config" ] || config=/usr/share/dnf5/dnf5-plugins/automatic.conf
    fi
    if [ -z "$package" ]; then
        echo "The package dnf-automatic is not installed."
        echo
        if rpm -q yum-cron >/dev/null 2>&1; then
            echo "yum-cron, the older tool for the same, is installed; its service: $(unit_state yum-cron.service)."
            echo
            echo "Result: dnf-automatic is not installed; yum-cron is, see its state above."
            exit 0
        fi
        echo "Result: this computer does not install updates by itself: dnf-automatic is not installed."
        exit 0
    fi

    # The [commands] section of the configuration says what the tool does when its main timer starts it: which
    # updates (upgrade_type), whether it downloads and installs them, and whether it restarts the computer.
    commands=""
    if [ -r "$config" ]; then
        commands=$(awk '
            /^[ \t]*\[/ { inside = ($0 ~ /\[commands\]/); next }
            inside && /^[ \t]*[a-z_]+[ \t]*=/ {
                line = $0
                sub(/[ \t]*#.*/, "", line)
                gsub(/^[ \t]+|[ \t]+$/, "", line)
                print line
            }' "$config")
    fi
    value_of() {
        printf '%s\n' "$commands" | awk -F '=' -v key="$1" '
            { name = $1; gsub(/[ \t]/, "", name) }
            name == key { value = $2; gsub(/^[ \t]+|[ \t]+$/, "", value) }
            END { print value }'
    }
    apply=$(value_of apply_updates)
    kind=$(value_of upgrade_type)

    printf '%-20s %s\n' "Package installed:" "$package"
    printf '%-20s %s\n' "Configuration:" "$config"
    echo "What it is set to do (the [commands] section; upgrade_type default means all updates, security only those):"
    if [ -n "$commands" ]; then
        printf '%s\n' "$commands" | sed 's/^/    /'
    else
        echo "    The section is empty or the file cannot be read: the tool's own defaults apply."
    fi
    echo

    # Each timer starts the tool in one way; the first one follows the configuration above.
    doing=""
    last_fired=""
    if [ "$have_systemd" = "yes" ]; then
        echo "Timers (a timer that is \"active\" is waiting to fire):"
        for entry in "dnf-automatic.timer|as the configuration says" "dnf5-automatic.timer|as the configuration says" \
            "dnf-automatic-install.timer|downloads and installs" "dnf-automatic-download.timer|downloads only" \
            "dnf-automatic-notifyonly.timer|only reports what is waiting"; do
            timer=${entry%%|*}
            does=${entry#*|}
            state=$(unit_state "$timer")
            [ "$state" != "not installed" ] || continue
            printf '    %-32s %s; %s (%s)\n' "$timer" "$state" "$(timer_times "$timer")" "$does"
            if timer_on "$timer"; then
                fired=$(unit_property "$timer" LastTriggerUSec | awk '{ print $2, substr($3, 1, 5) }')
                case "$fired" in
                    [0-9]*) [ "$fired" \< "$last_fired" ] || last_fired=$fired ;;
                esac
                case "$timer" in
                    dnf-automatic-install.timer) doing="installs" ;;
                    dnf-automatic.timer | dnf5-automatic.timer)
                        if [ "$doing" != "installs" ]; then
                            case "$apply" in
                                yes | true | True | 1) doing="installs" ;;
                                *) [ -n "$doing" ] || doing="does not install" ;;
                            esac
                        fi
                        ;;
                    *) [ -n "$doing" ] || doing="does not install" ;;
                esac
            fi
        done
        echo
    fi

    case "$doing" in
        installs)
            which="all"
            [ "$kind" != "security" ] || which="security"
            echo "Result: automatic updates are on ($package installs $which updates by itself); its timer last fired: ${last_fired:-never yet}."
            ;;
        "does not install")
            echo "Result: $package runs on a timer but does not install updates: it only downloads them or reports them; its timer last fired: ${last_fired:-never yet}."
            ;;
        *)
            echo "Result: $package is installed but switched off: none of its timers is on."
            ;;
    esac
    exit 0
fi

echo "Result: this computer has neither apt nor dnf; this script knows only their automatic updates."
exit 0
