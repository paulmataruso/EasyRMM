#!/usr/bin/env bash
# Lists every account's authorized SSH keys: type, size, fingerprint, comment and the options that restrict them.
#
# EasyRMM built-in script linux.users.ssh-authorized-keys. Read-only. It reads public keys only.
# Exit code 0: the keys were listed (or there are none). Exit code 1: the keys cannot be read on this computer.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

if [ $# -gt 0 ]; then
    echo "Unknown argument: $1" >&2
    exit 2
fi

separator=$(printf '\037')
max_keys=500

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

if ! command -v ssh-keygen >/dev/null 2>&1; then
    echo "Result: ssh-keygen is not installed, so key fingerprints cannot be worked out on this computer."
    exit 1
fi

# Where the SSH server looks for keys. Its own answer is asked for; without a server the default applies.
# %h is the account's home, %u its name; a path that does not start with / is inside the home.
patterns=".ssh/authorized_keys .ssh/authorized_keys2"
keys_command=""
certificate_authorities=""
sshd=$(command -v sshd 2>/dev/null) || sshd=""
if [ -z "$sshd" ] && [ -x /usr/sbin/sshd ]; then
    sshd=/usr/sbin/sshd
fi
if [ -n "$sshd" ]; then
    settings=$("$sshd" -T 2>/dev/null) || settings=""
    answer=$(printf '%s\n' "$settings" | sed -n 's/^authorizedkeysfile //p' | head -n 1)
    [ -z "$answer" ] || patterns="$answer"
    keys_command=$(printf '%s\n' "$settings" | sed -n 's/^authorizedkeyscommand //p' | head -n 1)
    certificate_authorities=$(printf '%s\n' "$settings" | sed -n 's/^trustedusercakeys //p' | head -n 1)
fi
[ "$keys_command" != "none" ] || keys_command=""
[ "$certificate_authorities" != "none" ] || certificate_authorities=""

# One row for a line of an authorized keys file: type, bits, fingerprint, comment and options; it fails when the
# line is not a key. A line is "[options] type key [comment]".
describe_key() {
    local line="$1" print bits fingerprint type comment options
    print=$(printf '%s\n' "$line" | ssh-keygen -l -f /dev/stdin 2>/dev/null) || return 1
    [ -n "$print" ] || return 1
    # ssh-keygen answers "256 SHA256:... the comment (ED25519)".
    bits=${print%% *}
    print=${print#* }
    fingerprint=${print%% *}
    print=${print#* }
    type=${print##* (}
    type=${type%)}
    comment=${print% (*}
    [ "$comment" != "no comment" ] || comment="-"
    # The options are what stands before the key's type; they are separated by commas outside quotes. Every key
    # itself starts with AAAA.
    options=$(printf '%s\n' "$line" | awk '
        function describe(item,    name, value) {
            name = item
            sub(/=.*/, "", name)
            if (name == item) return item
            value = substr(item, length(name) + 2)
            if (name == "from") return item
            if (name == "command" || name == "permitopen" || name == "permitlisten" || name == "principals") {
                if (length(value) > 60) value = substr(value, 1, 57) "...\""
                return name "=" value
            }
            # What other options hold is not shown: environment= can carry anything.
            return name "=..."
        }
        {
            if (!match($0, /(^|[ \t])(ssh-|ecdsa-|sk-)[a-z0-9@.-]+[ \t]+AAAA/)) exit
            options = substr($0, 1, RSTART - 1)
            sub(/^[ \t]+/, "", options)
            if (options == "") exit
            out = ""; item = ""; quoted = 0
            for (i = 1; i <= length(options); i++) {
                c = substr(options, i, 1)
                if (c == "\\") { item = item c substr(options, i + 1, 1); i++; continue }
                if (c == "\"") quoted = !quoted
                if (c == "," && !quoted) { out = out (out == "" ? "" : ", ") describe(item); item = ""; continue }
                item = item c
            }
            if (item != "") out = out (out == "" ? "" : ", ") describe(item)
            print out
        }')
    printf '%s\n' "$type$separator$bits$separator$fingerprint$separator$comment$separator${options:--}"
}

echo "== Authorized SSH keys =="
echo "Looked for where the SSH server looks (AuthorizedKeysFile): $patterns"
echo

key_count=0
option_count=0
notes=""
accounts_with_keys=""
declare -A seen_files=()
read -r -a pattern_list <<EOF
$patterns
EOF

while IFS=: read -r name _ _ _ _ home shell; do
    [ -n "$name" ] || continue
    for pattern in "${pattern_list[@]}"; do
        file=${pattern//%%/$separator}
        file=${file//%h/$home}
        file=${file//%u/$name}
        file=${file//$separator/%}
        case "$file" in
            /*) ;;
            *)
                [ -n "$home" ] || continue
                file="${home%/}/$file"
                ;;
        esac
        [ -f "$file" ] || continue
        if [ -n "${seen_files[$file]:-}" ]; then
            # A second account with the same home; worth a line unless its shell lets nobody in anyway.
            case "${shell##*/}" in
                nologin | false) ;;
                *) notes="$notes$file is also read for the account $name, which has the same home as ${seen_files[$file]}.
" ;;
            esac
            continue
        fi
        seen_files[$file]=$name
        if [ ! -r "$file" ]; then
            notes="$notes$file could not be read.
"
            continue
        fi

        rows=""
        number=0
        while IFS= read -r line || [ -n "$line" ]; do
            number=$((number + 1))
            case "$line" in
                '' | '#'*) continue ;;
            esac
            [ -n "${line//[[:space:]]/}" ] || continue
            if described=$(describe_key "$line"); then
                key_count=$((key_count + 1))
                case "$described" in
                    *"$separator-") ;;
                    *) option_count=$((option_count + 1)) ;;
                esac
                [ "$key_count" -gt "$max_keys" ] || rows="$rows$described
"
            else
                notes="$notes$file line $number is not a key the SSH server would accept.
"
            fi
        done <"$file"
        [ -n "$rows" ] || continue

        case ", $accounts_with_keys, " in
            *", $name, "*) ;;
            *) accounts_with_keys="${accounts_with_keys:+$accounts_with_keys, }$name" ;;
        esac
        heading="$name: $file"
        case "${shell##*/}" in
            nologin | false) heading="$heading (the account's shell, $shell, lets nobody in)" ;;
        esac
        echo "$heading"
        printf '%s' "Type${separator}Bits${separator}Fingerprint${separator}Comment${separator}Options
