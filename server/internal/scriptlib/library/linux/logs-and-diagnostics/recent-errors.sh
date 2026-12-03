#!/usr/bin/env bash
# Lists what logged errors lately, from the systemd journal: by unit or program, with how often and the latest message.
#
# EasyRMM built-in script linux.logs.recent-errors. Read-only.
# Exit code 0 always, also when there is no journal. Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

hours=24
top=25
while [ $# -gt 0 ]; do
    case "$1" in
        --hours)
            [ $# -ge 2 ] || { echo "The option --hours needs a value." >&2; exit 2; }
            hours="$2"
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
    '' | *[!0-9]* | ????*) echo "The value of --hours must be a whole number from 1 to 720." >&2; exit 2 ;;
esac
hours=$((10#$hours))
if [ "$hours" -lt 1 ] || [ "$hours" -gt 720 ]; then
    echo "The value of --hours must be a whole number from 1 to 720." >&2
    exit 2
fi
case "$top" in
    '' | *[!0-9]* | ????*) echo "The value of --top must be a whole number from 1 to 100." >&2; exit 2 ;;
esac
top=$((10#$top))
if [ "$top" -lt 1 ] || [ "$top" -gt 100 ]; then
    echo "The value of --top must be a whole number from 1 to 100." >&2
    exit 2
fi

if ! command -v journalctl >/dev/null 2>&1; then
    echo "Result: this computer has no systemd journal (journalctl is not installed); its logs are files under /var/log."
    exit 0
fi
period="$hours hours"
[ "$hours" -eq 1 ] && period="hour"

# Entries of priority "err" and worse (crit, alert, emerg), one JSON object on each line. At most the latest
# 100000 are read, so that a computer that logs errors without end still answers.
limit=100000
fields=()
# systemd before 236 cannot narrow the output to some fields; it then prints all of them, which reads the same.
if journalctl --output-fields=MESSAGE -n 0 >/dev/null 2>&1; then
    fields=("--output-fields=MESSAGE,PRIORITY,_SYSTEMD_UNIT,UNIT,SYSLOG_IDENTIFIER,_COMM")
fi

# From each entry: who logged it, when, and the message. An entry is counted under its systemd unit when it has
# one of its own; under the unit it is about when systemd itself says it ("Failed to start ..."); otherwise under
# the program's name.
groups=$(journalctl -q --no-pager -p 3 --since "-${hours}h" -n "$limit" -o json ${fields[@]+"${fields[@]}"} 2>/dev/null | awk '
    # The text of the JSON field "key" of the line, with its escapes undone; nothing when it is not text.
    function field(line, key,    pattern, start, value, out, c) {
        pattern = "\"" key "\":\""
        start = index(line, pattern)
        if (start == 0) return ""
        value = substr(line, start + length(pattern))
        out = ""
        while (match(value, /[\\"]/)) {
            out = out substr(value, 1, RSTART - 1)
            if (substr(value, RSTART, 1) == "\"") return out
            c = substr(value, RSTART + 1, 1)
            if (c == "u") { out = out "?"; value = substr(value, RSTART + 6); continue }
            if (c == "n" || c == "t" || c == "r") c = " "
            out = out c
            value = substr(value, RSTART + 2)
        }
        return out value
    }
    {
        unit = field($0, "_SYSTEMD_UNIT")
        about = field($0, "UNIT")
        program = field($0, "SYSLOG_IDENTIFIER")
        if (program == "") program = field($0, "_COMM")
        if (unit == "init.scope" && about != "") who = about
        else if (unit ~ /\.(service|socket|timer|mount|path)$/ && unit !~ /^user@/) who = unit
        else if (program != "") who = program
        else if (unit != "") who = unit
        else who = "(not known)"
        message = field($0, "MESSAGE")
        if (message == "") message = "(the message is not text)"
        # The lines below are "count|when|who|message": only the message, which comes last, may have a "|" in it.
        gsub(/\|/, "/", who)
        if (length(message) > 200) message = substr(message, 1, 197) "..."
        count[who]++
        last[who] = message
        when[who] = substr(field($0, "__REALTIME_TIMESTAMP"), 1, 10)
        total++
    }
    END {
        for (who in count) print count[who] "|" when[who] "|" who "|" last[who]
        print "T|" total + 0
    }')

total=$(printf '%s\n' "$groups" | sed -n 's/^T|//p')
total=${total:-0}
rows=$(printf '%s\n' "$groups" | grep -v '^T|' | sort -t '|' -k 1,1nr -k 2,2nr)
if [ "$total" -eq 0 ] || [ -z "$rows" ]; then
    echo "Result: no error entries in the journal in the last $period."
    exit 0
fi
sources=$(printf '%s\n' "$rows" | wc -l)

printf '%7s  %-16s  %-34s  %s\n' "Entries" "Latest" "Unit or program" "Latest message"
printf '%s\n' "$rows" | head -n "$top" | while IFS='|' read -r count when who message; do
    stamp=$(date -d "@$when" '+%Y-%m-%d %H:%M' 2>/dev/null)
    printf '%7s  %-16s  %-34s  %s\n' "$count" "${stamp:--}" "$who" "$message"
done
[ "$sources" -gt "$top" ] && echo "... and $((sources - top)) more units or programs with fewer entries."
echo
[ "$total" -ge "$limit" ] && echo "Only the latest $limit error entries were read; there are more."
first=$(printf '%s\n' "$rows" | head -n 1)
first_count=${first%%|*}
first_who=$(printf '%s\n' "$first" | awk -F '|' '{ print $3 }')
if [ "$sources" -eq 1 ]; then
    echo "Result: $total error entries in the last $period, all from $first_who."
else
    echo "Result: $total error entries in the last $period, from $sources units or programs; most are from $first_who ($first_count)."
fi
exit 0
