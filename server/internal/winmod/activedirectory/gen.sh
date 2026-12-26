#!/usr/bin/env bash
# Builds scripts/<action>.ps1 from src/: head + lib + guard and search (where the action needs them) + the action's body. The
# generated files are what the server embeds and pins; edit src/ and run this, which also rewrites the hashes in
# pins.go (review that diff: a changed pin is a changed script).
#
# The AST check follows a tainted value (anything made from $p) by variable name through the whole script, so a
# helper's local that shares a name with a body's variable would be flagged. lib.txt and guard.txt are therefore
# written with plain names and every variable in them gets an "fn_" prefix here ($p, $_ and $version are kept).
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
    { cat src/lib.txt
      case "$name" in account_check|status|ou_tree|ou_get|health_read|group_members|computer_list|lockout_policy_user|sites_read|trust_list|trust_verify|fsmo_*|sysvol_health|sysvol_resume) ;; *) echo; cat src/guard.txt ;; esac
      case "$name" in ou_get|ou_create|ou_rename|ou_move|ou_set|ou_delete) echo; cat src/ou.txt ;; esac
      case "$name" in computer_list) ;; computer_*) echo; cat src/computer.txt ;; esac
      case "$name" in lockout_policy_*) echo; cat src/lockout_policy.lib ;; esac
      case "$name" in fsmo_*) echo; cat src/fsmo.txt ;; esac
      case "$name" in gmsa_*) echo; cat src/gmsa.txt ;; esac
    } | prefix
    case "$name" in user_list|account_report) echo; cat src/search.txt ;; esac
    echo; cat "$body"; } > "scripts/$name.ps1"
done
{
  printf 'package activedirectory\n\n// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed\n// script is a changed line.\nvar pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials\n'
  for f in scripts/*.ps1; do printf '\t"%s": "%s",\n' "$(basename "$f" .ps1)" "$(sha256sum "$f" | cut -d' ' -f1)"; done
  printf '}\n\nfunc pin(name string) string { return pins[name] }\n'
} > pins.go
gofmt -w pins.go
