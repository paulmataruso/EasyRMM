package hyperv

import (
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	hypervmod "github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv"
)

// journalStarts are the calls in a starting script's body after which a journal entry may exist.
var journalStarts = regexp.MustCompile(`Start-HvOperation |Remove-VmAndFiles |Remove-OldCopy |Invoke-ImportCheck |New-InstallJournal `)

// notOnlyBeforeStart are codes a body gives before its journal write that are not on the list: command_failed is also
// given after the write (a runner step, a script that runs its own steps), so on the list it could not be told apart.
// The script's notStarted flag settles the refusals that come before the write.
var notOnlyBeforeStart = []string{"command_failed"}

// Every refusal a starting script's body gives before its journal write is on notStartedCodes, so a result without the
// script's notStarted flag (one stored by an earlier release) settles too. The test sees only the literal
// Stop-With '<code>' calls of the bodies, above the call that starts the journal. It does not see codes from library
// functions or from a variable; the flag covers those.
func TestBodyRefusalsBeforeTheJournalAreNotStartedCodes(t *testing.T) {
	stop := regexp.MustCompile(`Stop-With '([a-z0-9_]+)'`)
	seen := 0
	for _, a := range hypervmod.Actions() {
		if a.Operation == "" {
			continue
		}
		name := strings.TrimPrefix(a.Name, "hyperv.")
		files, err := filepath.Glob(filepath.Join("..", "winmod", "hyperv", "*", "src", name+".body"))
		if err != nil || len(files) != 1 {
			t.Fatalf("%s: body not found: %v %v", a.Name, files, err)
		}
		body, err := os.ReadFile(files[0])
		if err != nil {
			t.Fatal(err)
		}
		// The last call: a helper above the body may name one of these too.
		calls := journalStarts.FindAllIndex(body, -1)
		if calls == nil {
			t.Errorf("%s: no call that starts the journal was found; add it to journalStarts", a.Name)
			continue
		}
		seen++
		for _, m := range stop.FindAllSubmatch(body[:calls[len(calls)-1][0]], -1) {
			if code := string(m[1]); !slices.Contains(notStartedCodes, code) && !slices.Contains(notOnlyBeforeStart, code) {
				t.Errorf("%s: %q is refused before the journal write and is not in notStartedCodes", a.Name, code)
			}
		}
	}
	if seen == 0 {
		t.Fatal("no operation action was checked")
	}
}
