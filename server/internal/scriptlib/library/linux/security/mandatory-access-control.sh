#!/usr/bin/env bash
# Shows whether SELinux or AppArmor confines programs on this computer: the mode, the policy and the profiles.
#
# EasyRMM built-in script linux.security.mandatory-access-control. Read-only.
# Exit code 0 always: a computer with neither is said so, not failed.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

if [ $# -gt 0 ]; then
    echo "Unknown argument: $1" >&2
    exit 2
fi

max_names=40

# --- SELinux (RHEL family, and where an administrator chose it) ----------------------------------------------
# The kernel says what is in force now; /etc/selinux/config says what is asked for at the next start.
selinux="not installed"
selinux_policy=""
selinux_configured=""
if [ -r /etc/selinux/config ]; then
    selinux_configured=$(sed -n 's/^[[:space:]]*SELINUX=[[:space:]]*//p' /etc/selinux/config | tail -n 1)
    selinux_policy=$(sed -n 's/^[[:space:]]*SELINUXTYPE=[[:space:]]*//p' /etc/selinux/config | tail -n 1)
fi
if [ -r /sys/fs/selinux/enforce ]; then
    case "$(cat /sys/fs/selinux/enforce 2>/dev/null)" in
        1) selinux="enforcing" ;;
        0) selinux="permissive" ;;
        *) selinux="on, mode unknown" ;;
    esac
elif [ -n "$selinux_configured" ] || command -v getenforce >/dev/null 2>&1; then
    selinux="disabled"
fi

echo "== SELinux =="
case "$selinux" in
    "not installed")
        echo "Not installed."
        ;;
    disabled)
        echo "Mode now:            disabled (this kernel runs without SELinux)"
        echo "Asked for at start:  ${selinux_configured:-not set} (in /etc/selinux/config)"
        case "$selinux_configured" in
            enforcing | permissive)
                echo "The configuration asks for SELinux and the kernel runs without it: it was switched off in the kernel's"
                echo "start options, the computer has not been restarted since it was configured, or this is a container."
                ;;
        esac
        ;;
    *)
        echo "Mode now:            $selinux"
        echo "Asked for at start:  ${selinux_configured:-not set} (in /etc/selinux/config)"
        if command -v sestatus >/dev/null 2>&1; then
            loaded=$(sestatus 2>/dev/null | sed -n 's/^Loaded policy name:[[:space:]]*//p')
            [ -z "$loaded" ] || selinux_policy=$loaded
        fi
        echo "Policy:              ${selinux_policy:-unknown}"
        case "$selinux" in
            enforcing) echo "Programs are held to the policy; what it does not allow is refused and logged." ;;
            permissive) echo "The policy is only watched: what it does not allow is logged, not refused." ;;
        esac
        if [ -n "$selinux_configured" ] && [ "$selinux_configured" != "$selinux" ] && [ "$selinux" != "on, mode unknown" ]; then
            echo "The mode now differs from the one in the configuration: it was changed since the computer started, and"
            echo "the next restart brings back \"$selinux_configured\"."
        fi
        ;;
esac
echo

# --- AppArmor (Ubuntu, Debian, SUSE) -------------------------------------------------------------------------
apparmor="not in this kernel"
enforce=0
complain=0
other=0
loaded=0
if [ "$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null)" = "Y" ]; then
    apparmor="on"
fi

echo "== AppArmor =="
if [ "$apparmor" != "on" ]; then
    if command -v aa-status >/dev/null 2>&1 || command -v apparmor_status >/dev/null 2>&1; then
        echo "Installed, but not switched on in this kernel."
        apparmor="off"
    else
        echo "Not installed."
    fi
