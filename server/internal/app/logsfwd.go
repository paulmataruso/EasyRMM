package app

import (
	"context"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/notify"
)

// destinationNotices raises the console's alerts for a syslog destination that
// stops receiving (ADR-0060, "A failing destination"): a platform notice for
// the platform's destinations, and one in the organization for its own.
type destinationNotices struct{ n *notify.Service }

func (d destinationNotices) Raise(ctx context.Context, org *uuid.UUID, kind, subject, title, detail string) error {
	return d.n.RaiseNotice(ctx, org, kind, subject, title, detail)
}

func (d destinationNotices) Resolve(ctx context.Context, org *uuid.UUID, kind, subject string) error {
	return d.n.ResolveNotice(ctx, org, kind, subject)
}
