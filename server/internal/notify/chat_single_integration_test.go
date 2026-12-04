//go:build integration

package notify

import (
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

func TestChatSingleAlertsAreSentOnTheirOwnWhenARuleAsks(t *testing.T) {
	for _, kind := range chatKinds {
		t.Run(kind, func(t *testing.T) {
			f, r := chatFx(t)
			ch, err := f.svc.Create(f.ctx, f.super(), ChannelInput{Kind: kind, Name: ptr("chat"), URL: ptr(r.url())})
			if err != nil {
				t.Fatal(err)
			}
			a, b := chatAlert("Disk almost full", "one.example.com"), chatAlert("CPU high", "two.example.com")
			enqueue := func(single bool, id string, a AlertItem) {
				t.Helper()
				err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
					info := chInfo{id: ch.ID, owner: uuid.Nil, kind: kind, enabled: true, single: single}
					return f.svc.enqueue(f.ctx, tx, info, uuid.Nil, uuid.Nil, []string{id}, outEvent{name: EventAlertOpened, op: opOpened, alert: &a})
				})
				if err != nil {
					t.Fatal(err)
				}
			}
			enqueue(true, "d1", a)
			enqueue(true, "d2", b)
			if n := f.n(`SELECT count(*) FROM notification_deliveries WHERE channel_id = $1 AND kind = 'event'`, ch.ID); n != 2 {
				t.Fatalf("%d events", n)
			}
			// A rule that does not ask still gets the digest.
			enqueue(false, "d3", a)
			if n := f.n(`SELECT count(*) FROM notification_deliveries WHERE channel_id = $1 AND kind = 'digest'`, ch.ID); n != 1 {
				t.Fatalf("%d digests", n)
			}
		})
	}
}
