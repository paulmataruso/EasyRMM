package quickassist

import (
	"context"

	"github.com/paulmataruso/easyrmm/agent/client"
)

// directEngine is the runner's own engine (ADR-0095): capture, encoding and
// input inside the runner, streamed through the server. Its runner side is
// built in a later commit; until then it reports itself unavailable, so a
// session that chose it falls back to MeshAgent with that said.
type directEngine struct{}

func newDirect() Engine { return &directEngine{} }

func (*directEngine) ID() string { return EngineDirect }

func (*directEngine) Prepare(context.Context, *Env) error { return errUnavailable }

func (*directEngine) Start(context.Context, *Env) (Ready, error) { return Ready{}, errUnavailable }

func (*directEngine) Stop(context.Context) error { return nil }

func (*directEngine) Cleanup(context.Context) []client.QACheck { return nil }

func (*directEngine) Caps() Capabilities { return Capabilities{} }
