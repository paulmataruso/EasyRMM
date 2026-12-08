# feat/rdgw-edge (G4b): the edge, the file and its signature

Base: rc.34 (`origin/main`) with `feat/rdgw-server` (G4a, which holds G0 and G2), `feat/rdgw-protocol` (G3) and `feat/rdgw-agent`
(G5) merged in that order. The merge commit is also pushed as `feat/rdgw-base` for the CI package.

## Merge decisions (for whoever reads the history)
* `hyperv/relay`: main (rc.34) and G2 both made the timing variables atomic, with two types named `tunable` (`Get/Set` in main,
  `get/set` in G2). Main's stays; G2's was deleted and its call sites renamed. G4a's fix that the agent-lost check counts real
  time (`time.Now`, not the service clock a test moves) was kept over main's `s.now()`.
* `internal/hvaccess/contract.json`: both sets of refusal codes kept (A8/SSH ones and the gateway ones); `gen.sh` rewrote the
  generated Go and TypeScript. G4a's table comment is kept and main's SSH cleanup types too.
* `agent/hvrelay` (G5 and the account frame of A8): `Config` has both `Accounts` and `RDP`; the natives map has both pairs; the
  capability list has both; the two `return` forms of `open` were joined (`res, devicePort, ref`).

## What changed (for the changelog)
* **The edge.** `rdgw.Gateway.Edge` is one case in `app.Handler`, in front of the host router (so before `RedirectFor`, the
  session and CSRF layers). On the console's primary name only: `/remoteDesktopGateway/` goes to the gateway; `/KdcProxy` and
  the RPC-over-HTTP paths get an empty 404 at once; everything else is the console's. Any other name, MeshCentral's included,
  is untouched. `RealIP`, `Recover`, `RequestContext` and the updater hold still apply (the address the gateway budgets is
  `httpapi.ClientIP`).
* **One name, no ALPN change (Gate H).** The edge keeps offering `h2,http/1.1`. `mstsc`'s gateway connection sends no ALPN and gets
  HTTP/1.1; the gateway refuses anything but HTTP/1.1. The side connection for `/KdcProxy` (TLS 1.3, ALPN `h2`, Kerberos-capable
  logons) reaches the edge as an ordinary h2 request and gets a bodyless 404; `mstsc` ignores it (spike M-2) and uses NTLM. A test
  covers both over one TLS listener (`TestEdgeOneNameServesTheTunnelAndTheKdcProxyProbe`). No Kerberos proxy is built.
* **Arming and limits.** `relay.Service.NewGateway` builds `rdgw.New` on the broker: `Armed`, `Redeem` (the relay's types adapted to
  `rdgw.Denied`, `Session`, `Conn`), the contract's limits, the lockout audit (`rdgw.lockout`) and the saturation notice (platform
  notice `rdgw_saturated`). The gateway's `Observer.UnknownTokens` is deliberately empty: the broker already writes the
  `rdgw.unknown_token` row, so there is exactly one. The relay package imports `rdgw` for this (not the other way round).
* **The gateway name.** `nativeGateway` (app) reads the recorded console origin and returns the host (and `:port` when not 443);
  addresses give `ip_only`; in `internal` TLS mode only a name added with Let's Encrypt counts as trusted, otherwise
  `gateway_name_missing`. G4a's version passed the whole origin as `gatewayhostname`; that was a bug, fixed here.
* **The file builder** (`relay/native_file.go`) is one builder, `NewFileBuilder`, for a computer's remote desktop, a VM's guest
  remote desktop and a VM's console. It adds `alternate full address` (equal to the label) and the signature. Goldens for the
  three kinds are in `relay/testdata/golden`; `UPDATE_GOLDEN=1` rewrites them. Tests cover colliding names across organizations,
  hostile names, refused values and the one-builder line order.
* **Signing** (`server/internal/rdpsign`, new, floor 90). A hand-built detached CMS (RFC 5652): SHA-256, no signed attributes,
  signer named by issuer and serial, the leaf and intermediates in the file and never the root. ECDSA P-256 and RSA 2048 and up
  sign; any other key leaves the file unsigned. Tests verify with `openssl cms -verify` and in Go, compare the structure with
  the signature `mstsc` accepted in spike run M-5, and refuse hostile settings.
* **Which key and certificate (plan 7.2, D-G16).** The certificate the edge serves for the gateway's name at that moment: the
  edge hands the app its certificate function (`edge.serving`), the signer asks it for the name, so renewals and moves follow
  with no step and no second certificate. No RSA signing certificate (ECDSA is accepted by `mstsc`). With TLS ended at a proxy
  the server has no key, so files are unsigned. The signed scope is exactly the set the spike proved (`Full Address`,
  `Alternate Full Address`, `PCB`, `Server Port`, `Negotiate Security Layer`, `GatewayHostname`, `GatewayUsageMethod`,
  `GatewayProfileUsageMethod`, `GatewayCredentialsSource`), `PCB` inside it (a signed file with PCB outside is "corrupted").
  The token and the account stay outside it. Every file has `authentication level:i:0` (single use is safe only with it).
* `docs/operations/remote-desktop-app.md` updated: the name, why one name works, the signature, abuse limits, proxy offload.

## Proven where
* Local: unit tests; `go test -tags integration` on a real PostgreSQL for `hyperv/relay`, including **the end to end test**: a Go
  client replays the spike's M-1 (computer) and M-3 (console) captures with a fresh token spliced in, over a real HTTP server whose
  handler is the edge case, through the real broker and native front, to a fake agent on the agent stream. Bytes match both ways,
  the close is answered, the session closes as `client_closed`, the audit rows are written, a spent token is refused, a wrong
  token is refused and audited once, and ten failed redemptions lock the address out with one audit row.
* Nothing was run against a real `mstsc`, agent or Windows host by this package.

## Not done, and risks
* **File encoding (changed after review).** The file is UTF-16LE with a byte order mark, signed or not, exactly the form of the
  spike's signed files (run M-5). `NativeResult.RDPFile` is now bytes: it is base64 in the JSON `rdpFile` field, with
  `fileContentType: "application/x-rdp"`; the console must decode it and save the bytes as they are (G6). `.gitattributes` marks
  `*.rdp` binary so the goldens keep their line ends. Golden tests check the BOM, the encoding, no NUL character, and that
  `PCB`, `Server Port` and `Negotiate Security Layer` are in the signed scope of a console file.
* **Signer certificate (G8 rows).** We sign with the certificate the edge serves, as Microsoft's own RDS signs with the server's
  SSL certificate. The spike's signer had the codeSigning EKU. A serverAuth-only signer and a Let's Encrypt chain are not
  proven. Per the spike a bad signature degrades to "Unknown publisher", not a refusal; the one refusal is `pcb` outside the scope.
* Other names for the same console (an old name after a move) do not serve the gateway; old files stop working after a move.
* A console on a non-443 port is supported in the file (`host:port`) but untested with `mstsc`.
