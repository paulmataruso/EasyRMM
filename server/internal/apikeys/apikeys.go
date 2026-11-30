// Package apikeys manages API keys for programmatic access (ADR-0088).
//
// An API key authenticates as a specific user and inherits that user's RBAC
// permissions. Keys use the same token/hash pattern as sessions: 256 bits of
// randomness, stored as a SHA-256 hash. The plaintext is returned exactly
// once at creation.
package apikeys

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// ErrKeyNotFound is returned when looking up a key that doesn't exist or is
// revoked/expired.
var ErrKeyNotFound = errors.New("apikeys: key not found")

// Key is the stored representation of an API key (never the plaintext).
type Key struct {
	ID         uuid.UUID  `json:"id"`
	UserID     uuid.UUID  `json:"userId"`
	Name       string     `json:"name"`
	Prefix     string     `json:"prefix"`
	CreatedAt  time.Time  `json:"createdAt"`
	LastUsedAt *time.Time `json:"lastUsedAt,omitempty"`
	ExpiresAt  *time.Time `json:"expiresAt,omitempty"`
	RevokedAt  *time.Time `json:"revokedAt,omitempty"`
}

// CreateResult is returned from Create: the Key metadata and the plaintext
// token (shown to the caller exactly once).
type CreateResult struct {
	Key       Key    `json:"key"`
	Plaintext string `json:"plaintext"`
}

// AuthResult is returned from Authenticate: the user identity and RBAC
// principal resolved from the key's owner.
type AuthResult struct {
	KeyID     uuid.UUID
	UserID    uuid.UUID
	User      *auth.User
	Principal *rbac.Principal
	Scope     database.Scope
}

// PrincipalLoader loads a user's RBAC principal. The auth service implements
// this via LoadPrincipal.
type PrincipalLoader interface {
	LoadPrincipal(ctx context.Context, userID uuid.UUID) (*rbac.Principal, error)
}

// Service manages API keys.
type Service struct {
	db        *database.DB
	audit     *audit.Logger
	principal PrincipalLoader
}

// New builds the service.
func New(db *database.DB, auditLog *audit.Logger, principal PrincipalLoader) *Service {
	return &Service{db: db, audit: auditLog, principal: principal}
}

// Create generates a new API key for the given user.
func (s *Service) Create(ctx context.Context, userID uuid.UUID, name string, expiresAt *time.Time) (*CreateResult, error) {
	token, hash, err := auth.NewToken()
	if err != nil {
		return nil, err
	}
	prefix := token[:8]

	var key Key
	err = s.db.Pool.QueryRow(ctx,
		`INSERT INTO api_keys (user_id, name, key_prefix, key_hash, expires_at)
		 VALUES ($1, $2, $3, $4, $5)
		 RETURNING id, user_id, name, key_prefix, created_at, expires_at`,
		userID, name, prefix, hash, expiresAt,
	).Scan(&key.ID, &key.UserID, &key.Name, &key.Prefix, &key.CreatedAt, &key.ExpiresAt)
	if err != nil {
		return nil, err
	}

	return &CreateResult{Key: key, Plaintext: token}, nil
}

// List returns all non-revoked keys for a user.
func (s *Service) List(ctx context.Context, userID uuid.UUID) ([]Key, error) {
	rows, err := s.db.Pool.Query(ctx,
		`SELECT id, user_id, name, key_prefix, created_at, last_used_at, expires_at, revoked_at
		 FROM api_keys WHERE user_id = $1 AND revoked_at IS NULL
		 ORDER BY created_at DESC`, userID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var keys []Key
	for rows.Next() {
		var k Key
		if err := rows.Scan(&k.ID, &k.UserID, &k.Name, &k.Prefix, &k.CreatedAt, &k.LastUsedAt, &k.ExpiresAt, &k.RevokedAt); err != nil {
			return nil, err
		}
		keys = append(keys, k)
	}
	return keys, rows.Err()
}

// Revoke marks a key as revoked.
func (s *Service) Revoke(ctx context.Context, userID, keyID uuid.UUID) error {
	tag, err := s.db.Pool.Exec(ctx,
		`UPDATE api_keys SET revoked_at = now() WHERE id = $1 AND user_id = $2 AND revoked_at IS NULL`,
		keyID, userID)
	if err != nil {
		return err
	}
	if tag.RowsAffected() == 0 {
		return ErrKeyNotFound
	}
	return nil
}

// Authenticate looks up a plaintext API key and returns the resolved caller.
// It updates last_used_at as a side effect. Returns ErrKeyNotFound when the
// key is missing, revoked or expired.
func (s *Service) Authenticate(ctx context.Context, token string) (*AuthResult, error) {
	if token == "" || len(token) > 128 {
		return nil, ErrKeyNotFound
	}
	hash := auth.HashToken(token)

	var keyID, userID uuid.UUID
	var user auth.User
	err := s.db.Pool.QueryRow(ctx,
		`SELECT k.id, k.user_id, u.id, u.email, u.display_name, u.status
		 FROM api_keys k JOIN users u ON u.id = k.user_id
		 WHERE k.key_hash = $1 AND k.revoked_at IS NULL
		   AND (k.expires_at IS NULL OR k.expires_at > now())
		   AND u.status = 'active'`,
		hash).Scan(&keyID, &userID, &user.ID, &user.Email, &user.DisplayName, &user.Status)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, ErrKeyNotFound
		}
		return nil, err
	}

	// Touch last_used_at (best effort).
	_, _ = s.db.Pool.Exec(ctx,
		`UPDATE api_keys SET last_used_at = now() WHERE id = $1`, keyID)

	principal, err := s.principal.LoadPrincipal(ctx, userID)
	if err != nil {
		return nil, err
	}

	return &AuthResult{
		KeyID:     keyID,
		UserID:    userID,
		User:      &user,
		Principal: principal,
		Scope:     auth.DataScope(principal),
	}, nil
}
