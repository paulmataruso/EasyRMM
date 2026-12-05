# Fix: the DNS zone list failed with PropertyNotFoundException

## Cause
`dns.zone_list` (and `dns.zone_get`) turned each zone into a row with `[bool]$fx_z.IsSigned`, a direct
property read under `Set-StrictMode -Version Latest`. A stub zone, a conditional forwarder and a secondary
zone have no `IsSigned` property (they also lack `DynamicUpdate` and `AgingEnabled`; a secondary has no
`ReplicationScope`). The first such zone threw, and the catch turned the whole list into
"Listing the DNS zones failed: PropertyNotFoundException". The owner's domain controller ad-certserver
holds a stub zone (dothackinc.com, seen in the output of the "DNS zones and forwarders" library run), so
every list failed there. `zone_get` had the same read.

## Fix
- Every zone property except `ZoneName` and `ZoneType` is read through `Get-Prop` (absent = empty or false).
- Each zone is converted by `Convert-ZoneSafe`: if one zone still cannot be read, it is listed with its
  name and type and a `note` saying why; the rest of the list is unaffected.
- `note` is a new field of the zone result and of `DnsZone` in the web types; the zone table shows it
  beside the name.
- Pins for `zone_list` and `zone_get` updated. The module has no `gen.sh` (its scripts are written by hand).

## Proof
- Test DC 172.16.0.73 (easyrmm-test.lab): created a conditional forwarder (AD), stubs (AD and file), a
  secondary, primaries (AD and file) and reverse zones (IPv4 file and AD, IPv6 AD). The old `zone_list`
  failed with the exact message above; the new one listed all 15 zones with no notes. A probe showed
  `IsSigned` missing on the Forwarder, Stub and Secondary zones. `zone_get` on a stub zone works now too.
  The test zones and the staging folder (`C:\Windows\Temp\EasyRMM-dnsfix-*`) were removed.
- Fixtures from that run: `testdata/real/dns.zone_list.all_zone_kinds.txt` and `dns.zone_get.stub_zone.txt`;
  tests in `zones_test.go` (every kind, no direct property reads, note decoding).
- ad-certserver was only read through the API (nothing was sent to it). Its own failed run could not be
  retrieved (not in job-runs, not in agent logs); the cause rests on the probe above and the stub zone
  it holds.

## Not done
- Not re-run on ad-certserver: that needs this fix released and the owner to open the DNS tab.
- Web `tsc` and lint not run (no node_modules in this worktree); the web change is one optional field and a span.
- A conditional forwarder stored in a file cannot be made with the cmdlet, so it was not tested.
