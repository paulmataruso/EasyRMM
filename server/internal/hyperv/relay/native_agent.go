package relay

import (
	"context"
	"encoding/json"
	"errors"
	"net/netip"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// startAgent makes the agent's one-time token (valid for the native window from now, which is when agent_issued_at is set) and
// pushes the relay job for the session's kind: hyperv.relay_open for a console or a guest, remote.rdp_relay_open for a
// computer's own remote desktop. A refusal or failure ends the session with its reason.
func (s *Service) startAgent(ctx context.Context, c access.Caller, l *live, r *nativeRow, guestAddr netip.Addr, temp bool, hardSeconds int) error {
	token, hash, err := newSecret()
	if err != nil {
		return err
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `UPDATE hyperv_relay_sessions SET agent_token_hash = $2, agent_issued_at = now() WHERE id = $1 AND state = 'pending'`, r.id, hash)
		if err == nil && tag.RowsAffected() != 1 {
			return errors.New("the session is no longer pending")
		}
		return err
	})
	if err != nil {
		s.end(l, "start_failed")
		return err
	}
	action, params := hvaccess.ActionRelayOpen, json.RawMessage(nil)
	if r.kind == hvaccess.KindDeviceRDP {
		action, params = hvaccess.ActionRemoteRDPRelayOpen, deviceRelayOpenParams(r.id, token)
	} else {
		port := 0
		if r.guestPort != nil {
			port = *r.guestPort
		}
		params = relayOpenParams(r.id, r.kind, r.vmID, guestAddr, port, token, temp, hardSeconds)
	}
	if err := s.jobs.Start(ctx, c, r.device, action, params); err != nil {
		reason := "start_failed"
		if ae, ok := apperr.As(err); ok && len(ae.Code) <= 40 {
			reason = ae.Code
		}
		s.end(l, reason)
		return err
	}
	return nil
}

// deviceRelayOpenParams is the parameter object of remote.rdp_relay_open: the session, the agent's stream and the token. It has no
// VM, address or port: the agent connects to its own computer's Remote Desktop listener and refuses anything else.
func deviceRelayOpenParams(id uuid.UUID, token string) json.RawMessage {
	b, _ := json.Marshal(struct {
		SessionID string `json:"sessionId"`
		StreamURL string `json:"streamUrl"`
		Token     string `json:"token"`
	}{id.String(), agentStreamPath + id.String(), token})
	return b
}

// earlyAccount is the download of a console with a temporary account (A8): the host's agent makes the account now, so its name
// and password can come back in the answer. It pushes the relay job at once, waits for the agent's account frame, and starts
// the pings that keep the agent's stream up until the client attaches. The password is taken out of the held credentials, which
// are zeroed; the caller zeroes the copy once the answer is written. When the account cannot be made, the session has ended with
// the agent's reason and the answer is that refusal, so the dialog can offer a host account instead.
func (s *Service) earlyAccount(ctx context.Context, c access.Caller, l *live, t *nativeTarget, hardSeconds int) (string, hvaccess.Secret, error) {
	r := &nativeRow{id: l.id, org: t.h.org, site: t.h.site, device: t.h.id, kind: hvaccess.KindConsole, vmID: t.vmID}
	if err := s.startAgent(ctx, c, l, r, netip.Addr{}, true, hardSeconds); err != nil {
		return "", nil, err
	}
	deadline := time.NewTimer(time.Duration(hvaccess.NativeLimitAgentStreamWaitSeconds) * time.Second)
	defer deadline.Stop()
	tick := time.NewTicker(50 * time.Millisecond)
	defer tick.Stop()
	for {
		l.mu.Lock()
		account, creds, closed := l.account, l.creds, l.closed
		l.mu.Unlock()
		if account != "" && creds != nil {
			pw := append(hvaccess.Secret(nil), creds.password...)
			l.dropCreds()
			s.startPings(l)
			return account, pw, nil
		}
		if closed {
			return "", nil, s.earlyRefusal(ctx, l.id)
		}
		select {
		case <-ctx.Done():
			s.end(l, hvaccess.CloseClientClosed)
			return "", nil, ctx.Err()
		case <-deadline.C:
			s.end(l, hvaccess.CloseSetupTimeout)
			return "", nil, Refusal("setup_timeout")
		case <-tick.C:
		}
	}
}

// earlyRefusal is the answer when the session ended before the agent sent its account: the reason the row was closed with.
func (s *Service) earlyRefusal(ctx context.Context, id uuid.UUID) error {
	var reason *string
	for range 20 { // the end writes its row a moment after it marks the session closed
		_ = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, `SELECT close_reason FROM hyperv_relay_sessions WHERE id = $1`, id).Scan(&reason)
		})
		if reason != nil {
			break
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(50 * time.Millisecond):
		}
	}
	if reason != nil {
		if _, ok := hvaccess.Refusals[*reason]; ok {
			return Refusal(*reason)
		}
	}
	return Refusal("setup_timeout")
}
