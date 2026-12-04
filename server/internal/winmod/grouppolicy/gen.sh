#!/usr/bin/env bash
# Builds scripts/<action>.ps1 from src/: head + lib + the action's body. The generated files are what the server embeds
# and pins; edit src/ and run this, which also rewrites the hashes in pins.go (review that diff: a changed pin is a
# changed script).
#
# The AST check follows a tainted value (anything made from $p) by variable name through the whole script, so a
# helper's local that shares a name with a body's variable would be flagged. lib.txt is therefore written with plain
# names and every variable in it gets an "fn_" prefix here ($p, $_ and $version are kept).
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p scripts
prefix() {
  python3 -I -c '
import re, sys
# PowerShell'"'"'s automatic and preference variables are never renamed: $fn_LASTEXITCODE is a variable nobody sets.
keep = {"p", "_", "version", "true", "false", "null", "ErrorActionPreference", "LASTEXITCODE", "env", "PSScriptRoot", "args", "input", "Error", "Matches", "PSItem", "MyInvocation", "PSVersionTable", "HOME", "PID", "Host", "PWD", "PSBoundParameters", "this", "ExecutionContext", "StackTrace", "ProgressPreference", "WarningPreference", "VerbosePreference", "InformationPreference", "ConfirmPreference", "OFS", "IsWindows", "PSCmdlet", "foreach", "switch", "PSCommandPath", "ShellId", "NestedPromptLevel"}
def sub(m):
    return m.group(0) if m.group(1) in keep else "$fn_" + m.group(1)
sys.stdout.write(re.sub(r"\$([A-Za-z_][A-Za-z0-9_]*)", sub, re.sub(r"@([A-Za-z_][A-Za-z0-9_]*)", lambda m: "@fn_" + m.group(1), sys.stdin.read())))
'
}
for body in src/*.body; do
  name=$(basename "$body" .body)
  { cat src/head.txt
    prefix < src/lib.txt
    # The local policy editor's helpers (they name the computer's own policy files) are part of its scripts only.
    case "$name" in local_*) prefix < src/lib_local.txt ;; esac
    # Test-DomainJoined is shared by the local policy scripts and rsop_read, so it is its own small file.
    case "$name" in local_*|rsop_read) prefix < src/lib_domain.txt ;; esac
    # The registry-based local policy's helpers (the IGroupPolicyObject interop) are part of its one script only.
    case "$name" in local_policy_apply) prefix < src/lib_local_policy.txt ;; esac
    # The network policy helpers (QoS, name resolution policy, connection security rules, delegation) are part of those scripts only.
    case "$name" in qos_*|nrpt_*|ipsec_*|perm_*) prefix < src/lib_netpol.txt ;; esac
    # The AppLocker helpers (the policy as an XML document, read and written through the AppLocker cmdlets) are part of its scripts only.
    case "$name" in applocker_*) prefix < src/lib_applocker.txt ;; esac
    echo; cat "$body"; } > "scripts/$name.ps1"
done
{
  printf 'package grouppolicy\n\n// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed\n// script is a changed line.\nvar pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials\n'
  for f in scripts/*.ps1; do printf '\t"%s": "%s",\n' "$(basename "$f" .ps1)" "$(sha256sum "$f" | cut -d' ' -f1)"; done
  printf '}\n\nfunc pin(name string) string { return pins[name] }\n'
} > pins.go
gofmt -w pins.go
