# feat/rdgw-ci (G7): CI for the Remote Desktop gateway

Base: `feat/rdgw-edge` (G4b, on `feat/rdgw-base`), then `feat/rdgw-web` (G6) merged. G6's generated TypeScript fix (`relayKind`,
`SessionKind` declared once) is taken as it is; `internal/hvaccess/gen.sh --check` is clean. One conflict in the merge: G6 still
carried G2's old `tunable.get/set` helpers in `front.go`, which the edge branch had deleted on purpose; the deletion stays.

## What was added (for the changelog)
* **End to end with a real client.** `server/internal/hyperv/relay/rdgw_freerdp_integration_test.go`, run by
  `scripts/e2e/rdgw-e2e.sh` and the workflow `rdgw-e2e.yml`.
  * The server is the real one: the relay service on PostgreSQL, the gateway's edge over TLS, the broker, the file builder.
  * The agent is in the test process: the real `hvrelay.Manager` (device RDP natives and console relay), fed the jobs the server
    starts, dialling the server's agent stream, with `DialTarget` pointed at an **xrdp container**.
  * FreeRDP 3 under Xvfb opens the generated, **signed** `.rdp` file. The edge's certificate comes from a test CA. FreeRDP has no
    CA store, so the test does the CA's part: it verifies the served leaf against the test CA for the gateway's name (and checks
    it is the certificate the file is signed with), and gives FreeRDP that leaf's SHA-256 fingerprint with `/cert:deny`.
  * Pass: the row is `open`; the screenshot (read from Xvfb's framebuffer, no extra tool) is not blank; more than 64 KiB each way
    (the row's counters); xrdp's own log shows the connection; the row closes as `client_closed`; audit rows are one open and one
    close; the same token again is refused.
  * **PCB.** `TestRdgwPCBBehindTheAgentGuard`: FreeRDP `/vmconnect:<id>` through the gateway to a stand-in for port 2179 behind the
    real agent guard. The session's own VM ID reaches the stand-in whole (the row stays `open`, ends `client_closed`); another ID
    closes the row as `pcb_mismatch` and not one byte reaches the stand-in.
* **Misuse through the real edge** (`rdgw_ci_integration_test.go`, `TestRdgwMisuseThroughTheEdge`): unknown, malformed, expired,
  used, ended, disabled user, revoked sign-in, capability gone, device moved and a switch off, each from a client address of its
  own, played with a captured mstsc client. None opens a tunnel; the audit and the row keep the reason; the client sees only three
  answers: unreadable token (refused at the create), target gone, and one "not allowed" answer for everything about the token and
  the person (so the answer is no oracle for guessing).
* **Secrets** (`TestRdgwSecretsNeverLeak`): after a whole session through the edge and a console with a temporary account, the
  gateway token, the console's token and the account's password are searched for in the server log and in **every row of every
  table**; in the text of the errors (`%v`, `%+v`, `%#v`); in every verb and JSON form of `hvaccess.Secret`; and in a recovered
  panic. The HTTP answer to a probe does not echo the token.
* **Web** (`web/src/pages/devices/remoteApp/oneEntry.test.tsx`): the registry (`allowedKinds`) lists the "Remote Desktop" entry
  once, for exactly the Windows devices that may open a remote desktop, over all platform and capability combinations; the name is
  unique; the device page's button and Quick connect each show it once and open the same dialog; a Linux computer has none.
* **Fuzz.** `.github/workflows/rdgw-fuzz.yml`: the four targets (`FuzzReadPacket`, `FuzzTokenFromCookie`, `FuzzMachine`,
  `FuzzSession`), nightly 20 minutes each, 5 minutes on a change to the gateway, any time by hand; a failing input is uploaded.
* **Pinning.** The xrdp image (`scottyhardy/docker-remote-desktop`) is pinned by digest in the new script, the new workflow and
  `scripts/e2e/hyperv-console.sh` (it was `:latest`). `POSTGRES_IMAGE` in the Makefile gets the digest the compose file already uses.
  Every other image in the Makefile, the compose file and the workflows was already pinned.

## Where each row of sections 12.1, 12.2 and 13 is covered
Names are tests in `server/internal/hyperv/relay` (integration tag) unless another package is named. Nothing below was duplicated;
the rows marked **G7** are the additions above.

### 12.2 Token misuse
| Row | Covered by |
|---|---|
| unknown | `TestNativeTokenMisuse`; at the edge `TestEdgeEndToEndRefusals`, **G7** `TestRdgwMisuseThroughTheEdge` |
| malformed (length, alphabet, UTF-16, NUL) | `TestNativeTokenMisuse`; `rdgw.TestMalformedTokensNeverReachTheBroker`, `TestTokenFromCookie`, `FuzzTokenFromCookie` |
| expired | `TestNativeTokenMisuse`, `TestNativeRedemptionWindow` (119 s / 121 s); **G7** at the edge |
| used | `TestNativeSingleUse`, `TestEdgeEndToEndDeviceRDP`; **G7** at the edge |
| two tunnels, one token, at once | `TestNativeSingleUse` (8 at once, one wins); `rdgw.TestTwoTunnelsWithOneTokenAtOnce` |
| a second tunnel create after use | `rdgw.TestSecondTunnelCreateAfterUseIsRefused` |
| a token after its session ended | `TestNativeTokenMisuse`; **G7** at the edge |
| revoked web session; disabled user | `TestNativeRedeemRefusals`; **G7** at the edge |
| rights removed between download and use | `TestNativeRedeemRefusals` (two cases) |
| rights removed mid-session, within 5 minutes | `TestRightsAreRecheckedEveryFiveMinutes`, `TestRightsOnALinkedGuest` |
| the device moved; a linked guest moved | `TestNativeRedeemRefusals`; `TestMovedGuestEndsLinkedSessions` |
| capability gone; `native_enabled` off; `rdgw.enabled` off | `TestNativeRedeemRefusals`; `TestNativeSwitchesRefuse`; `TestFeatureOffEndsNativeSessions` |
| a different address key, when the organization asks | `TestNativeSameAddress` |
| unarmed; unlisted key while armed for same-address rows | `TestNativeArming`; `rdgw.TestUnarmedIsA404WithNoUpgrade`, `TestArmedForOtherKeysOnlyIsA404`; `TestEdgeEndToEndRefusals` |
| a tunnel create without the PAA flag | `rdgw.TestTunnelCreateWithoutPAAFlag`, `TestHandshakeWithoutPAAOrWithAnotherVersion` |
| packets out of order; a second tunnel; a second channel | `rdgw.TestOutOfOrderPackets`, `TestSecondChannelIsRefused`, `TestMachineTransitionMatrix` |
| names and port differing from the file; the agent is told the token's target | `rdgw.TestChannelNamesAndPortAreRecordedNotUsed`; `TestNativeAttachDevice` |
| lockout of a guessing client | `TestEdgeEndToEndRefusals`; `rdgw.TestLockoutAtTheEdge`, `TestLimiter*` |

### 12.1 Permissions
| Row | Covered by |
|---|---|
| Technician: device RDP works, console refused (403, audited) | `TestNativePermissionMatrix` |
| Hyper-V module off: device RDP works, console and guest 404 | `TestNativePermissionMatrix` |
| MeshCentral disabled: works | by construction: the relay service has no handle on MeshCentral, so every case of `TestNativePermissionMatrix` runs without it (stated in that test) |
| Organization outside the dev scope: 404 | `TestNativePermissionMatrix` (device and console) |
| another organization's or a made-up device: 404; no web session; another person's session: refused | `TestNativePermissionMatrix` |
| step-up on the download; no sign-in; API key | `rdgwapi.TestDownload`, `TestDownloadRefusals`, `TestEveryRouteNeedsASignIn` |
| tunnel open and every 5 minutes re-check | `TestNativeAttachRechecksRights`, `TestRightsAreRecheckedEveryFiveMinutes` |
| End: owner or manager | `TestNativeListAndEnd`, `TestNativeEndsAsToday` |

### 13 End paths (fake clock)
| Row | Covered by |
|---|---|
| pending row reaped (45 s browser; token life + 30 s native) | `TestNativePendingRowSurvivesTheBrowserReaper` |
| redemption at 119 s works, 121 s refused | `TestNativeRedemptionWindow` |
| agent stream token valid 45 s from the channel create | `TestNativeChannelCreateAndAgentToken`, `TestNativeAgentTokenExpires` |
| no guacd check; `relay_open` at the channel create; the gateway's pipe as front | `TestNativeChannelCreateAndAgentToken` |
| idle not checked; kind checks; web session | `TestNativeVerdicts`, `TestNativeDeviceRDP` |
| rights, every 5 minutes (both fronts) | `TestRightsAreRecheckedEveryFiveMinutes` |
| feature off, within 30 s | `TestFeatureOffEndsNativeSessions` |
| client vanished; client not reading | `TestNativeClientEnds`; `rdgw.TestClientLostAfterSilence`, `TestSlowClientIsCutByTheWriteDeadline` |
| host or device moved (and linked guests) | `TestMovedGuestEndsLinkedSessions` |
| server restart, agent lost, End, hard maximum | `TestNativeEndsAsToday`, `TestNativeJobFailures` |
| a real client's close ends `client_closed` | `TestEdgeEndToEndDeviceRDP`; **G7** `TestRdgwFreeRDPToXrdp` (with FreeRDP) |

Other 14.3 lines already covered by earlier packages: mstsc replay (`rdgw.TestReplayCaptures`, `TestEdgeEndToEnd*`), codec and fuzz
seeds (`codec_test.go`), files and signing (`native_file_test.go`, `rdpsign`), the Windows reads (`agent/hvrelay` rdp tests).

## Proven where
* Local, on the dev host: the two FreeRDP tests, the misuse and secrets tests (Docker: one named PostgreSQL and one named xrdp
  container, both removed). See the report of the package for the CI run.
* Never against a real `mstsc`, a Windows host or a Hyper-V host (G8).

## Not done, and risks
* FreeRDP is not mstsc: it sends no ALPN and has no "RD Gateway" prompts; the spike's mstsc captures cover that side.
* `freerdp3-x11` comes from Ubuntu's archive on the runner; if a runner image drops it, the job fails at its "Show the client" step.
* The `.rdp` file is written byte for byte as the API returns it; when G4b's UTF-16LE change lands, the test writes those bytes
  (`rdpFileBytes`).
