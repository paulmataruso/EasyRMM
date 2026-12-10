# ADR-0110: Packet capture and a Wireshark-style viewer

* Status: Built on `feat/pcap`; not released. Real-machine proofs (a Windows and a Linux computer, a deployment with the
  `pcapview` container) are listed in `docs/notes/feat-pcap.md`.
* Asked for by the owner (2026-12-10, item 7): capture on Windows and Linux from a device, the interface chosen, BPF,
  limits, efficient transfer, and "a Wireshark-style experience directly inside EasyRMM". The rest is decided in review.
* Builds on: ADR-0073 (native jobs), ADR-0055 (step-up), ADR-0063 (audited reads), ADR-0104 (a sealed container with no network).
* The number is the next free one on `main` (rc.35) when this was written; the integrator resolves a clash.

## Decisions

* **D1 No capture engine of our own.** The agent runs the system's tools: `tcpdump` on Linux (installed with apt or dnf when
  it is missing, the one dependency the agent installs) and `pktmon` on Windows (part of Windows 10 1809, Server 2019 and
  later; nothing is installed or redistributed). Npcap, WinPcap and Wireshark's `dumpcap` are not used: Npcap's licence does not
  allow redistribution inside a product without a paid licence, and a pure-Go capture needs cgo or our own BPF compiler.
* **D2 One capture is one native job.** `capture.run` captures, then uploads, and ends when the file is on the server;
  `capture.interfaces` lists the interfaces. The job's parameters are signed, so the limits are the server's, and the agent
  checks them again. A person stops a capture by marking it `stopping` on the server: the agent asks for its state every 3
  seconds while it captures (the same signed channel) and ends it, so no second job has to overtake the first.
* **D3 Limits.** Duration 5 seconds to 1 hour (default 5 minutes); size 1 MiB to 1 GiB (default 256 MiB); one capture at a
  time on a computer (a unique index); snap length full or 96 bytes ("headers only"); `nice -n 10` for tcpdump.
  tcpdump is stopped by the agent when its file reaches the limit. pktmon cannot be watched that way: its circular log
  preallocates, so a file size says nothing, and its multi-file mode makes files of its own. pktmon is therefore started in
  **circular** mode with `--file-size` as the limit: the newest packets within the limit are kept and the oldest are
  overwritten (the console says so). The server also refuses a file more than 64 MiB past its limit.
* **D4 Filters.** The form has host, port and protocol, which become a tcpdump BPF expression on Linux and pktmon filters
  on Windows (host: an IP or network only; ICMP adds ICMPv6). A raw BPF is Linux only and excludes the simple fields. The
  expression is a single argument after `--`, never a shell string.
* **D5 Upload.** After the capture the agent sends the file in chunks of 4 MiB, each gzip compressed, to
  `POST /api/agent/v1/captures/{id}/data?offset=N`, signed like every agent call. The server accepts a chunk only at the
  end of its file (409 otherwise); the agent asks `GET /api/agent/v1/captures/{id}` where the server stands and goes on from
  there, so a dropped connection or a restarted server costs one chunk. `POST .../done` carries the size and SHA-256, which the
  server computes again over the file before it calls the capture ready. A mismatch fails the capture.
* **D6 Viewer.** `sharkd`, Wireshark's JSON-RPC daemon, runs in the `pcapview` container: no network (`network_mode: none`),
  read-only root, no capabilities, no new privileges, the capture folder mounted read-only, 256 processes, 1 GiB. The server
  alone reaches it through a Unix socket in `<data>/pcapview-run`; sharkd forks a process for each connection, and the server
  keeps one connection for each open capture (at most 8, closed after 10 idle minutes). The browser never reaches sharkd,
  and cannot name a file: the server sends `load` with the path of a capture the person may read, and relays only `status`,
  `analyse`, `frames`, `frame`, `check`, `complete` and `follow`, with their parameters checked and bounded (`capture.Clean`).
  A relay of requests over the console's HTTP API (`POST /api/v1/captures/{id}/rpc`) is used instead of a WebSocket:
  every request is independent, so nothing is lost when a connection is.
* **D7 Viewer UI.** Wireshark's layout: a virtual packet list (only the rows in view are drawn; chunks of 200 are asked for as the
  list scrolls; any chunk can be asked for at once because sharkd filters before it skips), the protocol tree with the chosen
  field's bytes marked in the hex pane, a display filter bar that is checked as it is typed (`check`) and completes field names
  (`complete`), protocol chips from `analyse`, and Follow stream. No live packet view: pktmon writes a readable file only
  when stopped, so both systems behave the same.
* **D8 Authorization, audit, retention.** `capture.run` (start, stop, delete, read the interface list) and `capture.view`
  (open, download, list), both from Site Administrator up, at the computer's site. Starting, opening, downloading and deleting
  also need a step-up (the console asks for it, ADR-0055). Audit actions: `capture.start`, `capture.stop`, `capture.finished`,
  `capture.failed`, `capture.view`, `capture.download`, `capture.delete`, `capture.expire`, `capture.interfaces`. A capture is
  deleted with its file 7 days after it finishes (`EASYRMM_CAPTURE_RETENTION`, at least 1 hour); a failed one after a day;
  one whose job never finished is failed by an hourly sweep. Captures are not in the database's backups: they live in the
  data directory under `captures/`.
* **D9 Licence.** Wireshark is GPL-2.0-or-later. EasyRMM exchanges JSON with its `sharkd` process over a socket and links
  or copies nothing of it. `THIRD_PARTY_NOTICES.md` lists it and says where its source is (Debian's archive, `apt-get source
  wireshark`). This is the author's reading, not legal advice.

## Checked against the primary sources

* `pktmon start`, `stop`, `list`, `filter add` and `etl2pcap` against Microsoft Learn (updated 2026-02) and on Windows Server
  2025: file size is in megabytes; circular is the default; `pktmon list` prints `Id`, MAC and name for the adapters, and
  `--json` the whole tree; `etl2pcap <etl> --out <file>` writes pcapng and prints `Packets total:`; a second `start` is refused
  ("Packet Monitor is already started"), so the agent refuses when one runs; `status` says "Packet Monitor is not running."
* sharkd against Wireshark's `sharkd.c` and `sharkd_daemon.c`: `unix:` sockets, a fork for each connection; newline-delimited
  JSON-RPC 2.0; and by running 4.0.17 (the Debian 12 package in the image) and 4.6.4: `status` has `columns` only from newer
  builds, so the viewer falls back to the default seven columns; errors come as `{"error":{"code":-5001,"message":...}}`;
  4.0 and 4.4 detach from the terminal, 4.6 has `--foreground`, which the container's entrypoint handles for both.

## Not built

* A BPF applied after the upload, to a Windows capture (`tcpdump -r`): display filters cover it.
* The image's release: the release workflow does not yet build, scan and push `easyrmm-pcapview` or pin it in the bundle
  (see the notes). The CI job `Packet viewer image` builds and runs it.
