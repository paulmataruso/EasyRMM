package keystored

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net"
	"os"
	"slices"
	"sync"
	"time"

	"github.com/paulmataruso/easyrmm/internal/escrowcrypto"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// Server answers the keystore's two sockets.
//
// The service socket is in a directory the server container also mounts; the
// kernel's peer credentials (SO_PEERCRED) must name one of ServiceUIDs. The
// admin socket is inside the keystore container only, and its peer must be
// the keystore's own user: a person who runs a command in the container
// (docker compose exec).
//
// With ConsoleSetup the service socket also takes the console operations
// (init, unseal, verify-recovery, a bundle's download, starting over, a new
// version), which the server relays for an administrator: a passphrase and
// the recovery code then pass through the server process once. Without it
// they are refused there, and a compromised console or server process can
// neither feed nor capture a passphrase, as ADR-0081 first had it.
type Server struct {
	KS          *Keystore
	ServiceUIDs []uint32
	AdminUID    uint32
	// ConsoleSetup lets the server container's user set the keystore up
	// (EASYRMM_KEYSTORE_CONSOLE_SETUP, on unless it is "off").
	ConsoleSetup bool
	Log          *slog.Logger

	// Timeouts, shortened by tests.
	ReadTimeout time.Duration
}

// Serve accepts connections on both listeners until ctx ends.
func (s *Server) Serve(ctx context.Context, service, admin net.Listener) error {
	if s.ReadTimeout == 0 {
		s.ReadTimeout = 10 * time.Second
	}
	if s.Log == nil {
		s.Log = slog.New(slog.DiscardHandler)
	}
	var wg sync.WaitGroup
	errs := make(chan error, 2)
	for _, l := range []struct {
		ln    net.Listener
		admin bool
	}{{service, false}, {admin, true}} {
		if l.ln == nil {
			continue
		}
		wg.Go(func() { errs <- s.accept(ctx, l.ln, l.admin) })
	}
	<-ctx.Done()
	if service != nil {
		_ = service.Close()
	}
	if admin != nil {
		_ = admin.Close()
	}
	wg.Wait()
	return nil
}

func (s *Server) accept(ctx context.Context, ln net.Listener, admin bool) error {
	slots := make(chan struct{}, 16)
	for {
		c, err := ln.Accept()
		if err != nil {
			if ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
				return nil //nolint:nilerr // the listener closed because the server is stopping
			}
			return err
		}
		select {
		case slots <- struct{}{}:
		default:
			_ = c.Close() // busy: the caller retries
			continue
		}
		go func() {
			defer func() { <-slots }()
			s.serveConn(c, admin)
		}()
	}
}

func (s *Server) allowed(uid uint32, admin bool) bool {
	if admin {
		return uid == s.AdminUID
	}
	return slices.Contains(s.ServiceUIDs, uid)
}

func (s *Server) serveConn(c net.Conn, admin bool) {
	defer func() { _ = c.Close() }()
	uid, err := peerUID(c)
	if err != nil || !s.allowed(uid, admin) {
		// Not a word to a peer that is not allowed.
		s.Log.Warn("keystore: refused a connection from a user that is not allowed", "admin_socket", admin)
		return
	}
	_ = c.SetDeadline(time.Now().Add(s.ReadTimeout))
	var req keystore.Request
	dec := json.NewDecoder(io.LimitReader(c, keystore.MaxMessage))
	if err := dec.Decode(&req); err != nil {
		writeResp(c, keystore.Response{Code: keystore.CodeBadRequest, Error: "the request is not valid JSON"})
		return
	}
	defer func() {
		zero(req.Passphrase)
		zero(req.Current)
		zero(req.Code)
		zero(req.File) // a recovery file may carry its code
	}()
	// An answer may take long: Argon2id at init and unseal.
	_ = c.SetWriteDeadline(time.Now().Add(2 * time.Minute))
	resp := s.handle(&req, admin)
	s.Log.Info("keystore: request", "op", req.Op, "request_id", req.ID, "ok", resp.OK, "code", resp.Code)
	s.journal(&req, &resp)
	writeResp(c, resp)
}

// journal writes the log line of an operation that is not a read (reads write
// their own before they answer) and is not a status poll. The line is also
// the host's journal's, through the process log.
func (s *Server) journal(req *keystore.Request, resp *keystore.Response) {
	switch req.Op {
	case keystore.OpStatus, keystore.OpLog, keystore.OpReadEscrow, keystore.OpReadCredential, keystore.OpRewrapOrgKey, keystore.OpResealEscrow,
		keystore.OpResealCredential, keystore.OpExportCredentials, keystore.OpImportCredentials:
		return
	}
	res := "ok"
	if !resp.OK {
		res = resp.Code
	}
	org := req.Org
	if org == "" && req.Context != nil {
		org = req.Context.Org
	}
	s.KS.note(keystore.LogEntry{Op: req.Op, Org: org, RequestID: req.ID, Result: res})
}

