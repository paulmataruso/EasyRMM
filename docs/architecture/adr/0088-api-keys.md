# ADR-0088: API Keys for Programmatic Access

| Field      | Value                |
| ---------- | -------------------- |
| Status     | Accepted; implemented (checked 2026-12-03) |
| Date       | 2026-11-28           |
| Decided by | Decided in review    |

## Context

EasyRMM's HTTP API authenticates every request through a browser session cookie
with CSRF protection. This works for the web console but blocks programmatic
access from scripts, CI/CD, monitoring tools and development workflows that
cannot perform interactive login and MFA.

Operators and automation need a stable credential they can store and use in
`Authorization: Bearer <token>` headers without a browser.

## Decision

Add API keys that authenticate as a named user and inherit that user's RBAC
permissions. The design:

1. **Storage.** Each key is 256 bits of randomness (same as session tokens).
   Only the SHA-256 hash is stored; the plaintext is returned exactly once at
   creation. An 8-character prefix identifies the key in listings.

2. **Authentication.** The session middleware checks `Authorization: Bearer`
   before the cookie. A valid key resolves to the owner's Identity with
   `APIKey: true`.

3. **CSRF.** API key requests bypass CSRF: they carry no cookie, so a
   cross-site request cannot forge them.

4. **Expiry and revocation.** Keys may carry an optional expiry timestamp.
   They can be revoked at any time. Both checks happen at authentication.

5. **Scope.** A key inherits its owner's full RBAC permissions. Scoped keys
   (read-only, single-organization) are a future extension.

6. **Audit.** `last_used_at` is updated on each use. Creating and revoking
   keys is auditable through the owner's session.

### Endpoints

| Method   | Path                    | Description              |
| -------- | ----------------------- | ------------------------ |
| `POST`   | `/api/v1/api-keys`      | Create a key             |
| `GET`    | `/api/v1/api-keys`      | List the caller's keys   |
| `DELETE` | `/api/v1/api-keys/{id}` | Revoke a key             |

### Migration

`00105_api_keys.sql` adds the `api_keys` table with hash and prefix indexes.

## Consequences

- Scripts and tools can call every existing API endpoint with a bearer token.
- Key management lives in the user's own settings, not a global admin page.
- Keys inherit permissions: a compromised key has the same blast radius as a
  compromised session. Expiry and revocation bound the window.
- Future work: scoped keys, rate limiting per key, audit log entries for
  create/revoke actions.
