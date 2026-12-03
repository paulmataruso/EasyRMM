#!/usr/bin/env bash
# Lists the containers of Docker and Podman with their state, marks those restarting in a loop, and shows the images and the disk space they use.
#
# EasyRMM built-in script linux.software.containers. Read-only.
# Exit code 0: the containers were listed, or neither Docker nor Podman is installed.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

if [ $# -gt 0 ]; then
    echo "Unknown argument: $1" >&2
    exit 2
fi

max_containers=200
max_images=30
now=$(date +%s)
summary=""

# Prints rows whose fields are separated by | as a table with aligned columns.
print_table() {
    awk -F '|' '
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

# Reports one engine: $1 is the program (docker or podman), $2 its name.
report() {
    local engine="$1" title="$2" version listing details rows total running looping images image_count usage
    local -a ids=()
    # The engine has to answer; Docker's is a service that can be stopped.
    if ! timeout 30 "$engine" ps -q >/dev/null 2>&1; then
        echo "== $title =="
        echo "Installed, but it does not answer: its service is not running, so no container of it runs either."
        echo
        summary="${summary:+$summary; }$title is installed but its service is not running"
        return 0
    fi
    version=$(timeout 30 "$engine" version --format '{{.Server.Version}}' 2>/dev/null) || version=""
    [ -n "$version" ] || version=$(timeout 30 "$engine" version --format '{{.Client.Version}}' 2>/dev/null) || version=""
    echo "== $title $version =="

    # "Status" says the state and since when: "Up 5 days", "Exited (0) 2 hours ago", "Restarting (1) 5 seconds ago".
    listing=$(timeout 60 "$engine" ps -a --format '{{.ID}}|{{.Names}}|{{.Image}}|{{.Status}}|{{.Ports}}' 2>/dev/null)
    total=$(printf '%s\n' "$listing" | grep -c .)
    running=$(printf '%s\n' "$listing" | awk -F '|' '$4 ~ /^Up/' | wc -l)
    looping=0
    if [ "$total" -eq 0 ]; then
        echo "No container."
    else
        # A container restarts in a loop when it is restarting right now, or when its restart policy has started it
        # three times or more and the last start was under ten minutes ago.
        mapfile -t ids < <(printf '%s\n' "$listing" | head -n "$max_containers" | cut -d '|' -f 1)
        details=$(timeout 60 "$engine" inspect --format '{{.Id}}|{{.RestartCount}}|{{.State.Restarting}}|{{.State.StartedAt}}' "${ids[@]}" 2>/dev/null)
        rows=$(printf '%s\n' "$listing" | head -n "$max_containers" | while IFS='|' read -r id name image status ports; do
            note=""
            loop_now="no"
            case "$status" in
                Restarting*) loop_now="yes" ;;
            esac
            detail=$(printf '%s\n' "$details" | grep "^$id" | head -n 1)
            restarts=$(printf '%s\n' "$detail" | cut -d '|' -f 2)
            restarting=$(printf '%s\n' "$detail" | cut -d '|' -f 3)
            started=$(printf '%s\n' "$detail" | cut -d '|' -f 4 | awk '{ print $1, $2, $3 }')
            case "$restarts" in
                '' | *[!0-9]*) restarts=0 ;;
            esac
            started_at=$(date -d "$started" +%s 2>/dev/null) || started_at=0
            if [ "$restarting" = "true" ] || [ "$loop_now" = "yes" ]; then
                note="RESTARTING IN A LOOP (restarted $restarts times)"
            elif [ "$restarts" -ge 3 ] && [ "$started_at" -gt 0 ] && [ $((now - started_at)) -lt 600 ]; then
                note="RESTARTING IN A LOOP (restarted $restarts times, the last start $((now - started_at))s ago)"
            elif [ "$restarts" -gt 0 ]; then
                note="restarted $restarts times by its restart policy"
            fi
            printf '%s|%s|%s|%s|%s\n' "$name" "$image" "$status" "${ports:--}" "$note"
        done)
        looping=$(printf '%s\n' "$rows" | grep -c 'RESTARTING IN A LOOP')
        echo "Containers: $total ($running running)"
        printf 'Name|Image|State and since|Ports|Note\n%s\n' "$rows" | print_table
        [ "$total" -le "$max_containers" ] || echo "... and $((total - max_containers)) more containers that are not listed."
    fi
    echo

    images=$(timeout 60 "$engine" images --format '{{.Repository}}:{{.Tag}}|{{.ID}}|{{.Size}}|{{.CreatedSince}}' 2>/dev/null)
    image_count=$(printf '%s\n' "$images" | grep -c .)
    if [ "$image_count" -eq 0 ]; then
        echo "No image."
    else
        echo "Images: $image_count"
        printf 'Image|ID|Size|Made\n%s\n' "$(printf '%s\n' "$images" | head -n "$max_images")" | print_table
        [ "$image_count" -le "$max_images" ] || echo "... and $((image_count - max_images)) more images that are not listed."
    fi
    echo

    # The engine's own account of the disk space: what images, containers and volumes take, and what could be freed.
    usage=$(timeout 120 "$engine" system df 2>/dev/null)
    if [ -n "$usage" ]; then
        echo "Disk space (reclaimable is what removing everything unused would free):"
        printf '%s\n' "$usage" | sed 's/[[:space:]]*$//; s/^/    /'
        echo
    fi

    if [ "$looping" -gt 0 ]; then
        summary="${summary:+$summary; }$title has containers: $total (running: $running, RESTARTING IN A LOOP: $looping) and images: $image_count"
    else
        summary="${summary:+$summary; }$title has containers: $total (running: $running, restarting in a loop: none) and images: $image_count"
    fi
}

found="no"
if command -v docker >/dev/null 2>&1; then
    found="yes"
    report docker "Docker"
fi
if command -v podman >/dev/null 2>&1; then
    found="yes"
    report podman "Podman"
    echo "Podman containers that users run under their own account (rootless) are theirs alone and are not listed here."
    echo
fi

if [ "$found" = "no" ]; then
    if command -v dockerd >/dev/null 2>&1; then
        echo "Result: Docker's service (dockerd) is installed, but not its command (docker), so its containers cannot be listed."
        exit 0
    fi
    echo "Result: neither Docker nor Podman is installed on this computer."
    exit 0
fi
echo "Result: $summary."
exit 0
