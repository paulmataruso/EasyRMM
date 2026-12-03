//go:build integration

package main

import (
	"bytes"
	"context"
	"io"
	"log/slog"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/config"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
)

// TestIncidentCommand: what the host says happened to the server, checked as the person typing it would see it.
func TestIncidentCommand(t *testing.T) {
	var out, errs bytes.Buffer
	cmd := func(args ...string) int {
		out.Reset()
		errs.Reset()
		return incidentCommand(args, &out, &errs)
	}
	for name, tc := range map[string]struct {
		args []string
		code int
		says string
	}{
		"no incident":                   {nil, 2, "usage: easyrmm-server incident restored"},
		"an incident that is not known": {[]string{"burned"}, 2, "usage: easyrmm-server incident restored"},
		"a flag that is not one":        {[]string{"restored", "--bogus"}, 2, "bogus"},
		"help":                          {[]string{"restored", "-h"}, 0, "when the restore happened"},
		"a time that is not one":        {[]string{"restored", "--at", "yesterday"}, 2, "RFC 3339"},
	} {
		if got := cmd(tc.args...); got != tc.code || !strings.Contains(errs.String(), tc.says) {
			t.Errorf("%s: %d %q", name, got, errs.String())
		}
	}
	// A configuration that does not load.
	t.Setenv("EASYRMM_PUBLIC_URL", "")
	t.Setenv("EASYRMM_SECRET_KEY", "")
	if got := cmd("restored"); got != 1 || !strings.Contains(errs.String(), "configuration error") {
		t.Errorf("invalid configuration: %d %q", got, errs.String())
	}

	setEnv(t)
	if got := cmd("restored"); got != 0 {
		t.Fatalf("restored: %d %q", got, errs.String())
	}
	if got := cmd("restored", "--at", "2026-11-27T12:00:00Z"); got != 0 {
		t.Fatalf("restored at a time: %d %q", got, errs.String())
	}
	// Through run, as the image's users call it.
	if got := run([]string{"incident"}); got != 2 {
		t.Errorf("run incident: %d", got)
	}
}

// TestJobKeyCommand: the host's way of looking at and rotating the job key.
func TestJobKeyCommand(t *testing.T) {
	t.Setenv("EASYRMM_PUBLIC_URL", "")
	t.Setenv("EASYRMM_SECRET_KEY", "")
	var out, errs bytes.Buffer
	if got := jobKeyCommand([]string{"status"}, &out, &errs); got != 1 || !strings.Contains(errs.String(), "configuration error") {
		t.Fatalf("invalid configuration: %d %q", got, errs.String())
	}

	setEnv(t)
	run := func(args ...string) int {
		out.Reset()
		errs.Reset()
		return jobKeyCommand(args, &out, &errs)
	}
	for name, args := range map[string][]string{
		"nothing":                             nil,
		"a command that is not one":           {"bogus"},
		"a flag that is not one":              {"status", "--bogus"},
		"rotate with no reason":               {"rotate"},
		"status with an argument":             {"status", "extra"},
		"forget with no generation":           {"forget"},
		"forget a generation that is not one": {"forget", "abc"},
		"recover generation zero":             {"recover", "0"},
	} {
		if got := run(args...); got != 2 {
			t.Errorf("%s: %d %q", name, got, errs.String())
		}
	}
	// A database that has no ring yet (the server has never started on it) has no keys to list: the command migrates it
	// and says nothing.
	if got := run("status"); got != 0 || out.Len() != 0 {
		t.Fatalf("status before any key: %d %q %q", got, out.String(), errs.String())
	}
	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	db, err := database.Open(context.Background(), cfg.DatabaseURL, database.PoolOptions{MaxConns: 2})
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	sealer, err := secrets.NewSealer(cfg.SecretKeys...)
	if err != nil {
		t.Fatal(err)
	}
	ring, err := jobkeys.Open(context.Background(), db, sealer, slog.New(slog.NewTextHandler(io.Discard, nil)), jobkeys.Options{})
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = ring.Remove(context.Background()) }()
	if got := run("status"); got != 0 || !strings.Contains(out.String(), "initial") || !strings.Contains(out.String(), "cut over to") {
		t.Fatalf("status: %d %q %q", got, out.String(), errs.String())
	}
	if got := run("rotate", "--reason", "planned"); got != 0 || !strings.Contains(out.String(), "Started a rotation: generation") {
		t.Fatalf("rotate: %d %q %q", got, out.String(), errs.String())
	}
	if got := run("rotate", "--reason", "planned"); got != 1 {
		t.Errorf("a second rotation: %d %q", got, errs.String())
	}
	if got := run("finish"); got != 1 {
		t.Errorf("finish with no backup: %d %q", got, errs.String())
	}
	if got := run("finish", "--backup-taken", "--now"); got != 0 || !strings.Contains(out.String(), "Cut over to generation") {
		t.Fatalf("finish: %d %q %q", got, out.String(), errs.String())
	}
	if got := run("forget", "99"); got != 1 {
		t.Errorf("forget a generation that is not there: %d %q", got, errs.String())
	}
	if got := run("recover", "99"); got != 1 {
		t.Errorf("recover a generation that is not there: %d %q", got, errs.String())
	}
	if got := run("replace-lost"); got != 0 && got != 1 {
		t.Errorf("replace-lost: %d %q", got, errs.String())
	}
}
