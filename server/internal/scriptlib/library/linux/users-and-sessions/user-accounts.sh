#!/usr/bin/env bash
# Lists the accounts that can sign in, with their groups, password age and expiry, and last sign-in.
#
# EasyRMM built-in script linux.users.accounts. Read-only.
# Exit code 0: the accounts were listed. Exit code 1: the account list could not be read.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

if [ $# -gt 0 ]; then
    echo "Unknown argument: $1" >&2
    exit 2
fi

max_rows=200

# Prints rows whose fields are separated by the unit separator (octal 037) as a table with aligned columns.
print_table() {
    awk -F '\037' '
        {
            rows[NR] = $0
            for (i = 1; i <= NF; i++) if (length($i) > width[i]) width[i] = length($i)
        }
        END {
            for (r = 1; r <= NR; r++) {
                count = split(rows[r], cell, FS)
                line = ""
                for (i = 1; i <= count; i++) line = line sprintf("%-" width[i] "s", cell[i]) (i < count ? "  " : "")
                sub(/ +$/, "", line)
                print line
            }
        }'
}

# A shell that lets nobody in is not a sign-in shell. An empty shell field means /bin/sh.
can_sign_in() {
    case "${1##*/}" in
        nologin | false | true) return 1 ;;
    esac
    return 0
}

# Whether the shell is on the system's own list of shells. A service account's "shell" is often a program such as
# /bin/sync, which is no way in.
listed_shell() {
    [ -n "$1" ] || return 0
    [ -r /etc/shells ] || return 0
    grep -qxF -- "$1" /etc/shells
}

# Turns a date as chage prints it (Nov 04, 2026) into 2026-11-04. Other answers (never) are kept as they are.
iso_day() {
    case "$1" in
        [A-Z][a-z][a-z]\ [0-9][0-9],\ [0-9][0-9][0-9][0-9]) date -d "$1" +%Y-%m-%d 2>/dev/null || printf '%s\n' "$1" ;;
        '') echo "-" ;;
        *) printf '%s\n' "$1" ;;
    esac
}

# The ordinary accounts' range of user IDs.
uid_min=1000
uid_max=60000
if [ -r /etc/login.defs ]; then
    uid_min=$(awk '$1 == "UID_MIN" && $2 ~ /^[0-9]+$/ { v = $2 } END { print (v == "" ? 1000 : v) }' /etc/login.defs)
    uid_max=$(awk '$1 == "UID_MAX" && $2 ~ /^[0-9]+$/ { v = $2 } END { print (v == "" ? 60000 : v) }' /etc/login.defs)
fi

accounts=$(getent passwd 2>/dev/null)
if [ -z "$accounts" ]; then
    echo "Result: the account list could not be read (getent passwd gave nothing)."
    exit 1
fi

now=$(date +%s)
separator=$(printf '\037')
identity_rows=""
password_rows=""
system_with_shell=""
extra_root=""
no_password=""
total=0
shown=0

