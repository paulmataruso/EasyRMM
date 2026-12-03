#!/usr/bin/env bash
# Searches the systemd journal for a text, a unit or a priority, and shows the latest entries that match.
#
# EasyRMM built-in script linux.logs.search. Read-only.
# Exit code 0 always, also when nothing matches or there is no journal. Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

text=""
unit=""
hours=24
priority=""
top=100
while [ $# -gt 0 ]; do
    case "$1" in
        --text)
            [ $# -ge 2 ] || { echo "The option --text needs a value." >&2; exit 2; }
            text="$2"
            shift 2
            ;;
        --unit)
            [ $# -ge 2 ] || { echo "The option --unit needs a value." >&2; exit 2; }
            unit="$2"
            shift 2
            ;;
        --hours)
            [ $# -ge 2 ] || { echo "The option --hours needs a value." >&2; exit 2; }
            hours="$2"
            shift 2
            ;;
        --priority)
            [ $# -ge 2 ] || { echo "The option --priority needs a value." >&2; exit 2; }
            priority="$2"
            shift 2
            ;;
        --top)
            [ $# -ge 2 ] || { echo "The option --top needs a value." >&2; exit 2; }
            top="$2"
            shift 2
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done
case "$hours" in
    '' | *[!0-9]* | ?????*) echo "The value of --hours must be a whole number from 1 to 8760." >&2; exit 2 ;;
esac
hours=$((10#$hours))
if [ "$hours" -lt 1 ] || [ "$hours" -gt 8760 ]; then
    echo "The value of --hours must be a whole number from 1 to 8760." >&2
    exit 2
fi
case "$top" in
    '' | *[!0-9]* | ?????*) echo "The value of --top must be a whole number from 1 to 1000." >&2; exit 2 ;;
esac
top=$((10#$top))
if [ "$top" -lt 1 ] || [ "$top" -gt 1000 ]; then
    echo "The value of --top must be a whole number from 1 to 1000." >&2
    exit 2
fi
# A unit's name is letters, digits and a few signs; it goes on journalctl's command line.
case "$unit" in
    -* | *[!A-Za-z0-9@_.:-]*)
        echo "The value of --unit must be a unit's name, such as ssh.service: letters, digits and @ _ . : - only." >&2
        exit 2
        ;;
esac
if [ "${#unit}" -gt 255 ]; then
    echo "The value of --unit is longer than a unit's name can be." >&2
    exit 2
fi
case "$priority" in
    '' | err | warning | info) ;;
    *) echo "The value of --priority must be err, warning or info." >&2; exit 2 ;;
esac
case "$text" in
    *[[:cntrl:]]*) echo "The value of --text has a control character in it." >&2; exit 2 ;;
esac
if [ "${#text}" -gt 200 ]; then
    echo "The value of --text is longer than 200 characters." >&2
    exit 2
fi

if ! command -v journalctl >/dev/null 2>&1; then
    echo "Result: this computer has no systemd journal (journalctl is not installed); its logs are files under /var/log."
    exit 0
fi

arguments=(-q --no-pager -o short-iso --since "-${hours}h")
asked="the last $hours hours"
[ "$hours" -eq 1 ] && asked="the last hour"
if [ -n "$unit" ]; then
    arguments+=("--unit=$unit")
    asked="$asked, unit $unit"
fi
if [ -n "$priority" ]; then
    arguments+=(-p "$priority")
    asked="$asked, priority $priority and worse"
fi
[ -n "$text" ] && asked="$asked, with the text \"$text\""
echo "Searched: $asked."
echo

# The text is looked for as it is, in any case of letters, not as a pattern: awk gets it through the environment
# and compares plain strings. All matching lines are counted; the latest ones are kept and shown.
found=$(journalctl "${arguments[@]}" 2>/dev/null | SEARCH_TEXT="$text" awk -v keep="$top" '
    BEGIN { wanted = tolower(ENVIRON["SEARCH_TEXT"]) }
    wanted == "" || index(tolower($0), wanted) > 0 {
        matches++
        line = $0
        if (length(line) > 1000) line = substr(line, 1, 997) "..."
        kept[matches % keep] = line
    }
    END {
        print "T|" matches + 0
        first = matches - keep + 1
        if (first < 1) first = 1
        for (i = first; i <= matches; i++) print "L|" kept[i % keep]
    }')

matches=$(printf '%s\n' "$found" | sed -n 's/^T|//p')
matches=${matches:-0}
if [ "$matches" -eq 0 ]; then
    echo "Result: nothing in the journal matches."
    exit 0
fi
printf '%s\n' "$found" | sed -n 's/^L|//p'
echo
if [ "$matches" -gt "$top" ]; then
    echo "Result: $matches lines match; the latest $top are shown."
elif [ "$matches" -eq 1 ]; then
    echo "Result: 1 line matches."
else
    echo "Result: $matches lines match; all are shown."
fi
exit 0
