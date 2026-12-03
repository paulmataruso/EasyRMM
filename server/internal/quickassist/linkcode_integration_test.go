//go:build integration

package quickassist_test

import (
	"errors"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/quickassist"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func TestLinkCodeTradesForTheSameTicketAndUsesTheLink(t *testing.T) {
	f := newFx(t)
	tech := f.user(rbac.RoleTechnician, f.acme)
	l := f.oneTime(tech, f.acme)

	// The page shows the code, derived from the token; the server keeps its hash only.
	p, err := f.svc.Resolve(f.ctx, f.ip(), l.Token)
	if err != nil || p.Code != quickassist.FormatCode(quickassist.LinkCode(l.Token)) {
		t.Fatalf("page: %+v %v", p, err)
	}

	// Typed any way a person would, it gives a ticket that enrolls a session.
	tr, err := f.svc.RedeemCode(f.ctx, f.ip(), strings.ToLower(p.Code))
	if err != nil || len(tr) == 0 {
		t.Fatalf("redeem: %v", err)
	}
	if _, err := f.enroll(tr, "123456"); err != nil {
		t.Fatalf("enroll with a redeemed ticket: %v", err)
	}
	// A one-time link is used up by the code, as by a download; both ways now answer alike.
	if _, err := f.svc.RedeemCode(f.ctx, f.ip(), p.Code); !errors.Is(err, quickassist.ErrLinkUnavailable) {
		t.Fatalf("second redeem: %v", err)
	}
	if _, _, err := f.svc.Download(f.ctx, f.ip(), l.Token); !errors.Is(err, quickassist.ErrLinkUnavailable) {
		t.Fatalf("download after a redeem: %v", err)
	}
	if got := f.actions("quickassist.link.download"); len(got) != 1 {
		t.Fatalf("audit: %v", got)
	}
}

func TestLinkCodeRefusalsAreAlike(t *testing.T) {
	f := newFx(t)
	tech := f.user(rbac.RoleTechnician, f.acme)
	revoked := f.oneTime(tech, f.acme)
	if _, err := f.svc.RevokeLink(f.ctx, tech, revoked.Link.ID, nil); err != nil {
		t.Fatal(err)
	}
	expired := f.oneTime(tech, f.acme)
	f.exec(`UPDATE quick_assist_links SET expires_at = now() - interval '1 second', created_at = now() - interval '2 days' WHERE id = $1`, expired.Link.ID)
	old := f.oneTime(tech, f.acme)
	f.exec(`UPDATE quick_assist_links SET code_hash = NULL WHERE id = $1`, old.Link.ID) // made before codes existed
	for name, code := range map[string]string{
		"revoked": quickassist.LinkCode(revoked.Token), "expired": quickassist.LinkCode(expired.Token),
		"no code": quickassist.LinkCode(old.Token), "unknown": "ABCDEFGHJ", "junk": "x", "empty": "",
	} {
		if _, err := f.svc.RedeemCode(f.ctx, f.ip(), code); !errors.Is(err, quickassist.ErrLinkUnavailable) {
			t.Errorf("%s: %v", name, err)
		}
	}
	// A link without a code shows none on its page.
	if p, err := f.svc.Resolve(f.ctx, f.ip(), old.Token); err != nil || p.Code != "" {
		t.Fatalf("page of a link without a code: %+v %v", p, err)
	}
}

func TestLinkCodeIsLimitedPerAddressAndSpendsAPermanentLinksBucket(t *testing.T) {
	f := newFx(t)
	f.openMode()
	admin := f.user(rbac.RoleOrgAdmin, f.acme)
	l, err := f.svc.CreateLink(f.ctx, admin, quickassist.CreateInput{OrganizationID: f.acme, Kind: quickassist.KindPermanent, Name: "Help desk"})
	if err != nil {
		t.Fatal(err)
	}
	code := quickassist.LinkCode(l.Token)
	// Guessing from one address stops after the burst, whatever the guesses are.
	ip := f.ip()
	var limited bool
	for range 10 {
		if _, err := f.svc.RedeemCode(f.ctx, ip, "ABCDEFGHJ"); errors.Is(err, quickassist.ErrRateLimited) {
			limited = true
			break
		}
	}
	if !limited {
		t.Fatal("no limit on guessing codes from one address")
	}
	// The permanent link's own bucket (burst 5) counts redeems as it counts downloads.
	for i := range 5 {
		if _, err := f.svc.RedeemCode(f.ctx, f.ip(), code); err != nil {
			t.Fatalf("redeem %d: %v", i, err)
		}
	}
	if _, err := f.svc.RedeemCode(f.ctx, f.ip(), code); !errors.Is(err, quickassist.ErrThrottled) {
		t.Fatalf("over the bucket: %v", err)
	}
}
