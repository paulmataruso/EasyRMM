package app

import (
	"go/ast"
	"go/parser"
	"go/token"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/capture"
	"github.com/paulmataruso/easyrmm/server/migrations"
)

// Several migrations rewrite the jobs.kind check; the newest one must list every kind the server can create, or a branch's
// migration drops a kind another branch added. This reads the newest rewrite and every job kind constant.
func TestJobKindConstraintListsEveryJobKind(t *testing.T) {
	entries, err := migrations.FS.ReadDir(".")
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, e := range entries {
		if strings.HasSuffix(e.Name(), ".sql") {
			names = append(names, e.Name())
		}
	}
	sort.Strings(names)
	listRE := regexp.MustCompile(`ADD CONSTRAINT (jobs_kind_check|jobs_native_kind) CHECK \(\(?kind IN \(([^)]*)\)`)
	latest := map[string][]string{}
	for _, n := range names {
		b, err := migrations.FS.ReadFile(n)
		if err != nil {
			t.Fatal(err)
		}
		up := strings.SplitN(string(b), "-- +goose Down", 2)[0]
		for _, m := range listRE.FindAllStringSubmatch(up, -1) {
			var kinds []string
			for _, k := range strings.Split(m[2], ",") {
				kinds = append(kinds, strings.Trim(strings.TrimSpace(k), "'"))
			}
			latest[m[1]] = kinds
		}
	}
	allowed := map[string]bool{}
	for _, k := range latest["jobs_kind_check"] {
		allowed[k] = true
	}
	if len(allowed) == 0 {
		t.Fatal("no migration rewrites jobs_kind_check")
	}
	native := map[string]bool{}
	for _, k := range latest["jobs_native_kind"] {
		native[k] = true
		if !allowed[k] {
			t.Errorf("native kind %q is not in jobs_kind_check", k)
		}
	}

	// Every Kind constant of the jobs package that is a job kind (the Kind*Filter names are query filters), and the kinds
	// other packages own.
	kinds := map[string]string{"capture.KindPacketCapture": capture.KindPacketCapture}
	fset := token.NewFileSet()
	files, _ := filepath.Glob("../jobs/*.go")
	for _, f := range files {
		if strings.HasSuffix(f, "_test.go") {
			continue
		}
		file, err := parser.ParseFile(fset, f, nil, 0)
		if err != nil {
			t.Fatal(err)
		}
		for _, d := range file.Decls {
			gd, ok := d.(*ast.GenDecl)
			if !ok || gd.Tok != token.CONST {
				continue
			}
			for _, sp := range gd.Specs {
				vs := sp.(*ast.ValueSpec)
				for i, id := range vs.Names {
					if !strings.HasPrefix(id.Name, "Kind") || strings.HasPrefix(id.Name, "KindFilter") || i >= len(vs.Values) {
						continue
					}
					if bl, ok := vs.Values[i].(*ast.BasicLit); ok && bl.Kind == token.STRING {
						v, _ := strconv.Unquote(bl.Value)
						kinds["jobs."+id.Name] = v
					}
				}
			}
		}
	}
	if len(kinds) < 10 {
		t.Fatalf("found only %d job kind constants", len(kinds))
	}
	for name, v := range kinds {
		if !allowed[v] {
			t.Errorf("%s (%q) is not in the newest jobs_kind_check", name, v)
		}
	}
}
