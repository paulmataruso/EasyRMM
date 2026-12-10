package capture

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// ErrOffset is a chunk that does not start where the server's file ends; the
// agent asks the status and sends again from there.
var ErrOffset = apperr.Conflict("capture_offset", "The chunk does not start where the server's file ends.")

// ErrTooLarge is a capture file past its limit.
var ErrTooLarge = apperr.Conflict("capture_too_large", "The capture file is larger than its limit.")

// agentOwn finds a capture of the agent's own computer.
func (s *Service) agentOwn(ctx context.Context, device, id uuid.UUID) (*located, error) {
	l, err := s.find(ctx, database.System, id)
	if err != nil || l.DeviceID != device {
		return nil, apperr.NotFound()
	}
	return l, nil
}

// AgentStatus answers the agent's status call: the state the server wants and
// how much of the file it holds. A capture the server does not know, or that
// was deleted, is "deleted", so that the agent stops and drops its file.
func (s *Service) AgentStatus(ctx context.Context, device, id uuid.UUID) (agentproto.CaptureStatus, error) {
	l, err := s.agentOwn(ctx, device, id)
	if errors.Is(err, apperr.ErrNotFound) {
		return agentproto.CaptureStatus{State: agentproto.CaptureStateDeleted}, nil
	}
	if err != nil {
		return agentproto.CaptureStatus{}, err
	}
	received := l.ReceivedBytes
	if st, err := os.Stat(s.partPath(id)); err == nil {
		received = st.Size()
	} else if l.State == StateRunning || l.State == StateStopping {
		received = 0
	}
	return agentproto.CaptureStatus{State: l.State, Received: received}, nil
}

// AgentChunk appends one gzip chunk at offset.
func (s *Service) AgentChunk(ctx context.Context, device, id uuid.UUID, offset int64, gz []byte) error {
	l, err := s.agentOwn(ctx, device, id)
	if err != nil {
		return err
	}
	m := s.lock(id)
	m.Lock()
	defer m.Unlock()
	if l.State != StateRunning && l.State != StateStopping && l.State != StateUploading {
		return apperr.Conflict("capture_closed", "This capture no longer takes data.")
	}
	zr, err := gzip.NewReader(bytes.NewReader(gz))
	if err != nil {
		return apperr.Invalid("body", "The chunk is not gzip data.")
	}
	raw, err := io.ReadAll(io.LimitReader(zr, agentproto.CaptureChunk+1))
	if err != nil {
		return apperr.Invalid("body", "The chunk could not be unpacked.")
	}
	if len(raw) > agentproto.CaptureChunk {
		return apperr.Invalid("body", "The chunk is larger than a chunk can be.")
	}
	var have int64
	if st, err := os.Stat(s.partPath(id)); err == nil {
		have = st.Size()
	}
	if offset != have {
		return ErrOffset
	}
	if have+int64(len(raw)) > l.MaxBytes+uploadSlack {
		_ = s.finish(ctx, id, "The capture file grew past its size limit.")
		return ErrTooLarge
	}
	f, err := os.OpenFile(s.partPath(id), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return err
	}
	if _, err := f.Write(raw); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE packet_captures SET state = 'uploading', received_bytes = $2 WHERE id = $1 AND state IN ('running', 'stopping', 'uploading')`,
			id, have+int64(len(raw)))
		return err
	})
}

// AgentDone closes a capture: the agent's size and SHA-256 are checked against
// the file the server holds, or the agent says the capture failed.
func (s *Service) AgentDone(ctx context.Context, device, id uuid.UUID, d agentproto.CaptureDone) error {
	l, err := s.agentOwn(ctx, device, id)
	if err != nil {
		return err
	}
	m := s.lock(id)
	m.Lock()
	defer m.Unlock()
	if l.State == StateReady || l.State == StateFailed {
		return nil // the same call, sent again
	}
	if d.Error != "" {
		return s.finish(ctx, id, d.Error)
	}
	sum, size, err := hashPath(s.partPath(id))
	if err != nil {
		return s.finish(ctx, id, "The server holds no capture file.")
	}
	if size != d.Size || !strings.EqualFold(sum, d.SHA256) {
		return s.finish(ctx, id, fmt.Sprintf("The file the server holds (%d bytes) differs from the one the agent sent (%d bytes): the upload is damaged.", size, d.Size))
	}
	if err := os.Rename(s.partPath(id), s.path(id)); err != nil {
		return err
	}
	now := s.now().UTC()
	ended := d.Ended
	switch ended {
	case "duration", "size", "stopped":
	default:
		ended = ""
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `UPDATE packet_captures SET state = 'ready', size_bytes = $2, sha256 = $3, packets = $4, ended_by = $5, received_bytes = $2,
			finished_at = $6, expires_at = $7 WHERE id = $1`, id, size, sum, d.Packets, ended, now, now.Add(s.retention)); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, agentEvent(l, AuditFinished, map[string]any{"bytes": size, "packets": d.Packets, "endedBy": ended}))
	})
}

func hashPath(path string) (string, int64, error) {
	f, err := os.Open(path) //nolint:gosec // a capture file the server wrote
	if err != nil {
		return "", 0, err
	}
	defer func() { _ = f.Close() }()
	h := sha256.New()
	n, err := io.Copy(h, f)
	if err != nil {
		return "", 0, err
	}
	return hex.EncodeToString(h.Sum(nil)), n, nil
}
