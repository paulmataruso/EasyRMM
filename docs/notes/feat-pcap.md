# feat/pcap: packet capture (owner batch 2026-12-10, item 7)

Branch `feat/pcap` from `origin/main` (rc.35, 44d8ed2d). Spec: `lp/research/pcap.md`, work packages C1 to C5. Design:
[ADR-0107](../architecture/adr/0107-packet-capture.md) (the next free number on main when written; the integrator resolves a clash).
Operations: [packet-capture.md](../operations/packet-capture.md).

## What is built

| WP | Where |
|---|---|
| C1 agent | `agent/capture/` (tcpdump runner, pktmon runner, limits, interface list, chunk uploader), `agent/client/capture.go`, `agent/cmd/easyrmm-agent/capture.go`, `internal/agentproto/capture*.go`, capability `capture.v1` in both `Accepts()` lists |
| C2 server | `server/internal/capture/` (service, agent side, retention sweep), `server/internal/httpapi/captureapi/`, `server/internal/httpapi/agentapi/capture.go`, migration `99200_packet_capture.sql`, permissions `capture.run` and `capture.view`, `EASYRMM_CAPTURE_RETENTION` |
| C3 viewer | `docker/pcapview/` (Debian 12 `wireshark-common`, base pinned by digest), the `pcapview` Compose service, `server/internal/capture/viewer.go`, `THIRD_PARTY_NOTICES.md`, CI job `Packet viewer image` + `scripts/ci/pcapview-check.sh` |
| C4 web | `web/src/pages/devices/DeviceCapture.tsx`, `web/src/pages/devices/capture/*`, the tab in `DeviceDetailPage.tsx`, `web/e2e/device-capture.spec.ts` |
| C5 docs | this file, the ADR, `docs/operations/packet-capture.md`, `docs/security/rbac.md`, CHANGELOG |

## Facts the research marked "verify", checked

