//go:build integration

package notify

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// chatFx is a fixture whose Slack and Teams channels may send to the local
// receiver, trusting its certificate. The address forms are tested apart.
func chatFx(t *testing.T) (*fx, *receiver) {
	f := newFx(t)
	r := newReceiver(t)
	f.svc.anyChatHost = true
	f.svc.chatCA = r.authority()
	return f, r
}

var chatKinds = []string{KindSlack, KindTeams}

func chatBody(kind string, m Message) []byte {
	if kind == KindSlack {
		b, _ := slackBody(m, "https://rmm.example.com")
		return b
	}
	b, _ := teamsBody(m, "https://rmm.example.com")
	return b
}

func TestChatChannelsSendTestsAndKeepTheAddressSecret(t *testing.T) {
	for _, kind := range chatKinds {
		t.Run(kind, func(t *testing.T) {
			f, r := chatFx(t)
			ch, err := f.svc.Create(f.ctx, f.super(), ChannelInput{Kind: kind, Name: ptr("chat"), URL: ptr(r.url())})
			if err != nil {
				t.Fatal(err)
			}
			if ch.Host != "127.0.0.1" || ch.State != StateSending || ch.HasAuthority {
				t.Fatalf("%+v", ch)
			}
			// The address is never shown back, in full or in part.
			raw, _ := json.Marshal(ch)
			if strings.Contains(string(raw), "sekrit") {
				t.Fatalf("the channel shows the address: %s", raw)
			}
			if _, err := f.svc.Reveal(f.ctx, f.super(), ch.ID); err == nil {
				t.Fatal("a chat address was revealed")
			}
			if f.str(`SELECT sealed_url FROM notification_channel_details WHERE channel_id = $1`, ch.ID) == r.url() {
				t.Fatal("the address is not sealed")
			}
			if n := f.n(`SELECT count(*) FROM notification_channel_details WHERE channel_id = $1 AND sealed_secret IS NOT NULL`, ch.ID); n != 0 {
				t.Fatal("a chat channel has a signing secret")
			}

			res, err := f.svc.Test(f.ctx, f.super(), ch.ID)
			if err != nil {
				t.Fatal(err)
			}
			f.svc.SendDue(f.ctx)
			res = f.svc.awaitTest(f.ctx, uuid.Nil, res.DeliveryID)
			if res.Status != StatusSent {
				t.Fatalf("test: %+v", res)
			}
			reqs := r.got()
			if len(reqs) != 1 {
				t.Fatalf("%d requests", len(reqs))
			}
			sameJSON(t, reqs[0].body, string(chatBody(kind, testMessage)))
			if reqs[0].path != "/services/T00/B00/sekrit-path?token=sekrit-query" {
				t.Fatalf("path %q", reqs[0].path)
			}
			h := reqs[0].header
			if h.Get("Content-Type") != "application/json" || h.Get("X-EasyRMM-Signature") != "" || h.Get("X-EasyRMM-Event") != "" {
				t.Fatalf("headers %v", h)
			}
			for _, bad := range []string{"sekrit", "response body that must never"} {
				if strings.Contains(f.log.String(), bad) {
					t.Fatalf("the log holds %q", bad)
				}
			}
			// The audit log says what was done, never the address.
			if n := f.n(`SELECT count(*) FROM audit_log WHERE details::text LIKE '%sekrit%'`); n != 0 {
				t.Fatal("the audit log holds the address")
			}
			if n := f.n(`SELECT count(*) FROM audit_log WHERE action = $1 AND target_id = $2`, ActionCreate, ch.ID.String()); n != 1 {
				t.Fatalf("%d create records", n)
			}
		})
	}
}

