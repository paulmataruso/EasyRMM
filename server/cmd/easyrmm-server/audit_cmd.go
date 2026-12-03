package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/app"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/config"
)

// auditCommand is the audit log's restore commands (ADR-0062). Each connects
// as the database's owner and runs with every appender stopped:
//
//	docker compose run --rm --no-deps server audit head
//	docker compose run --rm --no-deps server audit restored [--discarded ID:HASH] [--resumes-after ID] [--force]
//	docker compose run --rm --no-deps server audit stop-forwarding
func auditCommand(args []string, stdout, stderr io.Writer) int {
	const usage = "usage: easyrmm-server audit head | restored [--discarded <id>:<hash>|<id>:none] [--resumes-after <id>] [--force] | stop-forwarding"
	if len(args) == 0 {
		fmt.Fprintln(stderr, usage)
		return 2
	}
	sub := args[0]
	switch sub {
	case "head", "restored", "stop-forwarding":
	default:
		fmt.Fprintln(stderr, usage)
		return 2
	}
	fs := flag.NewFlagSet("audit "+sub, flag.ContinueOnError)
	fs.SetOutput(stderr)
	var discarded string
	var resumes int64 = -1
	var force bool
	if sub == "restored" {
		fs.StringVar(&discarded, "discarded", "", "the discarded database's head, as `audit head` prints it")
		fs.Int64Var(&resumes, "resumes-after", -1, "the restored head's ID, when records were appended after the restore")
		fs.BoolVar(&force, "force", false, "accept a discarded ID far ahead of the database's clock")
	}
	if err := fs.Parse(args[1:]); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return 0
		}
		return 2
	}
	if fs.NArg() > 0 {
		fmt.Fprintf(stderr, "audit %s: unexpected argument %q\n", sub, fs.Arg(0))
		return 2
	}
	opts := audit.RestoredOptions{Force: force}
	if discarded != "" {
		h, err := audit.ParseHead(discarded)
		if err != nil {
			fmt.Fprintf(stderr, "audit restored: --discarded: %v\n", err)
			return 2
		}
		opts.Discarded = &h
	}
	if resumes >= 0 {
		opts.ResumesAfter = &resumes
	}
	cfg, err := config.Load()
	if err != nil {
		fmt.Fprintf(stderr, "configuration error:\n%v\n", err)
		return 1
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	ctx, cancel := context.WithTimeout(ctx, time.Minute)
	defer cancel()
	switch sub {
	case "head":
		err = app.AuditHead(ctx, cfg, stdout)
	case "restored":
		err = app.AuditRestored(ctx, cfg, opts, stdout)
	default:
		err = app.AuditStopForwarding(ctx, cfg, stdout)
	}
	if err != nil {
		fmt.Fprintf(stderr, "audit %s: %v\n", sub, err)
		return 1
	}
	return 0
}
