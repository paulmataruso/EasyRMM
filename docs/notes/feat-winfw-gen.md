# feat/winfw-gen (FW0): Windows firewall scripts built by gen.sh

## What changed
- `server/internal/winmod/firewall/gen.sh` (new, `--check` supported) builds `scripts/*.ps1` and `pins.go` from `src/`.
- `src/head.txt` (shared first 14 lines), `src/lib.txt` (helper functions, sections start with `#@@ name`),
  `src/uses.txt` (which sections each script carries), `src/<action>.body` (the seven scripts' own code).
- Plain concatenation: head, then the listed sections, then the body. The hostrun `prefix.py` is not used yet.
- New test `TestGenCheck` runs `gen.sh --check`.

## Behaviour
- Unchanged. The generated scripts are byte-identical to the old ones, so `pins.go` is unchanged too.

## Proven
- `gen.sh --check`, `go test ./internal/winmod/...` (AST and `$env:` lints, agent-guard tests included).
- PowerShell checks: Windows CI dispatched on the branch (backend-tests.yml).

## For the Hyper-V W3 builder
- Script line numbers did not move. Source lines in `src/lib.txt`: Get-AgentPrograms 1, Get-AgentPeers 24,
  Test-Reach 39, Set-GuardRule 53, Get-JoinedValue 59, ConvertTo-RuleDto 64, Get-AgentPeers.rule_update 88,
  Test-PortListHas 104, Test-AddressListHas 119, ConvertTo-RuleDto.rules 154.

## Found, not changed
- `Get-AgentPeers` (profile_set vs rule_update) and `ConvertTo-RuleDto` (rule_get vs rules) differ today, so they are
  separate sections. FW1 may merge them.

## Not done
- `prefix.py` / hostrun include (HR not merged yet). No migrations.