$rows" | print_table | sed 's/^/  /'
        echo

        # sshd ignores a key file that others can write to (StrictModes): such keys do not work.
        owner=$(stat -c %U "$file" 2>/dev/null)
        mode=$(stat -c %a "$file" 2>/dev/null)
        case "${mode: -2}" in
            *[2367]*) notes="$notes$file can be written to by its group or by everyone (mode $mode); the SSH server ignores such a file unless StrictModes is off.
" ;;
        esac
        if [ -n "$owner" ] && [ "$owner" != "$name" ] && [ "$owner" != "root" ]; then
            notes="$notes$file belongs to $owner, not to $name.
"
        fi
    done
done <<EOF
$(getent passwd 2>/dev/null)
EOF

if [ "$key_count" -eq 0 ]; then
    echo "No account has an authorized key."
    echo
elif [ "$key_count" -gt "$max_keys" ]; then
    echo "... and $((key_count - max_keys)) more keys that are not listed."
    echo
fi
if [ -n "$notes" ]; then
    echo "== To look at =="
    printf '%s' "$notes"
    echo
fi
if [ -n "$keys_command" ]; then
    echo "The SSH server also asks a program for keys (AuthorizedKeysCommand $keys_command); those are not listed."
    echo
fi
if [ -n "$certificate_authorities" ]; then
    echo "The SSH server also accepts certificates signed by the authorities in $certificate_authorities (TrustedUserCAKeys)."
    echo
fi

if [ "$key_count" -eq 0 ]; then
    echo "Result: no account has an authorized SSH key."
    exit 0
fi
accounts=$(printf '%s\n' "$accounts_with_keys" | sed 's/, /\n/g' | wc -l)
keys="$key_count authorized SSH keys"
[ "$key_count" -ne 1 ] || keys="1 authorized SSH key"
holders="$accounts accounts"
[ "$accounts" -ne 1 ] || holders="1 account"
with_options="$option_count with options that restrict them"
[ "$option_count" -ne 0 ] || with_options="none with options that restrict them"
echo "Result: $keys for $holders ($accounts_with_keys); $with_options."
exit 0
