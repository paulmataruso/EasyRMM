#!/bin/sh
# Builds the agent MSIs (ADR-0056) with WiX 5.0.2 (dotnet build), x64 and ARM64. Runs where Windows Installer is: CI's
# windows-2025 runner, in Git Bash, with the .NET SDK. WiX validates (ICE); an ICE error fails the build.
#
#   scripts/release/build-msi.sh <version> <agents-dir> <out-dir>
#
# <agents-dir> holds easyrmm-agent-windows-{amd64,arm64}.exe (scripts/release/agents.sh, make build-agents).
# Writes <out-dir>/easyrmm-agent-<version>-{x64,arm64}.msi, each with a .sha256. The MSIs carry the agent byte for byte
# and are UNSIGNED: the release has no Authenticode certificate; operators sign their own (ADR-0056). The file name keeps
# the release's spelling of the version (v and easyrmm- prefixes dropped, 1.2.3-rc.1 stays); the MSI's own version is
# 1.2.3 (scripts/release/msi-version.sh).
set -eu

[ $# -eq 3 ] || { echo "usage: build-msi.sh <version> <agents-dir> <out-dir>" >&2; exit 2; }
root=$(cd "$(dirname "$0")/../.." && pwd)
agents=$(cd "$2" && pwd)
mkdir -p "$3"
out=$(cd "$3" && pwd)
name=${1#easyrmm-}
name=${name#v}
msiversion=$("$root/scripts/release/msi-version.sh" "$1")
winpath() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi; }

for pair in amd64:x64 arm64:arm64; do
  goarch=${pair%%:*} platform=${pair##*:}
  exe="$agents/easyrmm-agent-windows-$goarch.exe"
  [ -f "$exe" ] || { echo "missing $exe" >&2; exit 1; }
  msi="easyrmm-agent-$name-$platform.msi"
  work=$(mktemp -d)
  dotnet build "$(winpath "$root/packaging/msi/EasyRMM.Agent.wixproj")" -c Release --nologo -v:q \
    -p:ProductVersion="$msiversion" -p:AgentExe="$(winpath "$exe")" -p:InstallerPlatform="$platform" \
    -p:OutDir="$(winpath "$work")\\"
  built="$work/EasyRMMAgent.msi"
  [ -f "$built" ] || { echo "WiX built no $built" >&2; exit 1; }
  powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass \
    -File "$(winpath "$root/packaging/msi/check-msi.ps1")" -Msi "$(winpath "$built")" -Platform "$platform"
  rm -f "$out/$msi" "$out/$msi.sha256"
  cp "$built" "$out/$msi"
  rm -rf "$work"
  hash=$(sha256sum "$out/$msi" | cut -d' ' -f1)
  printf '%s  %s\n' "$hash" "$msi" > "$out/$msi.sha256"
  echo "$out/$msi"
done
