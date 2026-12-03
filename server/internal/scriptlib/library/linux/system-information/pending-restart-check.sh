#!/usr/bin/env bash
# Says whether the computer waits for a restart after updates, and why.
#
# EasyRMM built-in script linux.system.pending-restart-check. Read-only.
# Exit code 0: no restart is needed, or nothing here can tell. Exit code 1: a restart is needed.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

if [ $# -gt 0 ]; then
    echo "Unknown argument: $1" >&2
    exit 2
fi

have() {
    command -v "$1" >/dev/null 2>&1
}

needed=0
asked=0
reasons=""
need() {
    needed=1
    reasons="${reasons:+$reasons; }$1"
}

# The kernels that are installed, oldest first. Debian and Ubuntu put them in /boot, the RHEL family also in
# /lib/modules. The RHEL family's rescue kernel is a copy and is left out.
installed_kernels() {
    local file version
    for file in /boot/vmlinuz-* /lib/modules/*/vmlinuz; do
        [ -e "$file" ] || continue
        case "$file" in
            /boot/vmlinuz-*) version=${file#/boot/vmlinuz-} ;;
            *) version=${file#/lib/modules/}; version=${version%/vmlinuz} ;;
        esac
        version=${version%.efi.signed}
        case "$version" in
            *rescue* | *.old | *.bak | *.dpkg-*) continue ;;
        esac
        printf '%s\n' "$version"
    done | sort -u -V
}

echo "== Package manager =="
if have dpkg-query; then
    # Debian and Ubuntu: a package that needs a restart leaves this file, and its name in the list beside it.
    asked=1
    if [ -e /var/run/reboot-required ]; then
        echo "Installed updates ask for a restart (/var/run/reboot-required is there)."
        if [ -s /var/run/reboot-required.pkgs ]; then
            echo "Packages that asked:"
            sort -u /var/run/reboot-required.pkgs | head -n 50 | sed 's/^/  /'
        fi
        need "installed updates ask for it"
    else
        echo "No package has asked for a restart (/var/run/reboot-required is not there)."
    fi
elif have rpm; then
    if have needs-restarting; then
        # RHEL family: needs-restarting compares when the core packages were installed with when the computer
        # started. Exit code 1 with a list of packages means a restart is needed. The packages are its indented
        # lines: "  * glibc" from dnf, "  kernel -> 3.10.0" from yum.
        answer=$(timeout 120 needs-restarting -r 2>&1)
        code=$?
        packages=$(printf '%s\n' "$answer" | sed -n 's/^[ *]\{1,\}\([A-Za-z0-9][^ ]*\).*$/\1/p')
        if [ "$code" -eq 0 ]; then
            asked=1
            echo "needs-restarting: no core package was updated since the computer started."
        elif [ "$code" -eq 1 ] && [ -n "$packages" ]; then
            asked=1
            echo "needs-restarting: core packages were updated since the computer started:"
            printf '%s\n' "$packages" | head -n 50 | sed 's/^/  /'
            need "core packages were updated since it started"
        else
            echo "needs-restarting could not tell (exit code $code):"
            printf '%s\n' "$answer" | head -n 5 | sed 's/^/  /'
        fi
    else
        echo "needs-restarting is not installed (package dnf-utils or yum-utils), so only the kernel is compared."
    fi
else
    echo "This computer has neither dpkg nor rpm, so only the kernel is compared."
fi
echo

echo "== Kernel =="
running=$(uname -r)
kernels=$(installed_kernels)
newest=$(printf '%s\n' "$kernels" | tail -n 1)
printf '%-18s %s\n' "Running:" "$running"
if [ -z "$newest" ]; then
    printf '%-18s %s\n' "Newest installed:" "none found (a container runs on its host's kernel)"
else
    asked=1
    printf '%-18s %s\n' "Newest installed:" "$newest"
    if [ "$newest" != "$running" ] && [ "$(printf '%s\n%s\n' "$running" "$newest" | sort -V | tail -n 1)" = "$newest" ]; then
        need "the running kernel $running is older than the installed $newest"
    fi
fi
echo

if [ "$needed" -eq 1 ]; then
    echo "Result: a restart is needed: $reasons."
    exit 1
fi
if [ "$asked" -eq 0 ]; then
    echo "Result: nothing here can tell whether a restart is needed (no package manager's answer, no installed kernel)."
    exit 0
fi
echo "Result: no restart is needed."
exit 0
