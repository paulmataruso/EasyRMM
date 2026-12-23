package client

import (
	"context"
	"encoding/json"
	"net/http"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// HelpState reads what the trays show of Get help (ADR-0121).
func (c *Client) HelpState(ctx context.Context) (*agentproto.HelpState, error) {
	var out agentproto.HelpState
	if err := c.callLimit(ctx, http.MethodGet, agentproto.PathHelpState, nil, true, &out, agentproto.MaxHelpStateAnswer); err != nil {
		return nil, err
	}
	return &out, nil
}

// HelpSubmit sends a request a person wrote.
func (c *Client) HelpSubmit(ctx context.Context, in agentproto.HelpSubmit) (*agentproto.HelpSubmitAnswer, error) {
	body, err := json.Marshal(in)
	if err != nil {
		return nil, err
	}
	var out agentproto.HelpSubmitAnswer
	if err := c.call(ctx, http.MethodPost, agentproto.PathHelpRequests, body, true, &out); err != nil {
		return nil, err
	}
	return &out, nil
}

// HelpAnswer sends the person's answer to a connect question.
func (c *Client) HelpAnswer(ctx context.Context, in agentproto.HelpConnectAnswer) error {
	body, err := json.Marshal(in)
	if err != nil {
		return err
	}
	resp, err := c.do(ctx, http.MethodPost, agentproto.PathHelpConnect, body, true)
	if err != nil {
		return err
	}
	return resp.Body.Close()
}
