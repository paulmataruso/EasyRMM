#!/usr/bin/env bash
# Shows who may use sudo: the members of the administrative groups and the rules in /etc/sudoers and /etc/sudoers.d.
#
# EasyRMM built-in script linux.users.sudo-rights. Read-only.
# Exit code 0: the rules were listed, or sudo is not installed. Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

if [ $# -gt 0 ]; then
    echo "Unknown argument: $1" >&2
    exit 2
fi

separator=$(printf '\037')
max_rules=200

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

# Adds $2 to the list named $1 (names joined by ", ") unless it is in it.
add_to() {
    local current="${!1}"
    case ", $current, " in
        *", $2, "*) ;;
        *) printf -v "$1" '%s' "${current:+$current, }$2" ;;
    esac
}

if ! command -v sudo >/dev/null 2>&1 && [ ! -e /etc/sudoers ]; then
    echo "Result: sudo is not installed on this computer; only root administers it."
    exit 0
fi

# --- Reading the sudoers files -------------------------------------------------------------------------------
# /etc/sudoers and everything it includes, in the order sudo reads them. A line that ends in a backslash goes on
# in the next one. The lines are only sorted into kinds here; sudo's own check below says whether they are valid.
rules=""
rule_count=0
no_password_count=0
aliases=""
defaults_no_password=""
files_list=""
files_read=0
unreadable=""
named_groups=""
named_users=""
named_aliases=""
everyone="no"

add_rule() {
    local file="$1" text="$2" mark="" subject
    rule_count=$((rule_count + 1))
    case "$text" in
        *NOPASSWD*)
            mark="NO PASSWORD"
            no_password_count=$((no_password_count + 1))
            ;;
    esac
    # Whom the rule is for: a user, a %group, an alias in capitals, or ALL.
    subject=${text%%[[:space:]]*}
    case "$subject" in
        ALL) everyone="yes" ;;
        %[A-Za-z_]*) add_to named_groups "${subject#%}" ;;
        [A-Z]*)
            if [ "$subject" = "${subject^^}" ]; then
                add_to named_aliases "$subject"
            else
                add_to named_users "$subject"
            fi
            ;;
        [a-z_]*) add_to named_users "$subject" ;;
    esac
    [ "$rule_count" -le "$max_rules" ] || return 0
    rules="$rules$file$separator$text$separator$mark
"
}

read_sudoers() {
    local file="$1" line target entry name
    [ "$files_read" -lt 60 ] || return 0
    if [ ! -f "$file" ] || [ ! -r "$file" ]; then
        add_to unreadable "$file"
        return 0
    fi
    files_read=$((files_read + 1))
    add_to files_list "$file"
    while IFS= read -r line; do
        case "$line" in
            '#include '* | '@include '* | '#includedir '* | '@includedir '*)
                target=${line#* }
                target=${target#\"}
                target=${target%\"}
                case "$target" in
                    /*) ;;
                    *) target="${file%/*}/$target" ;;
                esac
                case "$line" in
                    ?include' '*) read_sudoers "$target" ;;
                    *)
                        # sudo leaves out the files whose name ends in ~ or has a dot in it.
                        for entry in "$target"/*; do
                            name=${entry##*/}
                            case "$name" in
                                *~ | *.*) continue ;;
                            esac
                            [ -f "$entry" ] && read_sudoers "$entry"
                        done
                        ;;
                esac
                ;;
            '#'[0-9]*) add_rule "$file" "$line" ;;
            '#'*) ;;
            Defaults*)
                case "$line" in
                    *'!authenticate'*) defaults_no_password="$defaults_no_password$file$separator$line
" ;;
                esac
                ;;
            User_Alias* | Runas_Alias* | Host_Alias* | Cmnd_Alias* | Cmd_Alias*)
                aliases="$aliases$file$separator$line
"
                ;;
            *) add_rule "$file" "$line" ;;
        esac
    done < <(awk '
        {
            sub(/\r$/, "")
            if (pending != "") { $0 = pending $0; pending = "" }
            if ($0 ~ /\\$/) { sub(/\\$/, ""); pending = $0; next }
            gsub(/[ \t]+/, " ")
            sub(/^ /, "")
            sub(/ $/, "")
            if ($0 != "") print
        }
        END { if (pending != "") print pending }' "$file" 2>/dev/null)
}

read_sudoers /etc/sudoers

