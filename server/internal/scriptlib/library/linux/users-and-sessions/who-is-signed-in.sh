#!/usr/bin/env bash
# Shows who is signed in now (user, terminal, from where, since when) and the last ten sign-ins.
#
# EasyRMM built-in script linux.users.signed-in. Read-only.
# Exit code 0 always. Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

if [ $# -gt 0 ]; then
    echo "Unknown argument: $1" >&2
    exit 2
fi

separator=$(printf '\037')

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

# --- Signed in now -------------------------------------------------------------------------------------------
# Where systemd-logind runs it is the one asked: it knows every kind of session. "who" is asked only where
# systemd-logind does not answer: on some systems (Ubuntu 26.04 among them) "who" is confined so tightly that it
# prints nothing, and every try leaves refusals in the kernel's log. Last, where nobody was found, the SSH
# server's own processes are looked at: a system set up without the part that tells systemd-logind of sign-ins
# (pam_systemd, as in some containers) can have open SSH sessions that neither of the two knows of.
rows=""
users=""
count=0
closing=0
source=""
found_by_process="no"

add_row() {
    rows="$rows$1$separator$2$separator$3$separator$4$separator$5
"
    count=$((count + 1))
    case ", $users, " in
        *", $1, "*) ;;
        *) users="${users:+$users, }$1" ;;
    esac
}

properties=""
property() { printf '%s\n' "$properties" | sed -n "s/^$1=//p" | head -n 1; }

logind="no"
if command -v loginctl >/dev/null 2>&1 && sessions=$(loginctl list-sessions --no-legend 2>/dev/null); then
    logind="yes"
    source="systemd-logind"
    for id in $(printf '%s\n' "$sessions" | awk '{ print $1 }'); do
        properties=$(loginctl show-session "$id" -p Name -p TTY -p RemoteHost -p Service -p Type -p Class -p State -p Timestamp 2>/dev/null) || continue
        # Sessions of people only: not the greeter's, the lock screen's, or those of services and scheduled jobs.
        case "$(property Class)" in
            user*) ;;
            *) continue ;;
        esac
        if [ "$(property State)" = "closing" ]; then
            closing=$((closing + 1))
            continue
        fi
        name=$(property Name)
        [ -n "$name" ] || continue
        terminal=$(property TTY)
        from=$(property RemoteHost)
        # Timestamp reads "Wed 2026-12-02 09:02:23 UTC".
        since=$(property Timestamp | awk '{ print $2, substr($3, 1, 5) }')
        kind=$(property Service)
        type=$(property Type)
        case "$type" in
            '' | tty | unspecified) ;;
            *) kind="${kind:+$kind, }$type" ;;
        esac
        add_row "$name" "${terminal:--}" "${from:-local}" "${since:--}" "${kind:--}"
    done
fi

if [ "$logind" = "no" ] && command -v who >/dev/null 2>&1; then
    source="who"
    # A line reads "name pts/0 Dec  2 09:02 (10.0.0.5)"; by version the date is 2026-12-02 and the terminal two
    # words ("sshd pts/0"). The time is found first, and the rest is told from where it stands.
    while IFS="$separator" read -r name terminal from since; do
        [ -n "$name" ] || continue
        add_row "$name" "${terminal:--}" "${from:-local}" "$since" "-"
    done <<EOF
