package main

import (
	"context"

	"github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// captureServer adapts the agent's signed client to capture.Server.
type captureServer struct{ c *client.Client }

func (s captureServer) Status(ctx context.Context, id string) (agentproto.CaptureStatus, error) {
	return s.c.CaptureStatus(ctx, id)
}

func (s captureServer) Chunk(ctx context.Context, id string, offset int64, gz []byte) error {
	return s.c.CaptureChunk(ctx, id, offset, gz)
}

func (s captureServer) Done(ctx context.Context, id string, d agentproto.CaptureDone) error {
	return s.c.CaptureDone(ctx, id, d)
}
