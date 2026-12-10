# Packet capture

A device's **Packet capture** tab captures the traffic of a Linux or Windows computer with the tools the system has, uploads
the file to the server, and opens it in a viewer that looks and works like Wireshark. Design: [ADR-0110](../architecture/adr/0110-packet-capture.md).

## Who may, and what is recorded

| Permission | Allows | Role from |
|---|---|---|
| `capture.run` | start, stop and delete a capture; read the computer's interface list | Site Administrator |
| `capture.view` | list, open and download captures | Site Administrator |

Both are held at the computer's site. Starting, opening, downloading and deleting ask for the second factor (the step-up
dialog). The audit log records `capture.start`, `capture.stop`, `capture.finished`, `capture.failed`, `capture.view`,
`capture.download`, `capture.delete` and `capture.expire`. A capture can hold passwords and personal data: treat a downloaded
file as such.

## Capturing

1. Open the computer, then **Packet capture**. The console asks the agent for its interfaces the first time (a few seconds when
   it is online); **Refresh interfaces** asks again.
2. Choose the interface, how long (up to 1 hour) and how much (up to 1 GiB), and optionally a host, a port and a protocol.
   Linux can also take a raw capture filter (BPF). **Headers only** keeps 96 bytes of each packet.
3. **Start capture**, and confirm with your second factor. One capture runs at a time on a computer. **Stop** ends it early;
   the agent then sends what it has.
4. When the state is **Ready**: **Open** (the viewer), **Download** (a `.pcap` or `.pcapng` for Wireshark), **Delete**.

What the agent does:

* **Linux** runs `tcpdump -i <interface> -n -U -Z root -s <snap> -w <file> -- <filter>` at `nice 10`, and stops it with SIGINT when the
  time or size limit is reached. If `tcpdump` is missing, the agent installs it with `apt-get` or `dnf` first.
* **Windows** runs `pktmon` (built into Windows 10 1809, Server 2019 and later): `pktmon filter add`, `pktmon start --capture
  --comp <nics|id> --pkt-size <n> --file-size <MB> --log-mode circular`, `pktmon stop`, then `pktmon etl2pcap`. Its size limit
  keeps the **newest** packets within the limit. If someone already runs Packet Monitor on the computer, the capture is
  refused; the agent never stops another person's capture. The agent removes the filters it set.
* The agent keeps the capture in its state folder (`jobs/capture`), removes it when it is sent, and removes leftovers when the
  next capture starts. The upload is in 4 MiB gzip chunks and resumes where the server stopped.

## The viewer

* **Packet list**: No., Time, Source, Destination, Protocol, Length and Info, coloured by protocol; arrow keys, Page Up/Down,
  Home/End. It scrolls a capture of any length; rows load as they come into view.
* **Display filter**: Wireshark's own syntax (`ip.addr == 10.0.0.5 && tcp.port == 443`, `dns`, `http.request.method == "POST"`). It is
  checked as you type, and an expression that does not parse is not applied. Field names complete as you type. Protocol chips
  below the bar apply a protocol as the filter.
* **Packet details**: the protocol tree of the chosen packet (DNS, HTTP, TLS, TCP, and every other protocol Wireshark has).
  Choosing a field marks its bytes in **Packet bytes**, and **Use as filter** applies it.
* **Follow stream**: the conversation of a TCP, HTTP or TLS stream, the client's text in one colour and the server's in another.

The dissection is done by `sharkd` in the `pcapview` container, which has no network. Nothing a capture contains is sent
anywhere else.

## Keeping and removing

A capture is deleted with its file 7 days after it finishes, a failed one after a day. Set `EASYRMM_CAPTURE_RETENTION`
(for example `72h`, at least `1h`) in the server's environment to change it. A person may delete a capture at any time. Files
are in `<data directory>/captures/` and are not part of the database, so a database backup does not hold them.

## Deployment

`docker compose` runs one more service, `pcapview` (image `easyrmm-pcapview`): no network, a read-only root, no capability,
the `captures` folder read-only and a socket in `pcapview-run`. `setup.sh` makes both folders (the server makes them too, if they are missing); without them `docker compose up` stops, since
a bind mount whose folder is missing is refused. On an existing installation `setup.sh --upgrade` makes them. If it is not running, **Open** says "The packet viewer is not running." and everything
else, including **Download**, still works. `scripts/ci/pcapview-check.sh` builds the image and checks it the way Compose runs it.

## Troubleshooting

| What you see | Why, and what to do |
|---|---|
| "Packet Monitor is already running on this computer" | someone started `pktmon`; `pktmon stop` there, then start again |
| "tcpdump is not installed and could not be installed" | the computer has neither apt nor dnf, or no route to its package mirror; install tcpdump by hand |
| Failed: "no packets were captured" | the filter or interface matched no traffic during the time |
| "The viewer could not read the capture" | the file is damaged or not a capture; download it and try Wireshark |
| "Too many captures are open in the viewer" | eight are open; close one or wait 10 minutes |