# --- Administrative groups -----------------------------------------------------------------------------------
# sudo (Debian, Ubuntu), wheel (RHEL family) and admin (older Ubuntu), and every group a rule names.
# A group's members are those listed for it and those who have it as their own (primary) group.
group_members() {
    local entry gid listed primary
    entry=$(getent group "$1" 2>/dev/null) || return 1
    gid=$(printf '%s\n' "$entry" | cut -d: -f3)
    listed=$(printf '%s\n' "$entry" | cut -d: -f4 | tr ',' '\n')
    primary=$(getent passwd 2>/dev/null | awk -F: -v gid="$gid" '$4 == gid { print $1 }')
    printf '%s\n%s\n' "$listed" "$primary" | awk 'NF && !seen[$0]++' | paste -sd, - | sed 's/,/, /g'
}

group_rows=""
people="$named_users"
seen_groups=""
while IFS= read -r group; do
    [ -n "$group" ] || continue
    case ", $seen_groups, " in
        *", $group, "*) continue ;;
    esac
    add_to seen_groups "$group"
    members=$(group_members "$group") || continue
    named="no"
    case ", $named_groups, " in
        *", $group, "*) named="yes" ;;
    esac
    group_rows="$group_rows$group$separator${members:-(no members)}$separator$named
"
    [ "$named" = "yes" ] || continue
    while IFS= read -r member; do
        [ -z "$member" ] || add_to people "$member"
    done <<EOF
$(printf '%s\n' "$members" | sed 's/, /\n/g')
EOF
done <<EOF
sudo
wheel
admin
$(printf '%s\n' "$named_groups" | sed 's/, /\n/g')
EOF

# Root is not news.
others=""
while IFS= read -r person; do
    [ -z "$person" ] || [ "$person" = "root" ] || add_to others "$person"
done <<EOF
$(printf '%s\n' "$people" | sed 's/, /\n/g')
EOF
other_count=0
[ -z "$others" ] || other_count=$(printf '%s\n' "$others" | sed 's/, /\n/g' | wc -l)

echo "== Administrative groups =="
if [ -z "$group_rows" ]; then
    echo "None of the groups sudo, wheel and admin exists, and no rule names a group."
else
    printf '%s' "Group${separator}Members${separator}Named in a sudo rule
$group_rows" | print_table
fi
echo

echo "== Rules in force =="
echo "Read from: ${files_list:-no file}."
[ -z "$unreadable" ] || echo "Could not be read: $unreadable."
if command -v visudo >/dev/null 2>&1; then
    if check=$(visudo -c 2>&1); then
        echo "sudo's own check of these files (visudo -c): passed."
    else
        echo "sudo's own check of these files (visudo -c): FAILED. sudo may refuse to work until this is put right:"
        printf '%s\n' "$check" | sed 's/^/    /'
    fi
fi
echo
if [ "$rule_count" -eq 0 ]; then
    echo "No rule: nobody may use sudo."
else
    printf '%s' "File${separator}Rule${separator}Note
$rules" | print_table
    [ "$rule_count" -le "$max_rules" ] || echo "... and $((rule_count - max_rules)) more rules that are not listed."
fi
echo

if [ -n "$defaults_no_password" ]; then
    echo "== Settings that take the password away =="
    printf '%s' "File${separator}Setting
$defaults_no_password" | print_table
    echo
fi

if [ -n "$aliases" ]; then
    echo "== Aliases the rules use =="
    printf '%s' "File${separator}Alias
$aliases" | print_table
    echo
fi

if grep -Eqs '^[[:space:]]*sudoers:.*(sss|ldap)' /etc/nsswitch.conf; then
    echo "Rules also come from a directory service (the sudoers line of /etc/nsswitch.conf); those are not listed."
    echo
fi

if [ "$everyone" = "yes" ]; then
    result="Result: a rule is for ALL, so every account may use sudo for what that rule allows"
elif [ "$other_count" -eq 0 ]; then
    result="Result: besides root, no account is named by a sudo rule or is in a group one names"
elif [ "$other_count" -eq 1 ]; then
    result="Result: besides root, 1 account may use sudo ($others)"
else
    result="Result: besides root, $other_count accounts may use sudo ($others)"
fi
[ -z "$named_aliases" ] || result="$result, and those in the aliases $named_aliases"
if [ "$rule_count" -eq 1 ]; then
    result="$result; 1 rule"
else
    result="$result; $rule_count rules"
fi
if [ "$no_password_count" -gt 0 ]; then
    result="$result, $no_password_count without a password"
else
    result="$result, none without a password"
fi
[ -z "$defaults_no_password" ] || result="$result, and a setting takes the password away"
echo "$result."
exit 0