$(who 2>/dev/null | awk -v sep="$separator" '
    {
        at = 0
        for (i = 3; i <= NF; i++) if ($i ~ /^[0-9][0-9]:[0-9][0-9]$/) { at = i; break }
        if (!at) next
        if ($(at - 1) ~ /^[0-9][0-9][0-9][0-9]-/) { first = at - 1; since = $(at - 1) " " $at }
        else { first = at - 2; since = $(at - 2) " " $(at - 1) " " $at }
        terminal = ""
        for (i = 2; i < first; i++) terminal = terminal (terminal == "" ? "" : " ") $i
        from = ""
        if ($NF ~ /^\(.*\)$/) from = substr($NF, 2, length($NF) - 2)
        print $1 sep terminal sep from sep since
    }')
EOF
fi

if [ "$count" -eq 0 ]; then
    # The SSH server names the process of each open session "sshd: user@terminal" (newer versions: "sshd-session:
    # user@terminal"; "notty" where the session has no terminal). The SSH servers of containers on this computer
    # have such processes too; those live in another process namespace and are left out.
    own_namespace=$(readlink /proc/self/ns/pid 2>/dev/null)
    while read -r pid month day time year name terminal; do
        [ -n "$pid" ] || continue
        [ "$(readlink "/proc/$pid/ns/pid" 2>/dev/null)" = "$own_namespace" ] || continue
        since=$(date -d "$month $day $time $year" '+%Y-%m-%d %H:%M' 2>/dev/null) || since="$month $day $time"
        add_row "$name" "$terminal" "unknown" "$since" "sshd"
        found_by_process="yes"
    done <<EOF
$(ps -eo pid=,lstart=,args= 2>/dev/null | awk '
    # "1234 Wed Dec  2 09:02:23 2026 sshd-session: alice@pts/0"
    NF == 8 && ($7 == "sshd:" || $7 == "sshd-session:") && $8 ~ /@(pts\/[0-9]+|notty)$/ {
        n = split($8, part, "@")
        terminal = part[n]
        print $1, $3, $4, $5, $6, substr($8, 1, length($8) - length(terminal) - 1), (terminal == "notty" ? "-" : terminal)
    }')
EOF
fi

echo "== Signed in now =="
if [ "$count" -eq 0 ]; then
    echo "Nobody is signed in (asked: ${source:-the SSH server only; this computer has neither systemd-logind nor who})."
else
    printf '%s' "User${separator}Terminal${separator}From${separator}Since${separator}How
$rows" | print_table
    echo
    if [ "$found_by_process" = "yes" ]; then
        echo "${source:-This computer has neither systemd-logind nor who, which} lists no session, yet these SSH sessions are open: they were found"
        echo "among the SSH server's own processes. From where they come is not known this way."
    else
        echo "Source: $source."
    fi
fi
[ "$closing" -eq 0 ] || echo "$closing more sessions are closing: signed out, with programs left running."
echo

# --- The last sign-ins ---------------------------------------------------------------------------------------
echo "== Last sign-ins =="
last_line=""
listed=0
if command -v last >/dev/null 2>&1; then
    # More than ten are asked for, since restarts are in the same list and are left out here.
    history=$(last -n 60 -w --time-format iso 2>/dev/null | awk -v sep="$separator" '
        NF == 0 { next }
        $2 == "begins" { next }
        $2 == "system" && $3 == "boot" { next }
        {
            at = 0
            for (i = 3; i <= NF; i++) if ($i ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T/) { at = i; break }
            if (!at) next
            from = (at > 3 ? $3 : "local")
            started = substr($at, 1, 10) " " substr($at, 12, 5)
            ended = ""
            for (i = at + 1; i <= NF; i++) {
                word = $i
                if (word == "-" && ended == "") continue
                if (word ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T/) word = substr(word, 1, 10) " " substr(word, 12, 5)
                ended = ended (ended == "" ? "" : " ") word
            }
            if (ended == "still logged in") ended = "still signed in"
            print $1 sep $2 sep from sep started sep ended
            if (++shown == 10) exit
        }')
    if [ -n "$history" ]; then
        printf '%s\n' "User${separator}Terminal${separator}From${separator}Signed in${separator}Signed out (duration)
$history" | print_table
        listed=$(printf '%s\n' "$history" | wc -l)
        last_line=$(printf '%s\n' "$history" | awk -F '\037' 'NR == 1 { print $1 " on " $4 }')
    else
        echo "The sign-in record (wtmp) lists none."
    fi
elif command -v journalctl >/dev/null 2>&1; then
    echo "This computer has no \"last\" command (on Debian 13 and later it comes with the wtmpdb package), so these"
    echo "are read from the journal."
    # systemd-logind writes a message with this fixed ID when a session starts, for every kind of sign-in. It reads
    # "New session 8 of user alice." or, from newer versions, "New session '8' of user 'alice' with class 'user'
    # and type 'tty'."; those also write one for each user's service manager, which is not a sign-in.
    started=$(journalctl --no-pager -q -r -n 60 -o short-iso MESSAGE_ID=8d45620c1a4348dbb17410da57c60c66 2>/dev/null | awk -v sep="$separator" '
        $1 ~ /^[0-9][0-9][0-9][0-9]-/ {
            user = ""; session = ""; class = ""; type = ""
            for (i = 4; i < NF; i++) {
                if ($i == "session" && session == "") session = $(i + 1)
                if ($i == "user" && $(i - 1) == "of") { user = $(i + 1); if (i + 1 == NF) sub(/\.$/, "", user) }
                if ($i == "class") class = $(i + 1)
                if ($i == "type") { type = $(i + 1); sub(/\.$/, "", type) }
            }
            gsub(/\047/, "", user); gsub(/\047/, "", session); gsub(/\047/, "", class); gsub(/\047/, "", type)
            if (user == "" || (class != "" && class !~ /^user/)) next
            print user sep substr($1, 1, 10) " " substr($1, 12, 5) sep session sep (type == "" ? "-" : type)
            if (++shown == 10) exit
        }')
    # The SSH server writes "Accepted <method> for <user> from <address> port <port> ...". Only the newest 20000 of
    # its lines are read, so that a server under constant attack does not keep this script busy.
    accepted=$(journalctl --no-pager -q -r -n 20000 -o short-iso -t sshd -t sshd-session 2>/dev/null | awk -v sep="$separator" '
        $4 == "Accepted" && $6 == "for" && $8 == "from" {
            print $7 sep $9 sep substr($1, 1, 10) " " substr($1, 12, 5) sep $5
            if (++shown == 10) exit
        }')
    if [ -n "$started" ]; then
        echo
        echo "Sessions started (every kind of sign-in; some versions of systemd also count the start of a user's"
        echo "own service manager, which shows as a second session at the same time):"
        printf '%s\n' "User${separator}Signed in${separator}Session${separator}Kind
$started" | print_table
        listed=$(printf '%s\n' "$started" | wc -l)
        last_line=$(printf '%s\n' "$started" | awk -F '\037' 'NR == 1 { print $1 " on " $2 }')
    fi
    if [ -n "$accepted" ]; then
        echo
        echo "SSH sign-ins accepted:"
        printf '%s\n' "User${separator}From${separator}Signed in${separator}With
$accepted" | print_table
        if [ -z "$started" ]; then
            listed=$(printf '%s\n' "$accepted" | wc -l)
            last_line=$(printf '%s\n' "$accepted" | awk -F '\037' 'NR == 1 { print $1 " on " $3 " from " $2 }')
        fi
    fi
    if [ -z "$started" ] && [ -z "$accepted" ]; then
        echo "The journal lists none."
    fi
else
    echo "This computer has neither the \"last\" command nor a journal to read them from."
fi
echo

if [ "$count" -eq 0 ]; then
    result="Result: nobody is signed in"
elif [ "$count" -eq 1 ]; then
    result="Result: 1 session is open ($users)"
else
    result="Result: $count sessions are open ($users)"
fi
if [ -n "$last_line" ]; then
    result="$result; the last recorded sign-in was $last_line"
elif [ "$listed" -eq 0 ]; then
    result="$result; no earlier sign-in is on record"
fi
echo "$result."
exit 0
