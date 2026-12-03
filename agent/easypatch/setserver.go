package easypatch

import (
	"context"
	"errors"
	"fmt"
	"os"
	"time"
)

// SetServerTimeout bounds the EasyPatch agent's `set-server`, which checks in
// at the new address, writes its settings and restarts its service.
const SetServerTimeout = 3 * time.Minute

// Binary is the EasyPatch agent's program on this device; tests replace it.
var Binary = binaryPath

// SetServer runs the EasyPatch agent's own `set-server` to (ADR-0061, slice
// 2). The agent checks in at the new address with its own credential before
// it writes anything, keeps the authority it trusts, and restarts its
// service; it fails, changing nothing, when the engine there does not accept
// it. The caller has already had the address confirm itself to EasyRMM's
// agent: this is where the EasyPatch agent starts trusting it.
func SetServer(ctx context.Context, to string) error {
	bin := Binary()
	if bin == "" {
		return errors.New("the EasyPatch agent does not run on this kind of device")
	}
	if _, err := os.Stat(bin); err != nil {
		return fmt.Errorf("the EasyPatch agent is not at %s", bin)
	}
	ctx, cancel := context.WithTimeout(ctx, SetServerTimeout)
	defer cancel()
	code, out, err := run(ctx, "", nil, bin, "set-server", to)
	switch {
	case err != nil:
		return err
	case code == 2:
		return errors.New("this EasyPatch agent is too old to change its address; update it first")
	case code != 0:
		msg := fmt.Sprintf("the EasyPatch agent could not change its address (exit code %d)", code)
		if t := tail(out); t != "" {
			msg += ": " + t
		}
		return errors.New(msg)
	}
	return nil
}
