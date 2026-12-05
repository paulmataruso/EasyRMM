package agentproto

import (
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"testing"
	"time"
)

func TestNativeJobMayCarryOnlyTheQuickLane(t *testing.T) {
	pub, priv, _ := ed25519.GenerateKey(rand.Reader)
	try := func(shell, lane string, timeout int) error {
		params := []byte(`{"a":1}`)
		ph, _ := HashParams(params)
		sj, err := SignJob(priv, JobPayload{V: JobPayloadVersionParams, RunID: "r", JobID: "j", DeviceID: "d1", Shell: shell, Script: "x",
			Params: params, ParamsSHA256: ph, ScriptSHA256: HashScript("x"),
			TimeoutSeconds: timeout, Lane: lane, ExpiresAt: time.Now().Add(time.Hour)})
		if err != nil {
			t.Fatal(err)
		}
		_, err = VerifyJob(pub, sj, "d1", time.Now())
		return err
	}
	if err := try(ShellNative, LaneQuick, 20); err != nil {
		t.Errorf("a quick native job: %v", err)
	}
	for name, err := range map[string]error{
		"a quick script": try(ShellPowerShell, LaneQuick, 20), "a slow lane": try(ShellNative, "slow", 20),
		"a long quick run": try(ShellNative, LaneQuick, QuickSeconds+1),
	} {
		if !errors.Is(err, ErrJobMalformed) {
			t.Errorf("%s: %v", name, err)
		}
	}
}
