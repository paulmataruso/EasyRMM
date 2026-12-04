//go:build integration

package agents

import (
	"context"
	"fmt"
	"net/netip"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

type recordedNotice struct{ kind, subject, detail string }

type fakeNotices struct{ got []recordedNotice }

func (f *fakeNotices) RaisePlatformNotice(_ context.Context, kind, subject, _, detail string) error {
	f.got = append(f.got, recordedNotice{kind, subject, detail})
	return nil
}

// A report that the new address's confirmation did not verify is audited as a
// refusal and raises a notice; any other failure does neither (ADR-0061).
func TestARefusedConfirmationRaisesANotice(t *testing.T) {
	f := newKeyed(t)
	d, _ := f.enroll(f.hq, "pc-2")
	ip := netip.MustParseAddr("192.0.2.78")
	n := &fakeNotices{}
	f.svc.SetMoveNotices(n)

	plain := agentproto.MoveReport{Kind: agentproto.MoveInstruction, From: "https://a.test", To: "https://b.test", Error: "connection refused"}
	if err := f.svc.Moved(f.ctx, d, ip, plain); err != nil {
		t.Fatal(err)
	}
	if len(n.got) != 0 {
		t.Fatalf("a failed connection raised %v", n.got)
	}

	refused := plain
	refused.Error = fmt.Sprintf("checking the address: %v", agentproto.ErrAddressSignature)
	if err := f.svc.Moved(f.ctx, d, ip, refused); err != nil {
		t.Fatal(err)
	}
	if len(n.got) != 1 || n.got[0].kind != NoticeAddressRefused || n.got[0].subject != "https://b.test" {
		t.Fatalf("notices: %v", n.got)
	}
	if c := f.count(`SELECT count(*) FROM audit_log WHERE action = 'device.address_refuse' AND outcome = 'failure' AND target_id = $1 AND details->>'to' = 'https://b.test'`, d.ID.String()); c != 1 {
		t.Errorf("the refusal was audited %d times", c)
	}
	if c := f.count(`SELECT count(*) FROM audit_log WHERE action = 'device.address_change_failed' AND details->>'error' = 'connection refused'`); c != 1 {
		t.Errorf("the plain failure was audited %d times", c)
	}
}