while IFS=: read -r name _ uid _ _ home shell; do
    case "$uid" in
        '' | *[!0-9]*) continue ;;
    esac
    can_sign_in "$shell" || continue
    if [ "$uid" -ne 0 ] && { [ "$uid" -lt "$uid_min" ] || [ "$uid" -gt "$uid_max" ]; }; then
        # A service account with a real shell: named below, not listed.
        if [ "$uid" -lt "$uid_min" ] && listed_shell "$shell"; then
            system_with_shell="${system_with_shell:+$system_with_shell, }$name"
        fi
        continue
    fi
    total=$((total + 1))
    note=""
    if [ "$uid" -eq 0 ] && [ "$name" != "root" ]; then
        note="USER ID 0: has root's rights"
        extra_root="${extra_root:+$extra_root, }$name"
    fi
    [ "$total" -le "$max_rows" ] || continue
    shown=$((shown + 1))

    groups="-"
    password="-"
    changed="-"
    age="-"
    expires="-"
    account_expires="-"
    last="unknown"
    case "$name" in
        -* | *[!A-Za-z0-9._@\$-]*)
            # Not a name to hand to a program.
            note="${note:+$note; }unusual name, not looked up"
            ;;
        *)
            groups=$(id -Gnz -- "$name" 2>/dev/null | tr '\0' ',')
            groups=${groups%,}
            groups=${groups//,/, }
            [ -n "$groups" ] || groups="-"

            case "$(passwd -S -- "$name" 2>/dev/null | awk '{ print $2; exit }')" in
                P | PS) password="set" ;;
                L | LK) password="locked" ;;
                NP)
                    password="NONE"
                    note="${note:+$note; }NO PASSWORD"
                    no_password="${no_password:+$no_password, }$name"
                    ;;
            esac

            aging=$(chage -l -- "$name" 2>/dev/null)
            if [ -n "$aging" ]; then
                changed=$(iso_day "$(printf '%s\n' "$aging" | sed -n 's/^Last password change[[:space:]]*:[[:space:]]*//p')")
                expires=$(iso_day "$(printf '%s\n' "$aging" | sed -n 's/^Password expires[[:space:]]*:[[:space:]]*//p')")
                account_expires=$(iso_day "$(printf '%s\n' "$aging" | sed -n 's/^Account expires[[:space:]]*:[[:space:]]*//p')")
                case "$changed" in
                    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9])
                        changed_at=$(date -d "$changed" +%s 2>/dev/null) && age=$(((now - changed_at) / 86400))
                        ;;
                esac
            fi

            if command -v lslogins >/dev/null 2>&1; then
                record=$(lslogins -e --time-format iso -o LAST-LOGIN,LAST-HOSTNAME -l "$name" 2>/dev/null)
                when=$(printf '%s\n' "$record" | sed -n 's/.*LAST[-_]LOGIN="\([^"]*\)".*/\1/p')
                from=$(printf '%s\n' "$record" | sed -n 's/.*LAST[-_]HOSTNAME="\([^"]*\)".*/\1/p')
                if [ -n "$when" ]; then
                    last="${when:0:10} ${when:11:5}${from:+ from $from}"
                elif [ -n "$record" ]; then
                    last="never"
                fi
            fi
            ;;
    esac

    identity_rows="$identity_rows$name$separator$uid$separator${shell:-/bin/sh (default)}$separator${home:--}$separator$groups$separator$note
"
    password_rows="$password_rows$name$separator$password$separator$changed$separator$age$separator$expires$separator$account_expires$separator$last
"
done <<EOF
$accounts
EOF

if [ "$total" -eq 0 ]; then
    echo "Result: no account with a sign-in shell was found, not even root."
    exit 0
fi

echo "== Accounts that can sign in =="
echo "Root and the accounts with a user ID from $uid_min to $uid_max that have a sign-in shell."
echo
printf '%s' "Name${separator}User ID${separator}Shell${separator}Home${separator}Groups${separator}Note
$identity_rows" | print_table
[ "$total" -le "$shown" ] || echo "... and $((total - shown)) more accounts that are not listed."
echo

echo "== Passwords and sign-ins =="
printf '%s' "Name${separator}Password${separator}Changed${separator}Age (days)${separator}Password expires${separator}Account expires${separator}Last sign-in
$password_rows" | print_table
echo
echo "Password: set, locked (no sign-in with a password; an SSH key still works) or NONE (signs in without one)."
echo "The last sign-in is the one the system recorded (lastlog); not every kind of sign-in is recorded."
echo

if [ -n "$system_with_shell" ]; then
    echo "== Service accounts with a sign-in shell =="
    echo "User ID below $uid_min, not listed above: $system_with_shell"
    echo
fi

result="Result: $total accounts can sign in"
[ "$total" -ne 1 ] || result="Result: 1 account can sign in"
[ -z "$extra_root" ] || result="$result; besides root, user ID 0 belongs to: $extra_root"
[ -z "$no_password" ] || result="$result; without a password: $no_password"
echo "$result."
exit 0
