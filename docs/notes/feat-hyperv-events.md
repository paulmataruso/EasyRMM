# feat/hyperv-events (WP-E)

## Built
- Agent collector: channels `Microsoft-Windows-Hyper-V-VMMS-Admin` and `...-Worker-Admin`, source `windows.hyperv`,
  both optional (read only where present, rechecked every 10 minutes). Filter keeps warnings and worse, plus 18560 and 18590.
  `logconfig` grants the collector read access through `DefaultChannels`, so no change was needed there.
- `agentproto`: `windows.hyperv` is a built-in log source (tunable like the others).
- Preset `hyperv-vm-problems` "Hyper-V virtual machine problems": both channels, levels 1-3, last 7 days.
- Detection `hyperv_vm_crashed` (sticky, warning, off by default): source `windows.hyperv`, ID 18560 or 18590, provider
  `Microsoft-Windows-Hyper-V-Worker`. "Worker only" is enforced by the provider, because both channels share one source.
- Docs: `log-collection.md`, `log-detections.md`, `event-log-search.md` (preset row).

## Proven
- Unit tests: channels are Optional, filter, detection table (Worker yes, VMMS same ID no, other source no, off by default),
  preset channels and levels, source tuning parse.
- Read-only on EASYRMM-HV (S14): both channels exist and are enabled (VMMS-Admin 39 records, Worker-Admin 0). The Worker
  provider defines 18560 and 18590 in Worker-Admin, with the texts the plan quotes. No Worker event was available to
  capture, so the provider name on a real 18560 is taken from the provider's manifest, not from a live event.
- Not run: collection end to end on a real host.

## Decided in review
- Preset docs: the plan names `event-log-management.md`, but presets are documented in `event-log-search.md`; the line went there.
- The collector filter keeps warn and worse, not only the two IDs, so the preset and the Logs page show real host problems.

## Not done
- `web/src/pages/logs/LogsPage.tsx` (`SOURCES`) and `server/internal/jobs/logmeasure` (`sourceNames`) do not list
  `windows.hyperv` yet (not files of this package). The integrator should add the one string to each.
- The detection stays off until P-W proves it on a real host.
