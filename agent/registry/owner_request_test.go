package registry

import (
	"encoding/json"
	"testing"
	"time"
)

// TestOwnerRequestHasADeadlineInsideThePrepare: the reader is told to answer, with what it could not read said,
// well before the agent's own timeout and the prepare's 30 seconds. A reader that was not told took 26 to 31
// seconds on a domain member (gpresult) and came back as one that could not be asked.
func TestOwnerRequestHasADeadlineInsideThePrepare(t *testing.T) {
	b, err := ownerRequest([]OwnerValue{{Path: `HKLM\SOFTWARE\Policies\Microsoft\Windows Defender`, Name: "DisableAntiSpyware"}, {Path: `HKLM\SOFTWARE\X`, Name: "V"}})
	if err != nil {
		t.Fatal(err)
	}
	var got struct {
		Registry []struct {
			Path     string
			Name     string
			Defender bool
		}
		DeadlineSeconds int
	}
	if err := json.Unmarshal(b, &got); err != nil {
		t.Fatal(err)
	}
	if len(got.Registry) != 2 || !got.Registry[0].Defender || got.Registry[1].Defender {
		t.Fatalf("values: %+v", got.Registry)
	}
	// 5 to 300 is what the reader accepts; the reader needs about 6 seconds besides, to start and to finish.
	if got.DeadlineSeconds < 5 || time.Duration(got.DeadlineSeconds+6)*time.Second >= 25*time.Second {
		t.Fatalf("deadline %d s does not leave the reader room before a 25 s backstop", got.DeadlineSeconds)
	}
}
