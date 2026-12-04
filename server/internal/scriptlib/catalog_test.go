package scriptlib

import (
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

var updateCatalog = flag.Bool("update-catalog", false, "rewrite docs/operations/script-library.md from the library")

const catalogFile = "../../../docs/operations/script-library.md"

// catalog is the operator's page of what the library holds, written from
// the library so that it cannot say anything else.
func catalog(scripts []Script) string {
	var b strings.Builder
	count := map[string]int{}
	for _, s := range scripts {
		count[s.Platform]++
	}
	b.WriteString("# The built-in script library\n\n")
	b.WriteString("<!-- Generated from server/internal/scriptlib/library by\n")
	b.WriteString("     go test ./server/internal/scriptlib/ -run TestCatalog -update-catalog\n")
	b.WriteString("     Do not edit by hand. -->\n\n")
	fmt.Fprintf(&b, "EasyRMM ships with %d scripts for everyday administration: %d for Windows and %d for\n", len(scripts), count[Windows], count[Linux])
	b.WriteString("Linux. They are in the console's **Scripts** module beside your own, marked *Built-in*;\n")
	b.WriteString("[Scripts and jobs](scripts-and-jobs.md#the-built-in-library) says how they are used. A\n")
	b.WriteString("built-in script cannot be edited: **Duplicate** makes a copy that is yours.\n\n")
	b.WriteString("Every script runs as the agent runs any script: as SYSTEM on Windows and as root on\n")
	b.WriteString("Linux, with no user signed in. The **Effect** column says what a script does to the\n")
	b.WriteString("computer:\n\n")
	b.WriteString("| Effect | Meaning |\n|---|---|\n")
	b.WriteString("| Reads | It reports and changes nothing. |\n")
	b.WriteString("| Checks | It reports, changes nothing, and the run fails (exit code 1) when it finds the problem it looks for: use it in a schedule to be told. |\n")
	b.WriteString("| Changes | It changes the computer; its description says exactly what. *Dry run* means it takes `-WhatIf` (`--dry-run` on Linux) and then only says what it would do. |\n\n")
	b.WriteString("Arguments go in the Run dialog one per line: the name on one line and its value on the\n")
	b.WriteString("next. A script's description in the console lists its arguments and their defaults.\n\n")
	b.WriteString("No built-in script, except Install Chocolatey, runs code from the internet; none turns\n")
	b.WriteString("protection off, reads or sets passwords and keys, clears logs, or installs operating\n")
	b.WriteString("system updates\n")
	b.WriteString("([ADR-0094](../architecture/adr/0094-the-built-in-script-library.md)).\n")
	for _, platform := range []string{Windows, Linux} {
		title := "Windows"
		if platform == Linux {
			title = "Linux"
		}
		fmt.Fprintf(&b, "\n## %s\n", title)
		for _, category := range Categories {
			var rows []Script
			for _, s := range scripts {
				if s.Platform == platform && s.Category == category {
					rows = append(rows, s)
				}
			}
			if len(rows) == 0 {
				continue
			}
			fmt.Fprintf(&b, "\n### %s\n\n", category)
			b.WriteString("| Script | Effect | What it does |\n|---|---|---|\n")
			for _, s := range rows {
				effect := map[string]string{EffectRead: "Reads", EffectCheck: "Checks", EffectChange: "Changes"}[s.Effect]
				if s.DryRun {
					effect += ", dry run"
				}
				what := s.Summary
				if s.Requires != "" {
					what += " Needs: " + s.Requires
				}
				fmt.Fprintf(&b, "| %s | %s | %s |\n", cell(s.Name), effect, cell(what))
			}
		}
	}
	return b.String()
}

// cell keeps text inside a table's cell.
func cell(text string) string {
	return strings.ReplaceAll(strings.ReplaceAll(text, "|", "\\|"), "\n", " ")
}

// The operator's catalog page says what the library holds.
func TestCatalog(t *testing.T) {
	scripts, err := load(files, "library")
	if err != nil {
		t.Fatal(err)
	}
	want := catalog(scripts)
	if *updateCatalog {
		if err := os.WriteFile(filepath.FromSlash(catalogFile), []byte(want), 0o644); err != nil {
			t.Fatal(err)
		}
		return
	}
	have, err := os.ReadFile(filepath.FromSlash(catalogFile))
	if err != nil {
		t.Fatalf("%v (write it with: go test ./server/internal/scriptlib/ -run TestCatalog -update-catalog)", err)
	}
	if string(have) != want {
		t.Errorf("%s is not what the library holds; write it again with: go test ./server/internal/scriptlib/ -run TestCatalog -update-catalog", catalogFile)
	}
}

// The categories of a platform are listed in the library's order, and the
// rows of a category in the order of their keys.
func TestCatalogOrder(t *testing.T) {
	page := catalog([]Script{
		{Platform: Windows, Entry: Entry{Key: "win.b.two", Name: "Two", Category: "Network", Effect: EffectChange, DryRun: true, Summary: "Does | two.", Requires: "A thing."}},
		{Platform: Windows, Entry: Entry{Key: "win.a.one", Name: "One", Category: "Hardware", Effect: EffectCheck, Summary: "Does one."}},
		{Platform: Linux, Entry: Entry{Key: "linux.a.one", Name: "One", Category: "Network", Effect: EffectRead, Summary: "Does one."}},
	})
	hardware, network, linux := strings.Index(page, "### Hardware"), strings.Index(page, "### Network"), strings.Index(page, "## Linux")
	if hardware < 0 || network < hardware || linux < network {
		t.Errorf("order: Hardware %d, Network %d, Linux %d", hardware, network, linux)
	}
	for _, row := range []string{"| Two | Changes, dry run | Does \\| two. Needs: A thing. |", "| One | Checks | Does one. |", "| One | Reads | Does one. |", "3 scripts for everyday administration: 2 for Windows and 1 for"} {
		if !strings.Contains(page, row) {
			t.Errorf("the page lacks %q:\n%s", row, page)
		}
	}
}