// writeResp sends the answer. A key is never given to the JSON encoder, whose
// buffers are pooled and kept: it is encoded by hand into a slice this
// function zeroes, and the key itself is zeroed once written.
func writeResp(c net.Conn, r keystore.Response) {
	if len(r.Plaintext) == 0 {
		_ = json.NewEncoder(c).Encode(r)
		return
	}
	defer zero(r.Plaintext)
	b := make([]byte, 0, 32+base64.StdEncoding.EncodedLen(len(r.Plaintext)))
	defer func() { zero(b[:cap(b)]) }()
	b = append(b, `{"ok":true,"plaintext":"`...)
	b = base64.StdEncoding.AppendEncode(b, r.Plaintext)
	b = append(b, '"', '}', '\n')
	_, _ = c.Write(b)
}

func errResp(err error) keystore.Response {
	var e *Error
	if errors.As(err, &e) {
		return keystore.Response{Code: e.Code, Error: e.Msg}
	}
	return keystore.Response{Code: keystore.CodeInternal, Error: err.Error()}
}

// handle runs one request. admin says which socket it came on.
func (s *Server) handle(req *keystore.Request, admin bool) keystore.Response {
	switch req.Op {
	case keystore.OpStatus:
		st := s.status()
		return keystore.Response{OK: true, Status: &st}
	case keystore.OpCreateOrgKey:
		if admin {
			return keystore.Response{Code: keystore.CodeBadRequest, Error: "not an admin operation"}
		}
		pub, wrapped, ver, err := s.KS.CreateOrgKey(req.Org, req.KeyID, req.Purpose)
		if err != nil {
			return errResp(err)
		}
		return keystore.Response{OK: true, PublicKey: pub, WrappedPrivate: wrapped, KEKVersion: ver}
	case keystore.OpReadEscrow:
		if admin || req.Context == nil {
			return keystore.Response{Code: keystore.CodeBadRequest, Error: "not a valid request"}
		}
		c := req.Context
		pt, err := s.KS.ReadEscrow(ReadRequest{
			RequestID: req.ID, Record: req.Record, Kind: req.Kind, Wrapped: req.WrappedPrivate, Enc: req.Enc, Ciphertext: req.Ciphertext, Fingerprint: req.Fingerprint,
			Context: escrowcrypto.Context{Org: c.Org, Device: c.Device, Volume: c.Volume, Protector: c.Protector, OrgKey: c.OrgKey},
		})
		if err != nil {
			return errResp(err)
		}
		return keystore.Response{OK: true, Plaintext: pt}
	case keystore.OpReadCredential:
		if admin || req.Context == nil {
			return keystore.Response{Code: keystore.CodeBadRequest, Error: "not a valid request"}
		}
		c := req.Context
		pt, err := s.KS.ReadCredential(CredentialRequest{
			RequestID: req.ID, Record: req.Record, Wrapped: req.WrappedPrivate, Enc: req.Enc, Ciphertext: req.Ciphertext,
			Context: escrowcrypto.Context{Org: c.Org, Device: c.Device, Volume: c.Volume, Protector: c.Protector, OrgKey: c.OrgKey},
		})
		if err != nil {
			return errResp(err)
		}
		return keystore.Response{OK: true, Plaintext: pt}
	case keystore.OpRewrapOrgKey:
		if admin {
			return keystore.Response{Code: keystore.CodeBadRequest, Error: "not an admin operation"}
		}
		nw, ver, err := s.KS.RewrapOrgKey(req.Org, req.KeyID, req.Purpose, req.WrappedPrivate)
		if err != nil {
			return errResp(err)
		}
		return keystore.Response{OK: true, WrappedPrivate: nw, KEKVersion: ver}
	case keystore.OpResealEscrow:
		if admin || req.Context == nil || req.NewContext == nil {
			return keystore.Response{Code: keystore.CodeBadRequest, Error: "not a valid request"}
		}
		o, n := req.Context, req.NewContext
		enc, ct, err := s.KS.ResealEscrow(ResealRequest{
			RequestID: req.ID, Record: req.Record, Kind: req.Kind, OldWrapped: req.WrappedPrivate, NewWrapped: req.NewWrapped,
			Old: escrowcrypto.Context{Org: o.Org, Device: o.Device, Volume: o.Volume, Protector: o.Protector, OrgKey: o.OrgKey},
			New: escrowcrypto.Context{Org: n.Org, Device: n.Device, Volume: n.Volume, Protector: n.Protector, OrgKey: n.OrgKey},
			Enc: req.Enc, Ciphertext: req.Ciphertext, Fingerprint: req.Fingerprint,
		})
		if err != nil {
			return errResp(err)
		}
		return keystore.Response{OK: true, Enc: enc, Ciphertext: ct}
	case keystore.OpResealCredential:
		if admin || req.Context == nil || req.NewContext == nil {
			return keystore.Response{Code: keystore.CodeBadRequest, Error: "not a valid request"}
		}
		o, n := req.Context, req.NewContext
		enc, ct, err := s.KS.ResealCredential(ResealCredentialRequest{
			RequestID: req.ID, Record: req.Record, OldWrapped: req.WrappedPrivate, NewWrapped: req.NewWrapped,
			Old: escrowcrypto.Context{Org: o.Org, Device: o.Device, Volume: o.Volume, Protector: o.Protector, OrgKey: o.OrgKey},
			New: escrowcrypto.Context{Org: n.Org, Device: n.Device, Volume: n.Volume, Protector: n.Protector, OrgKey: n.OrgKey},
			Enc: req.Enc, Ciphertext: req.Ciphertext,
		})
		if err != nil {
			return errResp(err)
		}
		return keystore.Response{OK: true, Enc: enc, Ciphertext: ct}
	case keystore.OpExportCredentials:
		if admin {
			return keystore.Response{Code: keystore.CodeBadRequest, Error: "not an admin operation"}
		}
		recs, err := s.KS.ExportCredentials(ExportRequest{
			RequestID: req.ID, Org: req.Org, Keys: req.Keys, Passphrase: req.Passphrase, Salt: req.Salt, Batch: req.Batch, Records: req.Records,
		})
		if err != nil {
			return errResp(err)
		}
		return keystore.Response{OK: true, Records: recs}
	case keystore.OpImportCredentials:
		if admin {
			return keystore.Response{Code: keystore.CodeBadRequest, Error: "not an admin operation"}
		}
		recs, err := s.KS.ImportCredentials(ImportRequest{
			RequestID: req.ID, Org: req.Org, SourceOrg: req.Record, KeyID: req.KeyID, Wrapped: req.WrappedPrivate,
			Passphrase: req.Passphrase, Salt: req.Salt, Records: req.Records,
		})
		if err != nil {
			return errResp(err)
		}
		return keystore.Response{OK: true, Records: recs}
	case keystore.OpLog:
		if admin {
			return keystore.Response{Code: keystore.CodeBadRequest, Error: "not an admin operation"}
		}
		prev, entries, err := s.KS.LogSince(req.Since, req.Limit)
		if err != nil {
			return errResp(err)
		}
		return keystore.Response{OK: true, Entries: entries, LogPrev: prev}
	case keystore.OpVerifyEscrow:
		if admin || req.Context == nil {
			return keystore.Response{Code: keystore.CodeBadRequest, Error: "not a valid request"}
		}
		c := req.Context
		result, err := s.KS.VerifyEscrow(req.WrappedPrivate, escrowcrypto.Context{
			Org: c.Org, Device: c.Device, Volume: c.Volume, Protector: c.Protector, OrgKey: c.OrgKey,
		}, req.Enc, req.Ciphertext, req.Fingerprint, req.Kind)
		if err != nil {
			return errResp(err)
		}
		return keystore.Response{OK: true, Result: result}
	case keystore.OpWebInit, keystore.OpWebUnseal, keystore.OpWebVerifyRecovery, keystore.OpWebBundle, keystore.OpWebReset, keystore.OpWebNewVersion, keystore.OpWebDestroyVersion, keystore.OpWebConfirm,
		keystore.OpWebRecoveryFile, keystore.OpWebRestore, keystore.OpWebRestoreLost, keystore.OpWebChangeProtection:
		if admin {
			return keystore.Response{Code: keystore.CodeBadRequest, Error: "not an admin operation"}
		}
		if !s.ConsoleSetup {
			return keystore.Response{Code: keystore.CodeConsoleOff, Error: "setting the keystore up from the console is turned off on this server (EASYRMM_KEYSTORE_CONSOLE_SETUP=off): use the easyrmm-keystore command at the host"}
		}
		return s.console(req)
	}
	if !admin {
		return keystore.Response{Code: keystore.CodeDenied, Error: "this operation is at the host only"}
	}
	switch req.Op {
	case keystore.OpInit:
		code, bf, err := s.KS.Init(req.Mode, req.Passphrase)
		if err != nil {
			return errResp(err)
		}
		defer zero(code)
		return keystore.Response{OK: true, RecoveryCode: string(code), BundlePath: bf, Version: 1}
	case keystore.OpUnseal:
		if err := s.KS.Unseal(req.Passphrase); err != nil {
			return errResp(err)
		}
		st := s.KS.Status()
		return keystore.Response{OK: true, Status: &st}
	case keystore.OpVerifyRecovery:
		v, err := s.KS.VerifyRecovery(req.Bundle, req.Code)
		if err != nil {
			return errResp(err)
		}
		return keystore.Response{OK: true, Version: v}
	case keystore.OpRestore:
		if s.KS.HasLost() {
			// Open, with versions a partial restore left out: bring them back.
			if err := s.KS.RestoreLost(req.Code, req.File); err != nil {
				return errResp(err)
			}
			st := s.status()
			return keystore.Response{OK: true, Status: &st}
		}
		if err := s.KS.RestorePartial(req.Mode, req.Passphrase, req.Code, req.File, Selection{Versions: req.Versions, Partial: req.Partial}); err != nil {
			return errResp(err)
		}
		st := s.status()
		return keystore.Response{OK: true, Status: &st}
	case keystore.OpNewVersion:
		v, bf, err := s.KS.NewVersion()
		if err != nil {
			return errResp(err)
		}
		return keystore.Response{OK: true, Version: v, BundlePath: bf}
	}
	return keystore.Response{Code: keystore.CodeBadRequest, Error: "unknown operation"}
}

