#!/usr/bin/env bash
# Deletes the package files that the package manager downloaded and kept, to free disk space.
#
# EasyRMM built-in script linux.disk.clean-package-cache. Changes the computer: the downloaded package files in
# the package manager's cache are deleted (apt-get clean, or dnf clean packages). No package is uninstalled, and
# no restart is needed. With --dry-run it only says what it would do.
# Exit code 0: the cache was cleaned (or would be), or the computer has no package manager this script knows.
# Exit code 1: the package manager refused. Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

dry_run=0
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run)
            dry_run=1
            shift
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

have() {
    command -v "$1" >/dev/null 2>&1
}

megabytes() {
    awk -v bytes="$1" 'BEGIN { printf "%.1f MB", bytes / 1048576 }'
}

gigabytes() {
    awk -v kb="$1" 'BEGIN { printf "%.2f GB", kb / 1048576 }'
}

# "1 file", "2 files".
files_text() {
    if [ "$1" -eq 1 ]; then echo "1 file"; else echo "$1 files"; fi
}

# Which package manager, where it keeps downloaded packages, and what they are called there.
if have apt-get; then
    manager="apt"
    cache="/var/cache/apt/archives"
    pattern="*.deb"
elif have dnf; then
    manager="dnf"
    cache="/var/cache/dnf"
    # dnf 5 (Fedora 41 and later) keeps its cache elsewhere.
    [ -d /var/cache/libdnf5 ] && cache="/var/cache/libdnf5"
    pattern="*.rpm"
elif have yum; then
    manager="yum"
    cache="/var/cache/yum"
    pattern="*.rpm"
else
    echo "Result: this computer has neither apt-get nor dnf or yum, so there is no package cache to clean."
    exit 0
fi

# The downloaded package files in the cache: "count bytes".
cached() {
    if [ -d "$cache" ]; then
        find "$cache" -type f -name "$pattern" -printf '%s\n' 2>/dev/null | awk '{ n++; sum += $1 } END { printf "%d %d\n", n, sum }'
    else
        echo "0 0"
    fi
}

# Free space, in kB, of the file system that holds the cache.
free_kb() {
    df -P -k -- "$cache" 2>/dev/null | tail -n +2 | awk '{ print $4; exit }'
}

read -r files_before bytes_before <<EOF
$(cached)
EOF
free_before=$(free_kb)

printf '%-20s %s\n' "Package manager:" "$manager"
printf '%-20s %s\n' "Cache:" "$cache"
printf '%-20s %s\n' "Downloaded packages:" "$(files_text "$files_before"), $(megabytes "$bytes_before")"

if [ "$dry_run" -eq 1 ]; then
    echo
    if [ "$files_before" -eq 0 ]; then
        echo "Result: nothing was changed (dry run); there are no downloaded packages in $cache to delete."
    else
        echo "Result: nothing was changed (dry run); cleaning would delete $(files_text "$files_before") and free $(megabytes "$bytes_before")."
    fi
    exit 0
fi

# Only downloaded package files are deleted; the list of what can be installed stays, so nothing has to be
# fetched again before the next installation.
case "$manager" in
    apt) answer=$(timeout 300 apt-get clean 2>&1) ;;
    dnf) answer=$(timeout 300 dnf clean packages 2>&1) ;;
    yum) answer=$(timeout 300 yum clean packages 2>&1) ;;
esac
code=$?
if [ "$code" -ne 0 ]; then
    echo
    printf '%s\n' "$answer" | head -n 10
    echo
    if [ "$code" -eq 124 ]; then
        echo "Result: the package cache was not cleaned: $manager did not finish in 5 minutes (another package operation may be running)."
    else
        echo "Result: the package cache was not cleaned: $manager refused (exit code $code)."
    fi
    exit 1
fi

read -r files_after bytes_after <<EOF
$(cached)
EOF
free_after=$(free_kb)
printf '%-20s %s\n' "Left afterwards:" "$(files_text "$files_after"), $(megabytes "$bytes_after")"
if [ -n "$free_before" ] && [ -n "$free_after" ]; then
    printf '%-20s %s\n' "Free on that disk:" "$(gigabytes "$free_before") before, $(gigabytes "$free_after") now"
fi
echo
freed=$((bytes_before - bytes_after))
[ "$freed" -lt 0 ] && freed=0
if [ "$files_before" -eq 0 ]; then
    echo "Result: there were no downloaded packages in $cache to delete."
else
    echo "Result: deleted $((files_before - files_after)) downloaded package files and freed $(megabytes "$freed"); no package was uninstalled."
fi
exit 0
