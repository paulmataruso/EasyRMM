//go:build !linux

package sshmgr

// Off Linux no action is registered (Native returns nil), so Handle only reaches the unknown-action answer; these
// keep the package building for the Windows and macOS agents.

func fromWire(_ string, raw []byte) ([]byte, error) { return raw, nil }

func toWire(_ *Env, _ string, data any) any { return data }
