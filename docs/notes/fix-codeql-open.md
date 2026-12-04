# fix/codeql-open

Fifteen open code scanning alerts on main were read against the code. None is
a real vulnerability, so no product code changed. A regression test pins the
zipslip behaviour. The alerts are for the orchestrator to dismiss as false
positives.

- 33 (zipslip, updater/internal/host/unpack.go): each entry name goes through
  `path.Clean` and must equal `top` or start with `top/`, so `..` and absolute
  names are refused before any path is built; symlinks and hard links are
  refused too (new test `TestUnpackBundleRefusesPathEscape`).
- 36, 43, 55, 56, 57, 58 (log-injection): the logger is a slog text or JSON
  handler, which quotes or escapes newlines and control characters in every
  attribute value, so a value cannot forge a log line; the tlscert names are
  also validated host names.
- 45 (unvalidated redirect, remote/gateway.go): the target is built by
  `launchTarget` as `/?gotonode=<id>...` with the node ID matched against a
  strict regexp, plus a value appended only if it parses as a UUID; it always
  starts with `/?` so it cannot leave the site.
- 46 (weak hashing, agentproto/jobs.go): SHA-256 here is an integrity digest of
  script and parameter bytes that the signature covers, not a password hash.
- 48, 51 (weak hashing, escrowcrypto): the fingerprint is SHA-256 over a
  high-entropy generated secret (128 to 200 bits), used only to recognise the
  same secret again; a slow password hash would add nothing.
- 49 (reflected XSS, httpapi/middleware.go): `statusRecorder.Write` only
  passes bytes through to the wrapped writer; it renders nothing itself.
- 50 (checks.go) and 54 (tlsaddname/service.go): `InsecureSkipVerify` is
  deliberate; the first is a diagnostic probe that must connect to inspect a
  certificate that may be bad, the second proves only that a name reaches this
  server by a token, before any certificate exists, and sends no secrets.
- 61 (request forgery, sso/saml.go): the metadata URL is typed by an
  administrator, must be https, and goes through a client whose dialer refuses
  cloud-metadata and link-local addresses, with redirects disabled and the
  response size capped; reaching an internal address is the intended on-premises
  use.
