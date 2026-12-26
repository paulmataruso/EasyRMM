# ADR-0142: Session wallpaper designs, a visual editor and a design per organization

* Status: Built; the real-machine proof is open.
* Asked for by the owner (2026-12-26): a module under Settings with a visual editor to change what the session
  wallpaper says, with images and wallpapers behind the text (branding), set per organization.
* Amends: ADR-0111 ("Not done: a field editor"). How the picture is applied, saved and restored (D2 to D7, D9) is
  unchanged; this decides only what is drawn and where it is designed.

## The document

A design is a versioned JSON document (`internal/wallpaperdesign`). An agent draws the built-in picture for a
`schemaVersion` it does not know.

```json
{
  "schemaVersion": 1,
  "background": {"color": "#1b1f2a", "image": "<sha256>", "fit": "fill", "overlay": {"color": "#000000", "opacity": 0.35}},
  "layers": [
    {"id": "logo", "type": "image", "anchor": "top-left", "x": 2, "y": 3, "image": "<sha256>", "width": 15, "opacity": 1},
    {"id": "details", "type": "text", "anchor": "top-right", "x": 2.5, "y": 4.4, "text": "Host\t{device.name}",
     "font": "mono", "size": 2.2, "maxWidth": 50, "color": "#f2f5fa", "labelColor": "#8aa4c8", "align": "left",
     "lineSpacing": 1.3, "shadow": false, "outline": false, "panel": {"color": "#10131a", "opacity": 0.88}}
  ]
}
```

* Layers are drawn in order, at most 20. `image` (background, overlay and panel aside) is the SHA-256 of an uploaded
  picture, so the document's own hash covers its pictures.
* `anchor` is one of the nine corners, edges and the center. `x` and `y` are percentages of the screen: inward from
  an anchored edge, or from the middle (right and down positive). A picture's `width` is a percentage of the width, a
  text's `size` of the height and its `maxWidth` of the width, so one design fits any resolution and shape.
* Fonts are `sans`, `sans-bold` and `mono`: the Go fonts (BSD, `golang.org/x/image/font/gofont`).
* Fields: `{device.name}`, `{device.ip}`, `{device.os}`, `{device.uptime}`, `{device.user}`, `{device.domain}`,
  `{device.serial}`, `{device.model}`, `{org.name}`, `{site.name}`, `{technician.name}`, `{date}`. A line whose fields
  are all empty is left out. A tab starts a second column, aligned across the layer's lines.

## Decisions

* **D1** Designs belong to the instance (the MSP). Listing and changing them, choosing the default, choosing an
  organization's design and its on/off switch all need `settings.manage`, checked by the API. An organization's
  administrators may be the client's own people, and design names tell of other clients, so `org.manage` alone gives
  only the name of the design their own organization uses and whether it is shown
  (`GET /api/v1/wallpaper/organizations/{id}`), read-only in the organization's Edit dialog. This changes ADR-0111 D8,
  where `org.manage` set the switch. Deleting a design puts its organizations back on the default.
* **D2** The built-in "EasyRMM default" is read-only and can be duplicated. An organization on it gets no design in
  the heartbeat answer, and the agent draws ADR-0111's picture exactly as before. Its document (for copies) lays the
  same facts out with the new fonts.
* **D3** Storage (migration 00239): `wallpaper_designs` (name, the exact document bytes, their SHA-256),
  `wallpaper_assets` (per design; bytes, content type, SHA-256, size), `wallpaper_settings` (the default) and
  `wallpaper_assignments` (organization to design; no row follows the default, a null design is the built-in one).
  The first three are reachable only in the system scope; assignments follow the organization's row-level security.
* **D4** Uploads are PNG or JPEG, at most 8 MB and 8000 by 8000 pixels (checked before decoding). The server decodes
  and encodes them again, which drops metadata, and scales anything longer than 3840 pixels down. SVG is not taken.
  A JPEG's EXIF orientation is not applied.
* **D5** The heartbeat's `wallpaper` object gains `design {id, hash}`, `serial` and `model`. The agent reads the
  document and pictures over its signed channel
  (`GET /api/agent/v1/wallpaper/designs/{id}`, `GET /api/agent/v1/wallpaper/assets/{sha256}`); the server serves only
  what the device's own organization uses while it shows the wallpaper. The agent checks every SHA-256, keeps the
  files in `bginfo\designs` (ADR-0111 D9's DACL) and fetches in the background: a new session waits for the first
  fetch, a failed one draws the built-in picture and is tried again each minute.
* **D6** `{device.user}` is the user of the session being drawn and `{device.domain}` the computer's domain, both read
  by the agent.
* **D7** The editor draws with the same fonts and placement rules in the browser. "Preview on a device" is drawn by the
  server with the agent's own renderer from what the server knows of the device (not the user or the domain).
* **D8** Older agents ignore the design and keep drawing the built-in picture.

## Not done

* Multi-monitor layouts, per-site or per-device designs, SVG, other fonts, a QR code layer.
* macOS and Linux.
