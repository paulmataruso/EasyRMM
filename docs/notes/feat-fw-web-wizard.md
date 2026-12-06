# feat/fw-web-wizard (FW4b): console side of the firewall policy wizard

## Built
* `web/src/components/firewall/wizard/`: `FirewallPolicyWizard` (Dialog; steps Policy, Services, Networks, Existing rules,
  Review), `policy.ts` (form, spec, problems, words for every refusal), tests.
* `web/src/api/fwPolicy.ts`: ports, state, preview, apply, undo and `/me/address` hooks.
* "Policy wizard" button on both device firewall pages (Linux backend card, Windows rules card), shown with `device.harden`.
* **Host ports:** FW3S gets them from `Backend.Ports` (the module's last read). New read route
  `GET /api/v1/devices/{id}/firewall/policy/ports` (`device.view`) answers `{ssh:[],rdp:[]}`; empty means not reported.
  `fwpolicy.Service.Ports`, route, tests.
* `LibraryPicker` now takes `ports.rdp` as a list, and never falls back to 22 or 3389: SSH and Remote Desktop are
  disabled ("port not reported yet") until the computer has reported. Both Add-rule dialogs pass the real ports.
* Flow: Networks step "Preview" and Existing rules step "Preview" each send a preview (new opId), then the console polls
  `GET .../firewall/policy` for the `previewed` change of that opId. Existing allows (turn off, never delete),
  unparsed-rule and virtual-network acknowledgements come from that preview; Review previews again with them.
  Apply: typed name; step-up is the API client's global handler; then `RevertBanner` inside the dialog and on the page.
* Blockers shown and the Apply button held: preview refusals, uncovered sessions, unread rules, virtual networks off
  without acknowledgement, a stale spec sha.

## Preview fields the console reads (from the plan; FW3L/FW3W must send them)
`changes[]` (strings), `willBlock[]` (strings), `existingAllows[] {id,text,offered,why}`, `unparsed[] {id,text}`,
`bridges[]` (names or `{name}`), `sessions[] {protocol,port,from,covered}`, `listening[] {protocol,port}`,
`warnings[]`, `reloadDrops[]`, `refusals[] {code,message}`.

## Decided in review
* Pre-ticking from `listening` uses the latest earlier preview of the computer (the first preview happens after the
  services step). The access service (SSH, or Remote Desktop) is always ticked.
* The virtual-network acknowledgement is a ticked box naming the bridges (the plan said typed).
* Chips on the Networks step: the person's address (with the NAT note) and addresses of people signed in, from the last
  preview. Not offered: the computer's own networks and the EasyRMM server (no preview data yet).

## Proven
* vitest (wizard, firewall, device firewall pages), `tsc`, UI lint clean. Go unit tests for the route; the new
  integration test (`ports_integration_test.go`) was not run: no PostgreSQL available here.
* Not proven on a real machine: no module backends exist yet.
