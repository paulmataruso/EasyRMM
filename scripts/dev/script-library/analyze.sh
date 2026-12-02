#!/usr/bin/env bash
# Checks the built-in library's scripts without running them: PSScriptAnalyzer and the PowerShell parser for the
# Windows scripts (in a container, so that nothing needs installing), shellcheck for the Linux ones.
#
# usage: scripts/dev/script-library/analyze.sh [category-folder]
#   scripts/dev/script-library/analyze.sh            every script
#   scripts/dev/script-library/analyze.sh network    windows/network and linux/network
set -u

here=$(cd "$(dirname "$0")" && pwd)
library=$(cd "$here/../../../server/internal/scriptlib/library" && pwd)
only="${1:-}"
image=easyrmm-psa:local
status=0

if ! docker image inspect "$image" >/dev/null 2>&1; then
    echo "Building $image (PowerShell with PSScriptAnalyzer), once..."
    printf '%s\n' 'FROM mcr.microsoft.com/powershell:lts-ubuntu-22.04' \
        'SHELL ["pwsh", "-NoLogo", "-NoProfile", "-Command"]' \
        'RUN Set-PSRepository -Name PSGallery -InstallationPolicy Trusted; Install-Module -Name PSScriptAnalyzer -Scope AllUsers -Force' |
        docker build -q -t "$image" - >/dev/null || { echo "The image could not be built." >&2; exit 2; }
fi

windows="$library/windows${only:+/$only}"
if [ -d "$windows" ]; then
    docker run --rm --network none -v "$windows:/library:ro" -v "$here/analyze.ps1:/analyze.ps1:ro" "$image" \
        pwsh -NoLogo -NoProfile -File /analyze.ps1 -Path /library || status=1
fi

linux="$library/linux${only:+/$only}"
if [ -d "$linux" ]; then
    found=0
    while IFS= read -r -d '' file; do
        found=$((found + 1))
        shellcheck "$file" || status=1
    done < <(find "$linux" -name '*.sh' -print0 | sort -z)
    echo "$found Linux scripts checked with shellcheck."
fi
exit "$status"
