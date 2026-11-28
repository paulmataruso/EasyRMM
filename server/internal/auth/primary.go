package auth

import "net/url"

// publicURL is the console address links point to: the primary name after a
// move (ADR-0061), else the configured public URL.
func (s *Service) publicURL() string {
	if s.cfg.Primary != nil {
		if p := s.cfg.Primary(); p != "" {
			return p
		}
	}
	return s.cfg.PublicURL
}

// issuer is the name authenticator apps show. When a primary name is set it
// follows it, as "EasyRMM (host)".
func (s *Service) issuer() string {
	if s.cfg.Primary != nil {
		if u, err := url.Parse(s.cfg.Primary()); err == nil && u.Hostname() != "" {
			return "EasyRMM (" + u.Hostname() + ")"
		}
	}
	return s.cfg.Issuer
}

// SetPrimary makes links and the authenticator issuer follow the console's
// primary name (ADR-0061).
func (s *Service) SetPrimary(f func() string) { s.cfg.Primary = f }
