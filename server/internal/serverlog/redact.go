package serverlog

import (
	"regexp"
	"strings"
)

// No line the server logs is meant to carry a secret. The copy that the
// console shows is checked all the same: an error from a library can quote an
// address with a password or a token in it, and a path can be a capability.

const redacted = "[redacted]"

// secretKey reports an attribute whose name says its value is a secret. Names
// of things about a secret, such as token_id and token_status, are not.
func secretKey(k string) bool {
	k = strings.ToLower(k)
	switch k {
	case "password", "passwd", "secret", "token", "authorization", "cookie", "api_key", "apikey", "private_key", "recovery_code":
		return true
	}
	for _, suffix := range []string{"_password", "_secret", "_token", "_api_key", "_private_key"} {
		if strings.HasSuffix(k, suffix) {
			return true
		}
	}
	return false
}

var (
	// The user and password of an address.
	userInfo = regexp.MustCompile(`([a-zA-Z][a-zA-Z0-9+.-]*://)[^/\s"'@]+@`)
	// A query or fragment parameter that carries a secret.
	secretParam = regexp.MustCompile(`(?i)([?&#](?:[a-z_]*token|[a-z_]*secret|[a-z_]*password|key|apikey|api_key|code|sig|signature|auth)=)[^&#\s"']+`)
	bearer      = regexp.MustCompile(`(?i)\b(bearer )[a-z0-9._~+/=-]{8,}`)
	// Paths whose last part is the key to what they serve: Quick Assist links
	// and certificate authority backup downloads.
	capability = regexp.MustCompile(`(/qa/|/api/v1/ca-backup-downloads/)[^/?#\s"']+`)
)

// scrub removes secrets from a piece of text and makes it storable.
func scrub(s string) string {
	s = clean(s)
	if strings.Contains(s, "://") {
		s = userInfo.ReplaceAllString(s, "${1}"+redacted+"@")
	}
	if strings.ContainsAny(s, "?&#") {
		s = secretParam.ReplaceAllString(s, "${1}"+redacted)
	}
	s = bearer.ReplaceAllString(s, "${1}"+redacted)
	return redactPath(s)
}

func redactPath(s string) string {
	if !strings.Contains(s, "/qa/") && !strings.Contains(s, "/ca-backup-downloads/") {
		return clean(s)
	}
	return capability.ReplaceAllString(clean(s), "${1}"+redacted)
}
