package agentproto

import (
	"fmt"
	"testing"
)

func TestConfirmationRefused(t *testing.T) {
	for _, e := range []error{ErrAddressSignature, ErrAddressMismatch} {
		if !ConfirmationRefused(fmt.Sprintf("the check at https://x failed: %v", e)) {
			t.Errorf("%v is not a refused confirmation", e)
		}
	}
	for _, m := range []string{"", "connection refused", ErrAddressUnsigned.Error(), "x509: certificate signed by unknown authority"} {
		if ConfirmationRefused(m) {
			t.Errorf("%q is a refused confirmation", m)
		}
	}
}