func TestChatChannelsRefuseWhatIsNotTheirAddress(t *testing.T) {
	f := newFx(t) // the real address forms
	for kind, raw := range map[string]string{
		KindSlack: "https://example.com/services/T00/B00/xyz",
		KindTeams: "https://contoso.webhook.office.com/webhookb2/aaa/IncomingWebhook/bbb/ccc",
	} {
		_, err := f.svc.Create(f.ctx, f.super(), ChannelInput{Kind: kind, Name: ptr("c"), URL: ptr(raw)})
		if ae, ok := apperr.As(err); !ok || ae.Fields["url"] == "" || strings.Contains(ae.Fields["url"], "xyz") {
			t.Fatalf("%s: %v", kind, err)
		}
	}
	// No certificate authority, and not an address that is plain http.
	_, err := f.svc.Create(f.ctx, f.super(), ChannelInput{Kind: KindSlack, Name: ptr("c"), URL: ptr("http://hooks.slack.com/services/T00/B00/xyz")})
	if err == nil {
		t.Fatal("plain http accepted")
	}
	_, err = f.svc.Create(f.ctx, f.super(), ChannelInput{Kind: KindSlack, Name: ptr("c"), URL: ptr("https://hooks.slack.com/services/T00/B00/xyz"), TrustedAuthority: ptr("x")})
	if err == nil {
		t.Fatal("an authority was taken")
	}
	ok, err := f.svc.Create(f.ctx, f.super(), ChannelInput{Kind: KindSlack, Name: ptr("good"), URL: ptr("https://hooks.slack.com/services/T00/B00/xyz")})
	if err != nil || ok.Host != "hooks.slack.com" || ok.Port != 443 {
		t.Fatalf("%+v %v", ok, err)
	}
	// Changing the address checks the same forms.
	if _, err := f.svc.Update(f.ctx, f.super(), ok.ID, ChannelInput{URL: ptr("https://example.com/services/T00/B00/xyz")}); err == nil {
		t.Fatal("a wrong address replaced the right one")
	}
	if _, err := f.svc.Update(f.ctx, f.super(), ok.ID, ChannelInput{URL: ptr("https://hooks.slack.com/services/T11/B11/new")}); err != nil {
		t.Fatal(err)
	}
	// Names and recipients: a chat channel has no recipients.
	if _, err := f.svc.Update(f.ctx, f.super(), ok.ID, ChannelInput{Recipients: []string{"a@example.com"}}); err == nil {
		t.Fatal("recipients on a chat channel")
	}
}

func TestChatAnOrganizationsChannelIsHeldToTheAddressPolicy(t *testing.T) {
	for _, kind := range chatKinds {
		f, r := chatFx(t)
		admin := f.orgAdmin(f.orgA)
		ch, err := f.svc.Create(f.ctx, admin, ChannelInput{OrganizationID: &f.orgA, Kind: kind, Name: ptr("mine"), URL: ptr(r.url())})
		if err != nil {
			t.Fatal(err)
		}
		res, _ := f.svc.Test(f.ctx, admin, ch.ID)
		f.svc.SendDue(f.ctx)
		res = f.svc.awaitTest(f.ctx, f.orgA, res.DeliveryID)
		if res.Status == StatusSent || len(r.got()) != 0 {
			t.Fatalf("%s: a loopback destination was reached: %+v", kind, res)
		}
		if !strings.Contains(res.Message, "127.0.0.1") || strings.Contains(res.Message, "sekrit") {
			t.Fatalf("%s: message %q", kind, res.Message)
		}
		// An organization cannot reveal it either.
		if _, err := f.svc.Reveal(f.ctx, admin, ch.ID); err == nil {
			t.Fatal("revealed")
		}
		// Another organization's administrator cannot see it exists.
		if _, err := f.svc.Get(f.ctx, f.orgAdmin(f.orgB), ch.ID); err == nil {
			t.Fatal("another organization read it")
		}
	}
}

