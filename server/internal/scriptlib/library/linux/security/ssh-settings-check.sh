#!/usr/bin/env bash
# Shows the SSH server's settings in force and fails when root may sign in with a password or empty passwords are allowed.
#
# EasyRMM built-in script linux.security.ssh-settings-check. Read-only.
# Exit code 0: neither is the case, or this computer has no SSH server (or one that is switched off).
# Exit code 1: root may sign in with a password, empty passwords are allowed, or the server's settings cannot be
# read (its configuration is broken). Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

if [ $# -gt 0 ]; then
    echo "Unknown argument: $1" >&2
    exit 2
fi

sshd=$(command -v sshd 2>/dev/null) || sshd=""
if [ -z "$sshd" ] && [ -x /usr/sbin/sshd ]; then
    sshd=/usr/sbin/sshd
fi
if [ -z "$sshd" ]; then
    echo "Result: this computer has no SSH server (sshd is not installed); there is nothing to check."
    exit 0
fi

# Is it running, and does it start with the computer? The unit is ssh on Debian and Ubuntu, sshd elsewhere, and
# either may be started by a socket.
running="no"
starts="no"
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    for unit in ssh.service sshd.service ssh.socket sshd.socket; do
        systemctl is-active --quiet "$unit" 2>/dev/null && running="yes"
        systemctl is-enabled --quiet "$unit" 2>/dev/null && starts="yes"
    done
else
    pgrep -x sshd >/dev/null 2>&1 && running="yes"
    starts="unknown"
fi

version=$("$sshd" -V 2>&1 | grep -o 'OpenSSH_[^ ,]*' | head -n 1)

# The settings in force are asked of the server itself: it reads its configuration, every file that includes,
# and its built-in defaults. Twice: once in general, and once as they hold for root signing in from an address
# outside (203.0.113.1 is an address reserved for examples), since Match blocks can set them by user and address.
if ! general=$("$sshd" -T 2>&1); then
    echo "== SSH server =="
    echo "Program: $sshd ${version:+($version)}"
    echo "Running: $running. Starts with the computer: $starts."
    echo
    if [ "$running" = "no" ] && printf '%s\n' "$general" | grep -q 'Missing privilege separation directory'; then
        # Debian and Ubuntu remove the server's working directory when it stops; without it sshd answers nothing.
        echo "The SSH server is stopped, and on this system it cannot say which settings are in force while it is"
        echo "stopped (its working directory, /run/sshd, is only there while it runs)."
        echo
        if [ "$starts" = "no" ]; then
            echo "Result: the SSH server is neither running nor set to start; its settings were not checked."
            exit 0
        fi
        echo "Result: the SSH server is stopped but set to start, and its settings cannot be read until it runs."
        exit 1
    fi
    echo "The server could not say which settings are in force (sshd -T):"
    printf '%s\n' "$general" | head -n 10 | sed 's/^/    /'
    echo
    echo "Result: the SSH server's settings could not be read; if its configuration is broken it will not start again."
    exit 1
fi
port=$(printf '%s\n' "$general" | sed -n 's/^port //p' | head -n 1)
for_root=$("$sshd" -T -C "user=root,host=outside.invalid,addr=203.0.113.1,laddr=0.0.0.0,lport=${port:-22}" 2>/dev/null) || for_root=""
[ -n "$for_root" ] || for_root=$general

setting() { printf '%s\n' "$1" | sed -n "s/^$2 //p" | paste -sd' ' -; }

root_login=$(setting "$for_root" permitrootlogin)
password=$(setting "$for_root" passwordauthentication)
keyboard=$(setting "$for_root" kbdinteractiveauthentication)
[ -n "$keyboard" ] || keyboard=$(setting "$for_root" challengeresponseauthentication)
pam=$(setting "$for_root" usepam)
empty=$(setting "$for_root" permitemptypasswords)
empty_general=$(setting "$general" permitemptypasswords)
methods=$(setting "$for_root" authenticationmethods)
public_key=$(setting "$general" pubkeyauthentication)
password_general=$(setting "$general" passwordauthentication)
tries=$(setting "$general" maxauthtries)
grace=$(setting "$general" logingracetime)
ports=$(setting "$general" port)
addresses=$(setting "$general" listenaddress)

# Can a password alone sign someone in? Yes when a password method is on and AuthenticationMethods does not
# demand something more: it is "any", or one of its lists holds nothing but password methods.
password_method="no"
if [ "$password" = "yes" ] || { [ "$keyboard" = "yes" ] && [ "$pam" = "yes" ]; }; then
    password_method="yes"
fi
password_enough="no"
if [ "$password_method" = "yes" ]; then
    case "${methods:-any}" in
        any) password_enough="yes" ;;
        *)
            for list in $methods; do
                only_passwords="yes"
                for method in ${list//,/ }; do
                    case "$method" in
                        password | keyboard-interactive | keyboard-interactive:*) ;;
                        *) only_passwords="no" ;;
                    esac
                done
                [ "$only_passwords" = "no" ] || password_enough="yes"
            done
            ;;
    esac
