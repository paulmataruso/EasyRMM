package hyperv

import (
	"errors"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

func TestRequireUnencryptedReplicaAllowed(t *testing.T) {
	if err := RequireUnencryptedReplicaAllowed(true); err != nil {
		t.Errorf("allowed: %v", err)
	}
	err := RequireUnencryptedReplicaAllowed(false)
	var ae *apperr.Error
	if !errors.As(err, &ae) || ae.Kind != apperr.KindConflict || ae.Code != CodeUnencryptedReplicaRefused {
		t.Fatalf("refused: %v", err)
	}
}