func TestChatDigestsAreSentLikeEmailsAndAnswersAreClassified(t *testing.T) {
	for _, kind := range chatKinds {
		t.Run(kind, func(t *testing.T) {
			f, r := chatFx(t)
			ch, err := f.svc.Create(f.ctx, f.super(), ChannelInput{Kind: kind, Name: ptr("chat"), URL: ptr(r.url())})
			if err != nil {
				t.Fatal(err)
			}
			a := chatAlert("Disk almost full", "evil.example.com")
			enqueue := func(ev outEvent) {
				t.Helper()
				err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
					return f.svc.enqueue(f.ctx, tx, chInfo{id: ch.ID, owner: uuid.Nil, kind: kind, enabled: true}, uuid.Nil, uuid.Nil, []string{"d1"}, ev)
				})
				if err != nil {
					t.Fatal(err)
				}
			}
			enqueue(outEvent{name: EventAlertOpened, op: opOpened, alert: &a})
			// An acknowledgement is for generic webhooks only.
			enqueue(outEvent{name: EventAlertAcknowledged, op: opAck, alert: &a})
			if n := f.n(`SELECT count(*) FROM notification_deliveries WHERE channel_id = $1 AND kind = 'digest'`, ch.ID); n != 1 {
				t.Fatalf("%d digests", n)
			}
			if n := f.n(`SELECT count(*) FROM notification_deliveries WHERE channel_id = $1 AND kind = 'event'`, ch.ID); n != 0 {
				t.Fatal("an event was queued for a chat")
			}

			// 429 waits for the receiver's own time; the digest is kept.
			r.set(429, "120")
			f.svc.SendDue(f.ctx)
			if st := f.str(`SELECT status FROM notification_deliveries WHERE channel_id = $1`, ch.ID); st != StatusPending {
				t.Fatalf("429: %s", st)
			}
			// A permanent answer marks the channel failing at once, and names the host, not the address.
			f.exec(`UPDATE notification_deliveries SET next_attempt_at = $1`, f.clock)
			r.set(404, "")
			f.svc.SendDue(f.ctx)
			got, _ := f.svc.Get(f.ctx, f.super(), ch.ID)
			if got.State != StateFailing || got.LastError != "The receiver at 127.0.0.1 answered 404." {
				t.Fatalf("%+v", got)
			}
			// The channel recovers at the next success, and the digest arrives as made.
			enqueue(outEvent{name: EventAlertOpened, op: opOpened, alert: &a})
			r.set(200, "")
			before := len(r.got())
			f.svc.SendDue(f.ctx)
			reqs := r.got()
			if len(reqs) != before+1 {
				t.Fatalf("%d requests, was %d", len(reqs), before)
			}
			want := chatBody(kind, Message{Subject: "EasyRMM alerts: 1 new", Summary: "EasyRMM alerts: 1 new", Digest: &Digest{New: []AlertItem{a}}})
			sameJSON(t, reqs[len(reqs)-1].body, string(want))
			if got, _ = f.svc.Get(f.ctx, f.super(), ch.ID); got.State != StateSending {
				t.Fatalf("not recovered: %+v", got)
			}
			if strings.Contains(f.log.String(), "sekrit") {
				t.Fatal("the log holds the address")
			}
		})
	}
}

func TestChatChannelsAreTurnedOffAndDeletedLikeAnyOther(t *testing.T) {
	f, r := chatFx(t)
	ch, err := f.svc.Create(f.ctx, f.super(), ChannelInput{Kind: KindTeams, Name: ptr("chat"), URL: ptr(r.url())})
	if err != nil {
		t.Fatal(err)
	}
	f.queue(ch, uuid.Nil, nil, f.clock)
	if _, err := f.svc.Update(f.ctx, f.super(), ch.ID, ChannelInput{Enabled: ptr(false)}); err != nil {
		t.Fatal(err)
	}
	f.svc.SendDue(f.ctx)
	if len(r.got()) != 0 {
		t.Fatal("a channel that is off was sent to")
	}
	if err := f.svc.Delete(f.ctx, f.super(), ch.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.Get(f.ctx, f.super(), ch.ID); err == nil {
		t.Fatal("deleted, but found")
	}
	if n := f.n(`SELECT count(*) FROM audit_log WHERE action = $1 AND target_id = $2`, ActionDelete, ch.ID.String()); n != 1 {
		t.Fatalf("%d delete records", n)
	}
}
