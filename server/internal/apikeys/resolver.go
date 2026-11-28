package apikeys

import (
	"context"

	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// Resolver adapts the Service for the session middleware's APIKeyResolver.
type Resolver struct {
	svc *Service
}

// NewResolver wraps a Service as an httpapi.APIKeyResolver.
func NewResolver(svc *Service) *Resolver { return &Resolver{svc: svc} }

// AuthenticateKey implements httpapi.APIKeyResolver.
func (r *Resolver) AuthenticateKey(ctx context.Context, token string) (*httpapi.Identity, error) {
	res, err := r.svc.Authenticate(ctx, token)
	if err != nil {
		return nil, err
	}
	return &httpapi.Identity{
		User:      res.User,
		Principal: res.Principal,
		Scope:     res.Scope,
		Session:   &auth.Session{State: auth.StateActive},
		APIKey:    true,
	}, nil
}
