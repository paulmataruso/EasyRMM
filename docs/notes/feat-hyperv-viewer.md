# feat/hyperv-viewer (WP-A4)

Viewer for ADR-0104. Files: web/src/remote/guac/ (tunnel, viewer, close codes, type text), pages/devices/modules/hyperv/access/ConsoleSessionPage.tsx and viewerLink.ts, route /hyperv/sessions/:sessionId in App.tsx, openPathWindow in sessionWindow.ts, useFullscreen exported from RemoteSessionPage.tsx, guacamole-common-js 1.6.0 pinned.

## Assumptions for A2 and A5 to confirm
- Ticket query parameter is named `ticket`; the viewer opens the stream with `?ticket=`.
- A5 opens the window with `viewerPath(...)`: stream path, names and `endsAt` in the query, the ticket in the fragment (removed on load). The stream path must match /api/v1/hyperv/relay/{id}/stream.
- Reconnect (console only) POSTs `/hyperv/hosts/{device}/vms/{vmId}/sessions` with `{kind, size:{width,height}, dpi:96}`. Guest RDP cannot reconnect from the page (it holds no credential); it says to reopen from the VM menu.
- The 2-minute warning needs `endsAt` from the open answer; the contract has no frame for it.
- No clipboard channel in v1 (plan 4.4): Type text sends key events only.
- guacamole-common-js on npm is a repackaging (tophcodes) of the Apache library; the stock WebSocketTunnel hard-codes the subprotocol, so RelayTunnel replaces it.
