package quickassist

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestRunWithoutATicketAsksForTheLinkCodeAndAgreesFirst(t *testing.T) {
	now := time.Unix(2_000_000, 0)
	f := filepath.Join(t.TempDir(), "runner")
	if err := os.WriteFile(f, []byte("exe"), 0o700); err != nil {
		t.Fatal(err)
	}
	run := func(in string) (string, error) {
		var out bytes.Buffer
		err := Run(context.Background(), Options{Self: f, BaseDir: t.TempDir(), In: strings.NewReader(in), Out: &out, Now: func() time.Time { return now }})
		return out.String(), err
	}
	// A typed code in small letters and with dashes is read; the user's no
	// ends the run before anything goes to the server (the address is not
	// reachable, so a request would show as an error instead).
	out, err := run("https://rmm.example.test/\n7k4-mq9-2xr\nno\n")
	if !errors.Is(err, ErrDeclined) || !strings.Contains(out, "rmm.example.test") || !strings.Contains(out, "Canceled") {
		t.Fatalf("decline: %v\n%s", err, out)
	}
	for in, want := range map[string]string{
		"https://rmm.example.test\nnot-a-code\n":  "not a link code",
		"https://rmm.example.test\n1IO-0AB-CDE\n": "not a link code", // 1, I, O and 0 are not in the alphabet
		"rmm.example.test\n7K4MQ92XR\n":           "not a server address",
	} {
		if _, err := run(in); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%q: %v", in, err)
		}
	}
}

func TestNormalizeCode(t *testing.T) {
	for in, want := range map[string]string{"7K4MQ92XR": "7K4MQ92XR", " 7k4-mq9-2xr\n": "7K4MQ92XR", "7K4 MQ9 2XR": "7K4MQ92XR"} {
		if got, ok := normalizeCode(in); !ok || got != want {
			t.Errorf("%q: %q %v", in, got, ok)
		}
	}
	for _, in := range []string{"", "7K4MQ92X", "7K4MQ92XRZ", "7K4MQ92X0", "7K4MQ92XI"} {
		if _, ok := normalizeCode(in); ok {
			t.Errorf("%q accepted", in)
		}
	}
}