else
    # Each line of the kernel's list is "profile name (mode)".
    profiles=""
    if [ -r /sys/kernel/security/apparmor/profiles ]; then
        profiles=$(cat /sys/kernel/security/apparmor/profiles 2>/dev/null)
    fi
    if [ ! -r /sys/kernel/security/apparmor/profiles ]; then
        echo "Switched on in the kernel, but its list of profiles (/sys/kernel/security/apparmor/profiles) cannot be"
        echo "read from here, as is usual inside a container. The computer that runs the container holds the profiles."
        apparmor="on, profiles unknown"
    elif [ -z "$profiles" ]; then
        echo "Switched on in the kernel, with no profile loaded: nothing is confined by it."
        apparmor="on, without profiles"
    else
        loaded=$(printf '%s\n' "$profiles" | wc -l)
        enforce=$(printf '%s\n' "$profiles" | grep -c ' (enforce)$')
        complain=$(printf '%s\n' "$profiles" | grep -c ' (complain)$')
        other=$((loaded - enforce - complain))
        echo "Profiles loaded:           $loaded"
        echo "  held to them (enforce):  $enforce"
        echo "  only watched (complain): $complain"
        [ "$other" -eq 0 ] || echo "  other modes:             $other ($(printf '%s\n' "$profiles" | grep -v -e ' (enforce)$' -e ' (complain)$' | sed 's/.* (\(.*\))$/\1/' | sort | uniq -c | awk '{ printf "%s%s %s", (NR > 1 ? ", " : ""), $1, $2 }'))"
        if [ "$complain" -gt 0 ]; then
            echo
            echo "Profiles in complain mode (what they do not allow is logged, not refused):"
            printf '%s\n' "$profiles" | grep ' (complain)$' | sed 's/ (complain)$//' | sort | awk -v max="$max_names" '
                NR <= max { print "    " $0 }
                END { if (NR > max) print "    ... and " NR - max " more." }'
        fi
        # Which running programs are confined, from AppArmor's own tool where it is installed.
        tool=$(command -v aa-status 2>/dev/null) || tool=$(command -v apparmor_status 2>/dev/null) || tool=""
        if [ -n "$tool" ]; then
            status=$("$tool" 2>/dev/null)
            confined=$(printf '%s\n' "$status" | sed -n 's/^\([0-9][0-9]*\) processes have profiles defined\.$/\1/p')
            loose=$(printf '%s\n' "$status" | sed -n 's/^\([0-9][0-9]*\) processes are unconfined but have a profile defined\.$/\1/p')
            if [ -n "$confined" ]; then
                echo
                echo "Running programs with a profile: $confined"
            fi
            if [ -n "$loose" ] && [ "$loose" -gt 0 ]; then
                echo "Running programs that have a profile but are not held to it (started before it was loaded): $loose"
                printf '%s\n' "$status" | awk -v max="$max_names" '
                    found && /^ / { if (++n <= max) print "    " $0; next }
                    found { exit }
                    /processes are unconfined but have a profile defined/ { found = 1 }' | sed 's/^     */    /'
            fi
        fi
    fi
fi
echo

case "$selinux" in
    enforcing | permissive | "on, mode unknown") selinux_text="SELinux is $selinux (policy ${selinux_policy:-unknown})" ;;
    disabled) selinux_text="SELinux is disabled" ;;
    *) selinux_text="" ;;
esac
case "$apparmor" in
    on) apparmor_text="AppArmor is on with $loaded profiles ($enforce enforce, $complain complain)" ;;
    "on, without profiles") apparmor_text="AppArmor is on without any profile" ;;
    "on, profiles unknown") apparmor_text="AppArmor is on in the kernel, and its profiles cannot be read from here" ;;
    off) apparmor_text="AppArmor is installed but off" ;;
    *) apparmor_text="" ;;
esac
if [ -z "$selinux_text" ] && [ -z "$apparmor_text" ]; then
    echo "Result: neither SELinux nor AppArmor is installed; programs are confined by neither."
elif [ -n "$selinux_text" ] && [ -n "$apparmor_text" ]; then
    echo "Result: $selinux_text; $apparmor_text."
else
    echo "Result: $selinux_text$apparmor_text."
fi
exit 0
