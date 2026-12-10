package capture

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

const maxUploadAttempts = 6

// RunJob is the native handler of capture.run: it reads the signed params and
// runs the capture.
func (m *Manager) RunJob(ctx context.Context, params []byte) string {
	var p agentproto.CaptureRunParams
	if err := json.Unmarshal(params, &p); err != nil {
		return agentproto.NativeResult(agentproto.NativeCaptureVersion, nil, "invalid", "The capture parameters are not valid.")
	}
	return m.Run(ctx, p)
}

// upload sends the file in gzip chunks from the offset the server holds. A
// chunk the server refuses or that is lost in transit is sent again after the
// server is asked where it stands, so an upload survives a dropped connection.
func (m *Manager) upload(ctx context.Context, id, path string, size int64) error {
	f, err := os.Open(path) //nolint:gosec // the capture file the agent just made
	if err != nil {
		return err
	}
	defer func() { _ = f.Close() }()
	buf := make([]byte, agentproto.CaptureChunk)
	failures := 0
	for {
		st, err := m.Server.Status(ctx, id)
		if err != nil {
			if failures++; failures >= maxUploadAttempts || ctx.Err() != nil {
				return err
			}
			m.sleep(ctx)
			continue
		}
		switch st.State {
		case agentproto.CaptureStateDeleted, agentproto.CaptureStateFailed:
			return errors.New("the server dropped the capture")
		}
		offset := st.Received
		if offset > size {
			return errors.New("the server holds more than the capture file")
		}
		if offset == size {
			return nil
		}
		if _, err := f.Seek(offset, io.SeekStart); err != nil {
			return err
		}
		n, err := io.ReadFull(f, buf)
		if err != nil && !errors.Is(err, io.ErrUnexpectedEOF) {
			return err
		}
		gz, err := gzipBytes(buf[:n])
		if err != nil {
			return err
		}
		if err := m.Server.Chunk(ctx, id, offset, gz); err != nil {
			if failures++; failures >= maxUploadAttempts || ctx.Err() != nil {
				return fmt.Errorf("sending at offset %d: %w", offset, err)
			}
			m.sleep(ctx)
			continue
		}
		failures = 0
	}
}

func (m *Manager) sleep(ctx context.Context) {
	d := m.RetryDelay
	if d == 0 {
		d = 3 * time.Second
	}
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
	case <-t.C:
	}
}

func gzipBytes(b []byte) ([]byte, error) {
	var out bytes.Buffer
	zw, _ := gzip.NewWriterLevel(&out, gzip.BestSpeed)
	if _, err := zw.Write(b); err != nil {
		return nil, err
	}
	if err := zw.Close(); err != nil {
		return nil, err
	}
	return out.Bytes(), nil
}
