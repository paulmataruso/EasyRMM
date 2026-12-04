package auth

// Passkeys across a move to a new name (ADR-0061, slice 7).
//
// A key belongs to the relying party ID it was registered under. After a
// move, keys under the old ID keep working at the new name (the browser reads
// the old name's /.well-known/webauthn, the related origins document) and new
// keys are registered under the new ID. One WebAuthn instance serves all of
// them: its default ID and origins follow the primary console name, and each
// ceremony names the ID of the keys it asks for.

import (
	"context"
	"net"
	"net/http"
	"net/url"
	"strings"

	"github.com/go-webauthn/webauthn/protocol"
	"github.com/go-webauthn/webauthn/webauthn"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// WebAuthnNames says where security keys and passkeys work now.
type WebAuthnNames struct {
	// Primary is the console origin new keys are registered at.
	Primary string
	// Origins are every console origin the server answers on, the primary
	// among them.
	Origins []string
	// Narrowed is true once the old console names send browsers to the primary
	// (step 4): every key is then accepted from the primary only, so an
	// assertion made at an old name, which may by then be somebody else's, is
	// refused.
	Narrowed bool
}

// SetWebAuthnNames makes security keys follow the console's names instead of
// EASYRMM_PUBLIC_URL alone. f is asked at every ceremony.
func (s *Service) SetWebAuthnNames(f func() WebAuthnNames) { s.waNames = f }

// webAuthn is the instance for the names in force, nil when keys cannot be used
// (the primary name is an IP address, or none is set).
func (s *Service) webAuthn() *webauthn.WebAuthn {
	if s.waNames == nil {
		return s.wa
	}
	n := s.waNames()
	pu, err := url.Parse(n.Primary)
	if err != nil || pu.Hostname() == "" || net.ParseIP(pu.Hostname()) != nil {
		return s.wa // before a move to a name, what the configuration gave
	}
	origins := []string{pu.Scheme + "://" + pu.Host}
	if !n.Narrowed {
		for _, o := range n.Origins {
			ou, err := url.Parse(o)
			if err == nil && ou.Hostname() != "" && net.ParseIP(ou.Hostname()) == nil && !contains(origins, ou.Scheme+"://"+ou.Host) {
				origins = append(origins, ou.Scheme+"://"+ou.Host)
			}
		}
	}
	key := pu.Hostname() + "|" + strings.Join(origins, ",")
	s.waMu.Lock()
	defer s.waMu.Unlock()
	if s.waNow != nil && s.waNowKey == key {
		return s.waNow
	}
	wa, err := newWebAuthn(pu.Hostname(), origins)
	if err != nil {
		return s.wa
	}
	s.waNow, s.waNowKey = wa, key
	return wa
}

func contains(list []string, s string) bool {
	for _, x := range list {
		if x == s {
			return true
		}
	}
	return false
}

// keyRP is the relying party ID of a key: the one it was registered under, or
// for a key from before this was recorded the ID the server was configured
// with.
func (s *Service) keyRP(stored string) string {
	if stored != "" {
		return stored
	}
	if u, err := url.Parse(s.cfg.PublicURL); err == nil {
		return u.Hostname()
	}
	return ""
}

// forAssertion narrows a user to the keys of one relying party, the default
// ID's when they have any, else the first they have, and returns that ID. A
// browser asks for one ID at a time, so the second-factor step asks for the
// keys under the new ID first, then under the old ID if those are all the
// person has.
func forAssertion(u *waUser, def string) (string, *waUser) {
	rp := def
	have := false
	for _, r := range u.rps {
		if r == def {
			have = true
		}
	}
	if !have && len(u.rps) > 0 {
		rp = u.rps[0]
	}
	sub := &waUser{id: u.id, email: u.email, name: u.name, status: u.status, hasTOTP: u.hasTOTP}
	for i, c := range u.creds {
		if u.rps[i] == rp {
			sub.creds = append(sub.creds, c)
			sub.rows = append(sub.rows, u.rows[i])
			sub.names = append(sub.names, u.names[i])
			sub.rps = append(sub.rps, u.rps[i])
		}
	}
	return rp, sub
}

// RelatedOrigins answers /.well-known/webauthn for host: the console's origins,
// when keys are registered under host as their relying party ID. It is served
// while any such key exists, so a browser at the new name can use them
// (Related Origin Requests). ok is false for any other host.
func (s *Service) RelatedOrigins(ctx context.Context, host string) (*protocol.RelatedOrigins, bool) {
	if s.waNames == nil {
		return nil, false
	}
	host = strings.ToLower(host)
	if h, _, err := net.SplitHostPort(host); err == nil {
		host = h
	}
	n := s.waNames()
	var any bool
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM user_webauthn_credentials WHERE coalesce(rp_id, $2) = $1)`, host, s.keyRP("")).Scan(&any)
	})
	if err != nil || !any {
		return nil, false
	}
	origins := []string{n.Primary}
	if !n.Narrowed {
		origins = append(origins, n.Origins...)
	}
	var usable []string
	for _, o := range origins {
		if u, err := url.Parse(o); err == nil && u.Hostname() != "" && u.Hostname() != host && net.ParseIP(u.Hostname()) == nil {
			usable = append(usable, o)
		}
	}
	if len(usable) == 0 {
		return nil, false
	}
	doc, err := protocol.NewRelatedOrigins(usable...)
	if err != nil {
		return nil, false
	}
	return doc, true
}

// ServeRelatedOrigins is the handler for /.well-known/webauthn.
func (s *Service) ServeRelatedOrigins(w http.ResponseWriter, r *http.Request) {
	doc, ok := s.RelatedOrigins(r.Context(), r.Host)
	if !ok {
		http.NotFound(w, r)
		return
	}
	doc.ServeHTTP(w, r)
}

// OnlyKeysFromTheOldName lists, for step 4 of a move, the people whose only
// second factor is a key under a relying party ID other than the primary's
// that has not worked at the primary yet. A browser that cannot read the related
// origins document, or declines the prompt, would lock them out once the old
// name redirects.
func (s *Service) OnlyKeysFromTheOldName(ctx context.Context, primary string) ([]string, error) {
	pu, err := url.Parse(primary)
	if err != nil || pu.Hostname() == "" {
		return nil, nil //nolint:nilerr // a primary that does not parse leaves no key to name
	}
	origin := pu.Scheme + "://" + pu.Host
	var emails []string
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT u.email FROM users u
			WHERE u.status = 'active' AND u.totp_enabled_at IS NULL
			  AND EXISTS (SELECT 1 FROM user_webauthn_credentials c WHERE c.user_id = u.id)
			  AND NOT EXISTS (SELECT 1 FROM user_webauthn_credentials c WHERE c.user_id = u.id
			                  AND (coalesce(c.rp_id, $3) = $1 OR c.last_used_origin = $2))
			ORDER BY u.email LIMIT 200`, pu.Hostname(), origin, s.keyRP(""))
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var e string
			if err := rows.Scan(&e); err != nil {
				return err
			}
			emails = append(emails, e)
		}
		return rows.Err()
	})
	return emails, err
}

// LegacyPasskeyNames are the relying party IDs, other than the one in force,
// that security keys are registered under: after a move, the names whose
// passkeys the sign-in page offers separately ("Use a passkey from
// rmm.example.net"), each usable at the new console through the old name's
// well-known document (ADR-0061, slice 7).
func (s *Service) LegacyPasskeyNames(ctx context.Context) []string {
	wa := s.webAuthn()
	if wa == nil {
		return []string{}
	}
	out := []string{}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT DISTINCT coalesce(rp_id, $1) AS id FROM user_webauthn_credentials ORDER BY id`, s.keyRP(""))
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id string
			if err := rows.Scan(&id); err != nil {
				return err
			}
			if id != "" && id != wa.Config.RPID {
				out = append(out, id)
			}
		}
		return rows.Err()
	})
	if err != nil {
		return []string{}
	}
	return out
}

// HasKeysAt says whether a security key is registered under host as its
// relying party ID: a name step 5 retires keeps its certificate while one is.
func (s *Service) HasKeysAt(ctx context.Context, host string) (bool, error) {
	var any bool
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM user_webauthn_credentials WHERE coalesce(rp_id, $2) = $1)`, strings.ToLower(host), s.keyRP("")).Scan(&any)
	})
	return any, err
}
