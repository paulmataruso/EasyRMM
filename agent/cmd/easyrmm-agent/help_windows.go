package main

import (
	"context"

	"github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/agent/help"
)

// Get help (ADR-0121). Only on a real installation: a test root serves no
// trays.

// helpDesk starts the pipe the trays connect to, nil where there is none.
func (e *env) helpDesk(ctx context.Context, c *client.Client) *help.Broker {
	if !e.paths.Real() {
		return nil
	}
	b := help.New(c, e.log)
	go func() {
		if err := (help.Listener{Name: help.PipeName, Program: help.TrayProgram()}).Listen(ctx, b); err != nil {
			e.log.Error("Get help is not available on this computer", "error", err)
		}
	}()
	return b
}
