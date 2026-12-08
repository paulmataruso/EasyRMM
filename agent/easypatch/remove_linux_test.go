package easypatch

import (
	"context"
	"testing"
)

func TestRemoveIsNothingWhenThereIsNoEasyPatchAgent(t *testing.T) {
	if err := (linuxSystem{agent: t.TempDir() + "/none"}).Remove(context.Background()); err != nil {
		t.Errorf("%v", err)
	}
}
