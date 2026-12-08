package relay

import (
	"context"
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

// startPings keeps the agent's stream alive with the server's ping every 10 seconds, once for a session.
func (s *Service) startPings(l *live) {
	if l.pinging.CompareAndSwap(false, true) {
		go s.pingAgent(l)
	}
}

// earlyAccount is the download of a console with a temporary account (A8): the host's agent makes the account now, so its name
// and password can come back in the answer. It issues the agent's token and pushes the relay job at once (the channel create
// then finds the agent attached and pushes nothing), waits for the agent's account frame, and starts the pings that keep the
// agent's stream up until the client attaches. The password is taken out of the held credentials, which are zeroed; the caller
// zeroes the copy once the answer is written. When the account cannot be made, the session has ended with the agent's reason
// and the answer is that refusal, so the dialog can offer a host account instead.
func (s *Service) earlyAccount(ctx context.Context, c access.Caller, o *NativeOpened) (string, hvaccess.Secret, error) {
	l := s.get(o.SessionID)
	if l == nil {
		return "", nil, errors.New("the session is gone")
	}
	token, hash, err := newSecret()
	if err != nil {
		return "", nil, err
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `UPDATE hyperv_relay_sessions SET agent_token_hash = $2, agent_issued_at = $3 WHERE id = $1 AND state = 'pending' AND front = 'native'`, l.id, hash, s.now())
		if err == nil && tag.RowsAffected() != 1 {
			return errors.New("the session is no longer pending")
		}
		return err
	})
	if err != nil {
		s.end(l, "start_failed")
		return "", nil, err
	}
	params := relayOpenParams(l.id, hvaccess.KindConsole, l.sess.VMID, netip.Addr{}, 0, token, true, int(s.timings(ctx).max/time.Second))
	l.jobPushed.Store(true)
	if err := s.jobs.Start(ctx, c, l.sess.DeviceID, hvaccess.ActionRelayOpen, params); err != nil {
		reason := "start_failed"
		if ae, ok := apperr.As(err); ok && len(ae.Code) <= 40 {
			reason = ae.Code
		}
		s.end(l, reason)
		return "", nil, err
	}
	deadline := time.NewTimer(agentStreamWait.get())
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