// console runs an operation the server relays from the console (ADR-0081,
// amended 2026-11-30). None takes a path: a bundle is named by its version.
func (s *Server) console(req *keystore.Request) keystore.Response {
	switch req.Op {
	case keystore.OpWebInit:
		code, err := s.KS.InitFromConsole(req.Mode, req.Passphrase)
		if err != nil {
			return errResp(err)
		}
		defer zero(code)
		return keystore.Response{OK: true, RecoveryCode: string(code), Version: 1}
	case keystore.OpWebUnseal:
		if err := s.KS.UnsealFromConsole(req.Passphrase); err != nil {
			return errResp(err)
		}
		st := s.status()
		return keystore.Response{OK: true, Status: &st}
	case keystore.OpWebVerifyRecovery:
		v, err := s.KS.VerifyRecoveryOf(req.Version, req.Code)
		if err != nil {
			return errResp(err)
		}
		return keystore.Response{OK: true, Version: v}
	case keystore.OpWebConfirm:
		v, err := s.KS.ConfirmRecovery(req.Version)
		if err != nil {
			return errResp(err)
		}
		return keystore.Response{OK: true, Version: v}
	case keystore.OpWebRecoveryFile:
		b, err := s.KS.RecoveryFile()
		if err != nil {
			return errResp(err)
		}
		return keystore.Response{OK: true, File: b}
	case keystore.OpWebRestore:
		if err := s.KS.RestoreFromConsole(req.Mode, req.Passphrase, req.Code, req.File); err != nil {
			return errResp(err)
		}
		st := s.status()
		return keystore.Response{OK: true, Status: &st}
	case keystore.OpWebRestoreLost:
		if err := s.KS.RestoreLost(req.Code, req.File); err != nil {
			return errResp(err)
		}
		st := s.status()
		return keystore.Response{OK: true, Status: &st}
	case keystore.OpWebChangeProtection:
		if err := s.KS.ChangeProtection(req.Mode, req.Passphrase, req.Current); err != nil {
			return errResp(err)
		}
		st := s.status()
		return keystore.Response{OK: true, Status: &st}
	case keystore.OpWebBundle:
		b, err := s.KS.Bundle(req.Version)
		if err != nil {
			return errResp(err)
		}
		return keystore.Response{OK: true, Version: req.Version, Bundle: b}
	case keystore.OpWebReset:
		if err := s.KS.Reset(); err != nil {
			return errResp(err)
		}
		st := s.status()
		return keystore.Response{OK: true, Status: &st}
	case keystore.OpWebDestroyVersion:
		v, err := s.KS.DestroyVersion(req.Version, req.Code)
		if err != nil {
			return errResp(err)
		}
		return keystore.Response{OK: true, Version: v}
	case keystore.OpWebNewVersion:
		v, _, err := s.KS.NewVersion()
		if err != nil {
			return errResp(err)
		}
		return keystore.Response{OK: true, Version: v}
	}
	return keystore.Response{Code: keystore.CodeBadRequest, Error: "unknown operation"}
}

// status is the keystore's status with what this server allows.
func (s *Server) status() keystore.Status {
	st := s.KS.Status()
	st.ConsoleSetup = s.ConsoleSetup
	return st
}

// Listen makes a Unix socket at path with the mode and removes a stale one.
func Listen(path string, mode os.FileMode) (net.Listener, error) {
	_ = os.Remove(path)
	ln, err := (&net.ListenConfig{}).Listen(context.Background(), "unix", path)
	if err != nil {
		return nil, err
	}
	if err := os.Chmod(path, mode); err != nil {
		_ = ln.Close()
		return nil, err
	}
	return ln, nil
}
