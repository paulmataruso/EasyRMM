package client

import (
	"context"
	"encoding/json"
	"io"
	"net/http"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// CaptureStatus asks the server what state a capture is in and how much of its
// file the server holds (packet capture, ADR-0107).
func (c *Client) CaptureStatus(ctx context.Context, id string) (agentproto.CaptureStatus, error) {
	var st agentproto.CaptureStatus
	err := c.call(ctx, http.MethodGet, agentproto.PathCapture(id), nil, true, &st)
	return st, err
}

// CaptureChunk posts one gzip chunk of a capture file at offset. The body is
// signed with the request, as every agent call is.
func (c *Client) CaptureChunk(ctx context.Context, id string, offset int64, gz []byte) error {
	resp, err := c.do(ctx, http.MethodPost, agentproto.PathCaptureData(id, offset), gz, true)
	if err != nil {
		return err
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	return resp.Body.Close()
}

// CaptureDone closes a capture: the finished file's size and SHA-256, or the
// reason it failed.
func (c *Client) CaptureDone(ctx context.Context, id string, d agentproto.CaptureDone) error {
	body, err := json.Marshal(d)
	if err != nil {
		return err
	}
	resp, err := c.do(ctx, http.MethodPost, agentproto.PathCaptureDone(id), body, true)
	if err != nil {
		return err
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	return resp.Body.Close()
}