* **pktmon** (Microsoft Learn `pktmon-start`, `pktmon-etl2pcap`, `pktmon-list`, and run on HV2, Windows Server 2025, in
  `C:\Windows\Temp\EasyRMM-pcap-<random>`, removed afterwards): `--file-size` is **megabytes**, not bytes; the default mode is
  circular; multi-file mode names files `<name>%d.etl` and preallocates (an 80 MiB file for a 10 MB limit), so a file's size cannot be
  watched; circular does not preallocate. `etl2pcap <etl> --out <file>` writes **pcapng** (magic `0a 0d 0d 0a`) and prints
  `Packets total: N`; it exists on 2025 and is documented for 1809 and later. A second `pktmon start` fails with "Packet Monitor is
  already started" (exit 5023); `pktmon status` idle prints "Packet Monitor is not running.". `pktmon filter add <name> -i <ip>
  -p <port> -t TCP|UDP|ICMP|ICMPv6`: all fields in one filter are ANDed, `-i`/`-p` match source or destination, `-i` takes CIDR.
  `pktmon list` prints a table of `Id`, MAC and name for the adapters.
* **sharkd** (Wireshark `sharkd.c`, `sharkd_daemon.c`, man page; run as 4.0.17 in the image, 4.4.19 and 4.6.4): newline-delimited
  JSON-RPC 2.0; `unix:` socket forks per connection; 4.0 and 4.4 detach (the entrypoint watches the process), 4.6 has `--foreground`.
  `status` lists columns only from newer versions (the viewer falls back to the seven defaults); `frames` filters before `skip`;
  `frame` returns `tree` (`l` label, `h` [offset, length], `f` filter, `n` children), `bytes` (base64) and `fol`; a bad display filter
  is `error.code -5001`; `follow` returns payloads in base64 with `s: 1` for the server's.
* tcpdump needs `-Z root` to write a file as root (it otherwise drops to `tcpdump`); SIGINT flushes it and it prints "N packets captured".
* CPU cost of tcpdump with a kernel filter (research: 1 to 3% of a core at 100 Mbit/s) was **not** measured; the agent runs it at `nice 10`.

## Departures from the spec

* **Stop is a server state, not a job.** The agent asks `GET /captures/{id}` every 3 seconds while it captures and ends when the
  server says `stopping` or `deleted`. Jobs named `capture.interfaces` and `capture.run` exist; there is no `capture.start` or
  `capture.stop` (a job to overtake a running job was not needed).
* **Chunks are 4 MiB**, not 1 MiB: the general per-device request limit is one a second, so a 1 GiB capture at 1 MiB a second would take 17 minutes.
* **pktmon's size limit keeps the newest packets** (circular log), not the first: its file cannot be watched (see above).
* **A JSON relay, not a WebSocket**: `POST /api/v1/captures/{id}/rpc`, one request each, from a fixed list; a viewer session is a
  server-side connection per capture (8 at most, 10 idle minutes).
* **The image is not yet in the release.** `compose` references `${EASYRMM_PCAPVIEW_IMAGE:-ghcr.io/paulmataruso/easyrmm-pcapview}:${EASYRMM_VERSION}`.
  `.github/workflows/release.yml`, `scripts/release/bundle.sh`, `manifest.sh` and `check-bundle.sh` must build, scan, push, sign and pin it
  by digest (as the server image is) before a release that carries this compose file; until then `docker compose up` on a host pulls an image
  that does not exist. This is the integrator's step. The `scripts/e2e/*` scripts that start every compose service need the image too.
* **No BPF after upload** for Windows captures (display filters cover it); `tcpdump` is not in the viewer image.
* ADR number 0107, migration `99200` (renumber); `jobs_kind_check` and `jobs_native_kind` are rewritten in the migration (as every native kind does), which
  other builders' migrations may also do: the integrator merges the lists.

## Tests

* Go: `agent/capture` (a stand-in tcpdump and pktmon run by the real code: size cap, duration, server stop, cancel, failure, busy,
  missing tool, resume, repeated failures, parameter checks), `agent/client`, `internal/agentproto`, `server/internal/capture`
  (integration: lifecycle, chunk offsets, hash mismatch, size limit, sweep, retention, permissions, audit, interface results; unit:
  request cleaning, sessions, limits, a **real sharkd** on a fixture of DNS and HTTP), `server/internal/app` (the whole API with the
  agent's own client and a real sharkd, audit records and step-up), `config` (compose environment and networks).
* Web: vitest (`captureText`, the tab, the form, the list, the viewer, filter checking, Follow), Playwright `device-capture.spec.ts` (run here
  after `console.spec.ts`: passed).
* The image: `scripts/ci/pcapview-check.sh` (built and run sealed as Compose runs it; passed here).

## What the real-machine proof must show

1. **Linux VM** (vCenter, apt-based and, if available, dnf-based): with tcpdump absent, start a capture and see the agent install it; with
   DNS, HTTP and TLS traffic generated on the VM, the capture reaches Ready; limits: a 16 MiB size limit ends it as "Reached its size
   limit" within a few MiB, a 5-second duration ends it; Stop works; the agent's CPU stays low (measure at 100 Mbit/s) and tcpdump runs niced.
2. **Windows 10 or Server 2019 and 2022/2025**: interface list shows the adapters; a capture with host, port and protocol filters yields only
   those packets; etl2pcap exists on 2019 (it is documented for 1809 and later; **not proven on 2019 or 1809 here**); a capture while someone
   else runs pktmon is refused and does not stop theirs; the filters are gone afterwards (`pktmon filter list`).
3. **The deployment**: upgrade a real host's bundle with the `pcapview` image; `docker compose ps` shows it running; the viewer opens a
   capture with its packet list, the protocol tree for DNS, HTTP and TLS, hex with marked fields, a display filter, Follow stream; compare the
   same file in Wireshark; the container has no network (`docker inspect`), a read-only root and the capture folder read-only.
4. **Transfer**: a 256 MiB capture over a link that is cut mid-upload resumes (the agent log shows the retry) and the SHA-256 matches.
5. **Controls**: Technician sees no tab; Site Administrator is asked for the step-up on start, open, download and delete; the audit log shows
   all of `capture.start` to `capture.delete`; a capture disappears after its retention (set `EASYRMM_CAPTURE_RETENTION=1h` to see it).
6. Compare packet counts and a TLS stream against Wireshark on the same file, and the Windows capture's ICMP and IPv6 filter behavior.