fi

case "$root_login" in
    yes) root_means="root may sign in, with a password too where passwords are on" ;;
    without-password | prohibit-password) root_means="root may sign in with a key, never with a password" ;;
    forced-commands-only) root_means="root may only run the commands its keys name" ;;
    no) root_means="root may not sign in" ;;
    *) root_means="" ;;
esac

who=""
for name in AllowUsers AllowGroups DenyUsers DenyGroups; do
    value=$(setting "$general" "${name,,}")
    [ -z "$value" ] || who="${who:+$who; }$name: $value"
done

echo "== SSH server =="
printf '%-34s %s\n' "Program:" "$sshd ${version:+($version)}"
printf '%-34s %s\n' "Running:" "$running"
printf '%-34s %s\n' "Starts with the computer:" "$starts"
printf '%-34s %s\n' "Ports:" "${ports:-22}"
printf '%-34s %s\n' "Listens on:" "${addresses:-every address}"
echo

echo "== Settings in force =="
printf '%-34s %s\n' "Root sign-in (PermitRootLogin):" "${root_login:-unknown}${root_means:+ ($root_means)}"
printf '%-34s %s\n' "Password sign-in:" "${password_general:-unknown}"
[ "$password" = "$password_general" ] || printf '%-34s %s\n' "Password sign-in, for root:" "${password:-unknown}"
printf '%-34s %s\n' "Keyboard-interactive sign-in:" "${keyboard:-unknown} (asks for a password when PAM is used: UsePAM ${pam:-unknown})"
printf '%-34s %s\n' "Public key sign-in:" "${public_key:-unknown}"
printf '%-34s %s\n' "Empty passwords:" "${empty_general:-unknown}"
printf '%-34s %s\n' "Methods required:" "${methods:-any}"
printf '%-34s %s\n' "Tries per connection:" "${tries:-unknown}"
printf '%-34s %s\n' "Time to sign in:" "${grace:-unknown} seconds"
printf '%-34s %s\n' "Who is allowed:" "${who:-every account (no AllowUsers, AllowGroups, DenyUsers or DenyGroups)}"
echo
matches=$(cat /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | grep -c -i '^[[:space:]]*match[[:space:]]')
if [ "$matches" -gt 0 ]; then
    echo "The configuration has Match blocks ($matches), which change settings for some users or addresses. The settings"
    echo "for root above are those for root signing in from an outside address; the others are the general ones."
    echo
fi

problems=""
if [ "$root_login" = "yes" ] && [ "$password_enough" = "yes" ]; then
    problems="root may sign in with a password"
fi
if [ "$empty" = "yes" ] || [ "$empty_general" = "yes" ]; then
    problems="${problems:+$problems, and }accounts with an empty password may sign in"
fi

if [ -z "$problems" ]; then
    if [ "$password_enough" = "yes" ]; then
        echo "Result: the SSH server's settings pass: root cannot sign in with a password and empty passwords are refused; other accounts can sign in with a password."
    else
        echo "Result: the SSH server's settings pass: nobody signs in with a password alone, and empty passwords are refused."
    fi
    exit 0
fi
if [ "$running" = "no" ] && [ "$starts" = "no" ]; then
    echo "Result: $problems, but the SSH server is neither running nor set to start, so this is not failed."
    exit 0
fi
echo "Result: $problems."
exit 1
