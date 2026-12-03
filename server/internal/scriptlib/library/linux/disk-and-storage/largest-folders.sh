#!/usr/bin/env bash
# Lists the folders directly inside a folder by the disk space they take, largest first.
#
# EasyRMM built-in script linux.disk.largest-folders. Read-only.
# Exit code 0: the folders were measured. Exit code 1: the folder is not there, or measuring took too long.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

path="/"
top=20
while [ $# -gt 0 ]; do
    case "$1" in
        --path)
            [ $# -ge 2 ] || { echo "The option --path needs a value." >&2; exit 2; }
            path="$2"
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
case "$top" in
    '' | *[!0-9]* | ????*) echo "The value of --top must be a whole number from 1 to 200." >&2; exit 2 ;;
esac
top=$((10#$top))
if [ "$top" -lt 1 ] || [ "$top" -gt 200 ]; then
    echo "The value of --top must be a whole number from 1 to 200." >&2
    exit 2
fi
case "$path" in
    /*) ;;
    *) echo "The value of --path must be a full path that starts with a slash, such as /var." >&2; exit 2 ;;
esac
case "$path" in
    *[[:cntrl:]]*) echo "The value of --path has a control character in it." >&2; exit 2 ;;
esac

if [ ! -d "$path" ]; then
    echo "Result: the folder $path is not there on this computer."
    exit 1
fi
# The folder itself, when the path is a link to it.
folder=$(readlink -f -- "$path" 2>/dev/null)
[ -n "$folder" ] || folder=$path

# The walk reads every folder below, so it runs at the lowest priority for the processor and, where ionice is
# installed, only when the disk is idle. It stays on the folder's own file system (-x) and is stopped after 15 minutes.
limit_seconds=900
measure() {
    if command -v ionice >/dev/null 2>&1; then
        timeout "$limit_seconds" nice -n 19 ionice -c 3 du -x -k --max-depth=1 -- "$folder" 2>/dev/null
    else
        timeout "$limit_seconds" nice -n 19 du -x -k --max-depth=1 -- "$folder" 2>/dev/null
    fi
}
listing=$(measure)
code=$?
stopped=0
[ "$code" -eq 124 ] && stopped=1

# du prints "kilobytes<tab>folder" for each folder inside and, last, for the folder itself.
tab=$(printf '\t')
total_kb=""
if [ "$stopped" -eq 0 ]; then
    total_kb=$(printf '%s\n' "$listing" | tail -n 1 | awk -F '\t' '{ print $1 }')
    listing=$(printf '%s\n' "$listing" | sed '$d')
fi
case "$total_kb" in
    '' | *[!0-9]*) total_kb="" ;;
esac
if [ -z "$total_kb" ] && [ "$stopped" -eq 0 ]; then
    echo "Result: the folder $folder could not be measured (du ended with exit code $code)."
    exit 1
fi
inside=0
[ -n "$listing" ] && inside=$(printf '%s\n' "$listing" | wc -l)

device=$(df -P -T -- "$folder" 2>/dev/null | tail -n +2 | awk '{ print $1 " (" $2 ")"; exit }')
echo "Folder:      $folder"
echo "File system: ${device:-not known}"
echo

if [ "$inside" -gt 0 ]; then
    printf '%s\n' "$listing" | sort -t "$tab" -k 1,1nr | head -n "$top" | awk -F '\t' -v total="${total_kb:-0}" '
        function human(kb) {
            if (kb >= 1073741824) return sprintf("%.1f TB", kb / 1073741824)
            if (kb >= 1048576) return sprintf("%.1f GB", kb / 1048576)
            if (kb >= 1024) return sprintf("%.1f MB", kb / 1024)
            return sprintf("%d KB", kb)
        }
        BEGIN { printf "%10s  %5s  %s\n", "Size", "Share", "Folder" }
        {
            name = $0
            sub(/^[^\t]*\t/, "", name)
            share = "-"
            if (total > 0) share = sprintf("%d%%", 100 * $1 / total)
            printf "%10s  %5s  %s\n", human($1), share, name
        }'
    [ "$inside" -gt "$top" ] && echo "... and $((inside - top)) smaller folders."
    echo
fi

# Folders that are other file systems (mount points) are not part of this one and are left out.
other=""
other_count=0
own_device=$(stat -c '%d' -- "$folder" 2>/dev/null)
base=${folder%/}
for child in "$base"/* "$base"/.[!.]*; do
    [ -d "$child" ] && [ ! -L "$child" ] || continue
    if [ "$(stat -c '%d' -- "$child" 2>/dev/null)" != "$own_device" ]; then
        other_count=$((other_count + 1))
        [ "$other_count" -le 20 ] && other="${other:+$other, }$child"
    fi
done
if [ "$other_count" -gt 0 ]; then
    [ "$other_count" -gt 20 ] && other="$other and $((other_count - 20)) more"
    echo "Not counted, because they are other file systems: $other."
    echo
fi

human() {
    awk -v kb="$1" 'BEGIN {
        if (kb >= 1073741824) printf "%.1f TB", kb / 1073741824
        else if (kb >= 1048576) printf "%.1f GB", kb / 1048576
        else if (kb >= 1024) printf "%.1f MB", kb / 1024
        else printf "%d KB", kb
    }'
}

if [ "$stopped" -eq 1 ]; then
    echo "Result: measuring $folder was stopped after $((limit_seconds / 60)) minutes; only the $inside folders above were finished. Name a folder further down with --path."
    exit 1
fi
if [ "$inside" -eq 0 ]; then
    echo "Result: $folder has no folders inside on its file system; it holds $(human "$total_kb")."
    exit 0
fi
largest=$(printf '%s\n' "$listing" | sort -t "$tab" -k 1,1nr | head -n 1)
largest_kb=${largest%%"$tab"*}
largest_name=${largest#*"$tab"}
in_folders=$(printf '%s\n' "$listing" | awk -F '\t' '{ sum += $1 } END { printf "%d", sum }')
files_kb=$((total_kb - in_folders))
[ "$files_kb" -lt 0 ] && files_kb=0
echo "Total: $(human "$total_kb") in $folder, of which $(human "$files_kb") in files that are in no folder inside it."
echo "Result: $folder holds $(human "$total_kb"); the largest folder inside is $largest_name with $(human "$largest_kb")."
exit 0
