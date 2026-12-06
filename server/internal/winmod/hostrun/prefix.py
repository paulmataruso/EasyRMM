#!/usr/bin/env python3
# Reads PowerShell on standard input and writes it with every variable renamed to carry an "fn_" prefix, so a library function's local
# can never share a name with a script body's variable (the AST check follows a tainted value, anything made from $p, by variable name
# through the whole script). Every gen.sh of a module that includes a shared library runs its libraries through this file:
#
#   python3 -I ../hostrun/prefix.py < lib.txt
#
# $p, $_ and $version are kept, and so are PowerShell's own automatic and preference variables. A "$fn_LASTEXITCODE" would be a
# variable nobody sets. A splat (@name) is renamed the same way.
import re
import sys

KEEP = {
    "p", "_", "version", "true", "false", "null", "ErrorActionPreference", "LASTEXITCODE", "env", "PSScriptRoot", "args", "input",
    "Error", "Matches", "PSItem", "MyInvocation", "PSVersionTable", "HOME", "PID", "Host", "PWD", "PSBoundParameters", "this",
    "ExecutionContext", "StackTrace", "ProgressPreference", "WarningPreference", "VerbosePreference", "InformationPreference",
    "ConfirmPreference", "OFS", "IsWindows", "PSCmdlet", "foreach", "switch", "PSCommandPath", "ShellId", "NestedPromptLevel",
}


def rename(m):
    return m.group(0) if m.group(1) in KEEP else "$fn_" + m.group(1)


text = sys.stdin.read()
text = re.sub(r"@([A-Za-z_][A-Za-z0-9_]*)", lambda m: "@fn_" + m.group(1), text)
sys.stdout.write(re.sub(r"\$([A-Za-z_][A-Za-z0-9_]*)", rename, text))
