package secrettext

import (
	"errors"
	"slices"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

func TestLinesFindsWhatLooksLikeASecret(t *testing.T) {
	for name, c := range map[string]struct {
		text string
		want []int
	}{
		"nothing":            {"The router is in rack 2\nCall the helpdesk", nil},
		"a password":         {"line one\nPassword: hunter2hunter2", []int{2}},
		"a pin with equals":  {"door PIN = 4821", []int{1}},
		"an api key":         {"api_key: abcdef", []int{1}},
		"a word, no value":   {"the password is kept in the vault", nil},
		"a token word alone": {"token:", nil},
		"our own token":      {"ert_" + strings.Repeat("a", 20), []int{1}},
		"an AWS key":         {"AKIA" + strings.Repeat("A", 16), []int{1}},
		"a GitHub token":     {"ghp_" + strings.Repeat("a", 36), []int{1}},
		"a Slack token":      {"xoxb-1234567890-abcdef", []int{1}},
		"a JWT":              {"eyJhbGciOiJIUzI1.eyJzdWIiOiIxMjM0.SflKxwRJSMeKKF2QT4", []int{1}},
		"a key block":        {"before\n-----BEGIN OPENSSH PRIVATE KEY-----\nb3Blbn\n-----END OPENSSH PRIVATE KEY-----\nafter", []int{2, 3, 4}},
		"a one-line block":   {"-----BEGIN PRIVATE KEY----- x -----END PRIVATE KEY-----\nnext", []int{1}},
	} {
		if got := Lines("", c.text); !slices.Equal(got, c.want) {
			t.Errorf("%s: %v, want %v", name, got, c.want)
		}
	}
}

func TestLinesRaisesOnlyNewOrChangedLines(t *testing.T) {
	old := "intro\nsecret: one\nend"
	if got := Lines(old, old+"\nmore"); got != nil {
		t.Errorf("an old line raised again: %v", got)
	}
	if got := Lines(old, old+"\ntoken = abc"); !slices.Equal(got, []int{4}) {
		t.Errorf("a new line: %v", got)
	}
	if got := Lines(old, "intro\nsecret: two\nend"); !slices.Equal(got, []int{2}) {
		t.Errorf("a changed line: %v", got)
	}
}

func TestWithoutLeavesTheSafeLines(t *testing.T) {
	got := Without("alpha\npassword: hunter2\nbeta\n-----BEGIN PRIVATE KEY-----\nxyz\n-----END PRIVATE KEY-----\ngamma")
	if got != "alpha\nbeta\ngamma" {
		t.Errorf("without = %q", got)
	}
}

func TestConflictNamesLinesNotText(t *testing.T) {
	err := Conflict("a note", []int{2, 5})
	var ae *apperr.Error
	if !errors.As(err, &ae) || ae.Code != "secret_like_text" || ae.Kind != apperr.KindConflict || !slices.Equal(ae.Lines, []int{2, 5}) || !strings.Contains(ae.Message, "not in a note") {
		t.Fatalf("conflict = %+v", err)
	}
}

func TestImportProblemIsARowsProblemUnlessAllowed(t *testing.T) {
	if err := ImportProblem("note", "", "fine", false); err != nil {
		t.Errorf("a safe note: %v", err)
	}
	err := ImportProblem("note", "", "a\npassword: x1\nb\ntoken=abc", false)
	var ae *apperr.Error
	if !errors.As(err, &ae) || ae.Fields["note"] == "" || !strings.Contains(ae.Fields["note"], "Lines 2, 4 look like") || strings.Contains(ae.Fields["note"], "x1") {
		t.Fatalf("problem = %v", err)
	}
	if err := ImportProblem("note", "", "password: x1", true); err != nil {
		t.Errorf("an allowed note: %v", err)
	}
	if err := ImportProblem("note", "password: x1", "password: x1", false); err != nil {
		t.Errorf("a line that was there: %v", err)
	}
}
