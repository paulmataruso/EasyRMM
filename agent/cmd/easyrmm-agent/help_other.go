//go:build !windows

package main

import (
	"context"

	"github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/agent/help"
)

// helpDesk: Get help is Windows only (ADR-0121).
func (e *env) helpDesk(context.Context, *client.Client) *help.Broker { return nil }
