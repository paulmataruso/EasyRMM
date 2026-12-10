//go:build integration

package database_test

import (
	"context"
	"go/ast"
	"go/parser"
	"go/token"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// Every table or view the server's own SQL names must exist once all migrations have run.
//
// rc.27 shipped a console that answered 500 on every open because the relay read hyperv_guests and no migration made it;
// the tests had created a stand-in table, which hid it. This test reads every string literal in the server's non-test Go
// code, takes the names after FROM, JOIN, INTO and UPDATE, and looks each one up in the migrated database. It is a
// text scan, so it skips what it cannot read as a plain name (a function call, a placeholder, a name built at run time)
// and the names a statement defines itself (WITH ... AS).
var (
	sqlStatement = regexp.MustCompile(`(?is)^\s*(select\s|insert\s+into\s|update\s+[a-z_.]+(?:\s+[a-z_]+)?\s+set\s|delete\s+from\s|with\s+[a-z_]+\s+as\s)`)
	sqlComment   = regexp.MustCompile(`(?m)--.*$`)
	sqlQuoted    = regexp.MustCompile(`'(?:[^']|'')*'`)
	// Forms where FROM or UPDATE is not followed by a table.
	sqlNoise    = regexp.MustCompile(`(?i)\bextract\s*\(\s*\w+\s+from\b|\bdistinct\s+from\b|\bfor\s+(?:no\s+key\s+)?update\b(?:\s+of\s+\w+)?|\bdo\s+update\b|\btrim\s*\([^)]*\bfrom\b|\bsubstring\s*\([^)]*\bfrom\b`)
	sqlCreate   = regexp.MustCompile(`(?i)\bcreate\s+(?:unlogged\s+)?(?:table|(?:materialized\s+)?view)\s+(?:if\s+not\s+exists\s+)?(?:public\.)?([a-z_][a-z0-9_]*)`)
	sqlTableRef = regexp.MustCompile(`(?i)\b(?:from|join|into|update)\s+(?:only\s+)?(?:public\.)?([a-z_][a-z0-9_]*)\b(\s*\()?`)
	sqlCTE      = regexp.MustCompile(`(?i)\b([a-z_][a-z0-9_]*)\s+as\s+(?:not\s+materialized\s+|materialized\s+)?\(`)
	sqlAlias    = regexp.MustCompile(`(?i)\b(?:as|unnest|generate_series|jsonb_[a-z_]+|json_[a-z_]+)\b`)
)

// Words that follow FROM, JOIN, INTO or UPDATE in SQL or in prose, and are not tables.
var sqlNotTables = map[string]bool{
	"select": true, "lateral": true, "only": true, "set": true, "the": true, "a": true, "an": true, "table": true, "values": true,
	"each": true, "this": true, "it": true, "now": true, "which": true, "that": true, "both": true, "one": true, "any": true,
	"every": true, "its": true, "no": true, "all": true, "ones": true, "rows": true, "row": true, "stdin": true, "stdout": true,
	"unnest": true, "generate_series": true, "current_setting": true, "pg_class": true, "pg_stat_activity": true,
	"information_schema": true, "pg_catalog": true, "pg_indexes": true, "pg_policies": true, "pg_tables": true, "pg_roles": true,
	"pg_extension": true, "pg_namespace": true, "pg_attribute": true, "pg_constraint": true, "pg_proc": true, "pg_trigger": true,
	// Tables of the winget source's own SQLite file (pkgindex), not of this database.
	"metadata": true, "packages": true,
	"pg_locks": true, "pg_database": true, "pg_stat_user_tables": true, "pg_stats": true, "pg_type": true,
}

func TestEverySQLTableExists(t *testing.T) {
	root := filepath.Join("..", "..") // the server module
	names := map[string][]string{}    // table name -> where it is used
	fset := token.NewFileSet()
	err := filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			switch d.Name() {
			case "testdata", "node_modules", "vendor":
				return fs.SkipDir
			}
			return nil
		}
		if !strings.HasSuffix(path, ".go") || strings.HasSuffix(path, "_test.go") {
			return nil
		}
		f, err := parser.ParseFile(fset, path, nil, 0)
		if err != nil {
			return err
		}
		ast.Inspect(f, func(n ast.Node) bool {
			lit, ok := n.(*ast.BasicLit)
			if !ok || lit.Kind != token.STRING {
				return true
			}
			s, err := strconv.Unquote(lit.Value)
			if err != nil || !sqlStatement.MatchString(s) {
				return true
			}
			s = sqlNoise.ReplaceAllString(sqlQuoted.ReplaceAllString(sqlComment.ReplaceAllString(s, ""), "''"), " ")
			own := map[string]bool{}
			for _, m := range sqlCTE.FindAllStringSubmatch(s, -1) {
				own[strings.ToLower(m[1])] = true
			}
			for _, m := range sqlTableRef.FindAllStringSubmatch(s, -1) {
				name := strings.ToLower(m[1])
				if m[2] != "" || own[name] || sqlNotTables[name] || sqlAlias.MatchString(name) || strings.HasPrefix(name, "pg_") {
					continue // a function call, a name the statement defines, or not a table
				}
				names[name] = append(names[name], fset.Position(lit.Pos()).String())
			}
			return true
		})
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if len(names) < 100 {
		t.Fatalf("the scan found only %d table names: it is not reading the server's SQL any more", len(names))
	}

	inst := testdb.New(t)
	ctx := context.Background()
	super, err := pgx.Connect(ctx, inst.SuperDSN)
	if err != nil {
		t.Fatal(err)
	}
	defer super.Close(ctx)
	rows, err := super.Query(ctx, `SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
		WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p', 'v', 'm', 'f')`)
	if err != nil {
		t.Fatal(err)
	}
	have := map[string]bool{}
	for rows.Next() {
		var n string
		if err := rows.Scan(&n); err != nil {
			t.Fatal(err)
		}
		have[n] = true
	}
	if err := rows.Err(); err != nil {
		t.Fatal(err)
	}
	// The log store keeps its tables in its own database, made by its own migrations.
	logMigs, err := filepath.Glob(filepath.Join(root, "internal", "logstore", "migrations", "*.sql"))
	if err != nil || len(logMigs) == 0 {
		t.Fatalf("the log store's migrations: %v", err)
	}
	logTables := map[string]bool{}
	for _, f := range logMigs {
		b, err := os.ReadFile(f)
		if err != nil {
			t.Fatal(err)
		}
		for _, m := range sqlCreate.FindAllStringSubmatch(string(b), -1) {
			logTables[strings.ToLower(m[1])] = true
		}
	}
	var missing []string
	for name, where := range names {
		if !have[name] && (!logTables[name] || !strings.Contains(where[0], "logstore")) {
			missing = append(missing, name+" (used at "+where[0]+")")
		}
	}
	sort.Strings(missing)
	for _, m := range missing {
		t.Errorf("the server's SQL names a table no migration creates: %s", m)
	}
}
