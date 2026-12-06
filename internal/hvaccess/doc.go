// Package hvaccess is the contract of Hyper-V access (ADR-0104): reaching a virtual machine through its host with the
// console, RDP through the host, and a one-click agent install. It holds the pieces the server's relay, the agent's
// relay and install code, and the console share, so that no two of them can disagree about a frame, a close code, a job
// parameter, a table column or a refusal.
//
// Almost all of it is generated from contract.json by gen.sh (contract_gen.go here; contract.gen.ts and refusals.ts in
// web/src/pages/devices/modules/hyperv/access). Edit the JSON and run gen.sh; "gen.sh --check" fails when a copy is
// stale. What is written by hand lives beside it: Secret, the pre-connection parser, and the lookups.
//
// The package is the contract's reference and its own tests use it now; the packages that build the feature
// (server/internal/hyperv/relay, agent/hvrelay, agent/hvssh, winmod/hyperv/access and install, agentinstall, the
// viewer) import it and keep no copy. Nothing here is parked for later: each type is read by a test.
package hvaccess
