package linuxfw

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// An rc.15 computer: the module's rules sit in "inet easyrmm", next to the
// hardening step's own rules. Handles 4 and 5 are the module's.
const fakeOldSharedNFT = `
case "$*" in
  "list tables") echo "table inet easyrmm" ;;
  "-a list table inet easyrmm")
cat <<'EOT'
table inet easyrmm { # handle 1
	chain input { # handle 1
		type filter hook input priority filter; policy accept;
		tcp dport 8081 accept comment "easyrmm:0123456789ab web" # handle 4
		ct state established,related accept # handle 2
		meta l4proto tcp ct state new drop # handle 3
		udp dport 5353 accept comment "easyrmm:ba9876543210" # handle 5
	}
}
EOT
;;
  "list table inet easyrmm") cat "$FAKE_LEFT" ;;
  "-f "*) cat "$2" >> "$FAKE_LOG.loaded" ;;
esac
exit 0`

func migrateSandbox(t *testing.T, left string) *sandbox {
	t.Helper()
	sb := newSandbox(t, map[string]string{"nft": fakeOldSharedNFT})
	f := filepath.Join(sb.dir, "left.nft")
	if err := os.WriteFile(f, []byte(left), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("FAKE_LEFT", f)
	return sb
}

func TestScriptNFTMigratesTheSharedTable(t *testing.T) {
	// Hardening's rules stay in "inet easyrmm"; only the module's two move.
	sb := migrateSandbox(t, "table inet easyrmm {\n\tchain input {\n\t\ttype filter hook input priority filter; policy accept;\n\t\tct state established,related accept\n\t}\n}\n")
	if err := os.WriteFile(filepath.Join(sb.dir, "hardening.nft"), []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	r, calls := sb.run("rules")
	if !r.OK {
		t.Fatalf("%+v", r)
	}
	loaded, _ := os.ReadFile(sb.log + ".loaded")
	for _, want := range []string{
		`add rule inet easyrmm_fw input tcp dport 8081 accept comment "easyrmm:0123456789ab web"`,
		`add rule inet easyrmm_fw input udp dport 5353 accept comment "easyrmm:ba9876543210"`,
	} {
		if !strings.Contains(string(loaded), want) {
			t.Errorf("missing %q in\n%s", want, loaded)
		}
	}
	if strings.Contains(string(loaded), "established") || strings.Contains(string(loaded), "drop") {
		t.Errorf("hardening rules moved:\n%s", loaded)
	}
	for _, want := range []string{"nft delete rule inet easyrmm input handle 4", "nft delete rule inet easyrmm input handle 5"} {
		if !strings.Contains(calls, want) {
			t.Errorf("missing %q in\n%s", want, calls)
		}
	}
	for _, bad := range []string{"handle 2", "handle 3", "delete table inet easyrmm\n"} {
		if strings.Contains(calls, bad) {
			t.Errorf("hardening's table was touched (%q):\n%s", bad, calls)
		}
	}
}

func TestScriptNFTMigrationDropsTheEmptyOldTable(t *testing.T) {
	// No hardening: the old table is the module's alone, so it goes once empty.
	sb := migrateSandbox(t, "table inet easyrmm {\n\tchain input {\n\t\ttype filter hook input priority -10; policy accept;\n\t}\n}\n")
	r, calls := sb.run("rules")
	if !r.OK || !strings.Contains(calls, "nft delete table inet easyrmm\n") {
		t.Fatalf("%+v\n%s", r, calls)
	}
}

func TestScriptNFTMigrationKeepsTheOldRulesWhenTheLoadFails(t *testing.T) {
	sb := migrateSandbox(t, "table inet easyrmm {\n}\n")
	sb.fake("nft", strings.Replace(fakeOldSharedNFT, `"-f "*) cat "$2" >> "$FAKE_LOG.loaded" ;;`, `"-f "*) exit 1 ;;`, 1))
	r, calls := sb.run("rules")
	if !r.OK || strings.Contains(calls, "nft delete") {
		t.Fatalf("rules lost: %+v\n%s", r, calls)
	}
}

func TestScriptNFTNewRulesGoToTheModulesOwnTable(t *testing.T) {
	sb := newSandbox(t, map[string]string{"nft": fakeNFT})
	r, calls := sb.run("rule_add", "r-action=allow", "r-dir=in", "r-proto=tcp", "r-port=8081")
	if !r.OK || !strings.Contains(calls, "inet easyrmm_fw input") || strings.Contains(calls, "inet easyrmm input") {
		t.Fatalf("%+v\n%s", r, calls)
	}
}
