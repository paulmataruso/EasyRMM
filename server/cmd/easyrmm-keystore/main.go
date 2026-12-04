// Command easyrmm-keystore is the keystore process and its host commands
// (ADR-0081). `serve` runs in its own container with no network; the other
// commands run inside that container (docker compose exec keystore ...) and
// talk to the process over its admin socket, which the server container
// cannot reach.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"

	"golang.org/x/term"

	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/keystored"
)

// Version is set at build time.
var Version = "dev"

// Defaults, as the compose file lays the container out.
const (
	defaultDir         = "/var/lib/easyrmm-keystore"
	defaultSocket      = "/run/easyrmm-keystore/keystore.sock"
	defaultAdminSocket = "/run/keystore-admin/admin.sock"
	// defaultServerUID is the server image's nonroot user.
	defaultServerUID = 65532
)

func env(name, def string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return def
}

func main() {
	if err := run(os.Args[1:], os.Stdin, os.Stdout, os.Stderr); err != nil {
		fmt.Fprintln(os.Stderr, "easyrmm-keystore:", err)
		os.Exit(1)
	}
}

func run(args []string, in io.Reader, out, errOut io.Writer) error {
	if len(args) == 0 {
		return errors.New("a command is needed: serve, status, init, unseal, verify-recovery, new-version, restore, version")
	}
	switch args[0] {
	case "serve":
		return serve()
	case "version":
		_, _ = fmt.Fprintln(out, Version)
		return nil
	}
	h := &host{
		client: &keystore.Client{Path: env("EASYRMM_KEYSTORE_ADMIN_SOCKET", defaultAdminSocket), Timeout: 3 * time.Minute},
		in:     bufio.NewReader(in), inFile: in, out: out, errOut: errOut,
	}
	switch args[0] {
	case "status":
		return h.status(args[1:])
	case "init":
		return h.init(args[1:])
	case "unseal":
		return h.unseal()
	case "verify-recovery":
		return h.verifyRecovery(args[1:])
	case "new-version":
		return h.newVersion()
	case "restore":
		return h.restore(args[1:])
	}
	return fmt.Errorf("unknown command %q", args[0])
}

func serve() error {
	log := slog.New(slog.NewJSONHandler(os.Stderr, nil))
	if err := keystored.Harden(); err != nil {
		return err
	}
	serverUID, err := strconv.ParseUint(env("EASYRMM_KEYSTORE_SERVER_UID", strconv.Itoa(defaultServerUID)), 10, 32)
	if err != nil {
		return errors.New("EASYRMM_KEYSTORE_SERVER_UID is not a number")
	}
	ks, err := keystored.Open(keystored.Options{
		Dir: env("EASYRMM_KEYSTORE_DIR", defaultDir), Mode: os.Getenv("EASYRMM_KEYSTORE_MODE"), Log: log,
	})
	if err != nil {
		return err
	}
	defer ks.Close()
	// 0660: the keystore's user and the group the server container's user is
	// in; the peer-credential check then admits the server's user only.
	service, err := keystored.Listen(env("EASYRMM_KEYSTORE_SOCKET", defaultSocket), 0o660)
	if err != nil {
		return err
	}
	admin, err := keystored.Listen(env("EASYRMM_KEYSTORE_ADMIN_SOCKET", defaultAdminSocket), 0o600)
	if err != nil {
		return err
	}
	// The console may set the keystore up unless the operator keeps that at
	// the host (ADR-0081, amended 2026-11-30).
	consoleSetup := env("EASYRMM_KEYSTORE_CONSOLE_SETUP", "on") != "off"
	srv := &keystored.Server{KS: ks, ServiceUIDs: []uint32{uint32(serverUID)}, AdminUID: uint32(os.Getuid()), ConsoleSetup: consoleSetup, Log: log} //nolint:gosec // a uid
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	st := ks.Status()
	log.Info("keystore started", "version", Version, "state", st.State, "mode", st.Mode, "console_setup", consoleSetup)
	return srv.Serve(ctx, service, admin)
}

// host runs the commands a person types at the host.
type host struct {
	client *keystore.Client
	in     *bufio.Reader
	inFile io.Reader
	out    io.Writer
	errOut io.Writer
}

func (h *host) status(args []string) error {
	fs := flag.NewFlagSet("status", flag.ContinueOnError)
	quiet := fs.Bool("quiet", false, "print nothing; exit 0 when the keystore answers (sealed or not)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	st, err := h.client.Status(context.Background())
	if err != nil {
		return err
	}
	if *quiet {
		return nil
	}
	_, _ = fmt.Fprintf(h.out, "state: %s\nmode: %s\nprimary version: %d\nrecovery verified: %t\n", st.State, st.Mode, st.Primary, st.RecoveryVerified)
	for _, v := range st.Versions {
		_, _ = fmt.Fprintf(h.out, "  version %d: %s, open=%t, recovery verified=%t\n", v.Version, v.State, v.Open, v.RecoveryVerifiedAt != nil)
	}
	if st.Detail != "" {
		_, _ = fmt.Fprintln(h.out, "detail:", st.Detail)
	}
	return nil
}

// prompt reads a line without echo from the terminal. Secrets are never read
// from arguments or the environment, where they would be recorded.
func (h *host) prompt(label string) ([]byte, error) {
	_, _ = fmt.Fprint(h.errOut, label)
	if f, ok := h.inFile.(*os.File); ok && term.IsTerminal(int(f.Fd())) { //nolint:gosec // a file descriptor
		b, err := term.ReadPassword(int(f.Fd())) //nolint:gosec // a file descriptor
		_, _ = fmt.Fprintln(h.errOut)
		return b, err
	}
	// Not a terminal (tests, a pipe): one line.
	line, err := h.in.ReadString('\n')
	if err != nil && line == "" {
		return nil, err
	}
	return []byte(strings.TrimRight(line, "\r\n")), nil
}

func (h *host) init(args []string) error {
	fs := flag.NewFlagSet("init", flag.ContinueOnError)
	mode := fs.String("mode", "", "tpm or passphrase (default: tpm where the host has one, else passphrase; file only with EASYRMM_KEYSTORE_MODE=file)")
	generate := fs.Bool("generate", false, "passphrase mode: make a six-word passphrase for you instead of asking you to choose one")
	if err := fs.Parse(args); err != nil {
		return err
	}
	ctx := context.Background()
	if st, err := h.client.Status(ctx); err != nil {
		return err
	} else if st.State != keystore.StateUninitialised {
		return errors.New("the keystore is already initialized")
	}
	req := keystore.Request{Op: keystore.OpInit, Mode: *mode}
	if h.needsPassphrase(*mode) {
		p, err := h.newPassphrase(*generate)
		if err != nil {
			return err
		}
		req.Passphrase = p
	}
	r, err := h.client.Do(ctx, req)
	if err != nil {
		return err
	}
	_, _ = fmt.Fprintf(h.out, "\nThe recovery code. It is shown once and kept nowhere; without it and the bundle\n"+
		"the keystore cannot be restored after a lost TPM or host. Write it down now\n"+
		"and keep it away from the bundle and from the database backups.\n\n    %s\n\n", r.RecoveryCode)
	code, err := h.prompt("Type the recovery code again to prove you have it: ")
	if err != nil {
		return err
	}
	if _, err := h.client.Do(ctx, keystore.Request{Op: keystore.OpVerifyRecovery, Bundle: r.BundlePath, Code: code}); err != nil {
		return fmt.Errorf("the recovery was not proved, so the keystore wraps nothing yet: %w\n"+
			"Run: easyrmm-keystore verify-recovery --bundle %s", err, r.BundlePath)
	}
	_, _ = fmt.Fprintf(h.out, "Recovery verified.\nCopy the bundle to offline storage, apart from the code and from the database backups:\n"+
		"    %s (the keystore's state directory on the host: recovery/)\nThe keystore is ready.\n", r.BundlePath)
	return nil
}

// needsPassphrase mirrors the keystore's choice of mode, from the same
// container: passphrase when asked for, or when nothing else was and the
// host has no TPM.
func (h *host) needsPassphrase(mode string) bool {
	if mode == "" {
		mode = os.Getenv("EASYRMM_KEYSTORE_MODE")
	}
	switch mode {
	case keystore.ModePassphrase:
		return true
	case keystore.ModeTPM, keystore.ModeFile:
		return false
	}
	_, err := os.Stat(keystored.TPMDevice)
	return err != nil
}

func (h *host) unseal() error {
	p, err := h.prompt("Passphrase: ")
	if err != nil {
		return err
	}
	r, err := h.client.Do(context.Background(), keystore.Request{Op: keystore.OpUnseal, Passphrase: p})
	if err != nil {
		return err
	}
	_, _ = fmt.Fprintln(h.out, "Unsealed:", r.Status.State)
	return nil
}

func (h *host) verifyRecovery(args []string) error {
	fs := flag.NewFlagSet("verify-recovery", flag.ContinueOnError)
	path := fs.String("bundle", "", "the recovery bundle file (kek-v<N>.bundle)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *path == "" {
		return errors.New("--bundle is needed")
	}
	code, err := h.prompt("Recovery code: ")
	if err != nil {
		return err
	}
	r, err := h.client.Do(context.Background(), keystore.Request{Op: keystore.OpVerifyRecovery, Bundle: *path, Code: code})
	if err != nil {
		return err
	}
	_, _ = fmt.Fprintf(h.out, "Recovery of KEK version %d verified.\n", r.Version)
	return nil
}

// restore gives the keystore its keys back from a recovery file (or one
// recovery bundle) and the recovery code, under a protection chosen as init
// chooses it. Where the keystore is set up and only cannot open (a lost
// passphrase, a TPM whose policy changed) its own bundles serve and no file
// is needed. A recovery file that carries its code is not asked for one.
func (h *host) restore(args []string) error {
	fs := flag.NewFlagSet("restore", flag.ContinueOnError)
	path := fs.String("file", "", "the recovery file, or a recovery bundle, at a path this container sees (the state directory); not needed where the keystore is set up and cannot open")
	mode := fs.String("mode", "", "tpm or passphrase (default: tpm where the host has one, else passphrase; file only with EASYRMM_KEYSTORE_MODE=file)")
	generate := fs.Bool("generate", false, "passphrase mode: make a six-word passphrase for you instead of asking you to choose one")
	versions := fs.String("versions", "", "restore only these KEK versions, for example 2,3; the others are listed as lost and their keys stay unreadable")
	partial := fs.Bool("partial", false, "restore every KEK version a bundle can be found for and list the rest as lost, instead of refusing")
	if err := fs.Parse(args); err != nil {
		return err
	}
	var want []int
	for _, f := range strings.Split(*versions, ",") {
		if f = strings.TrimSpace(f); f == "" {
			continue
		}
		n, err := strconv.Atoi(f)
		if err != nil || n < 1 {
			return fmt.Errorf("--versions: %q is not a KEK version number", f)
		}
		want = append(want, n)
	}
	ctx := context.Background()
	st, err := h.client.Status(ctx)
	if err != nil {
		return err
	}
	switch {
	case st.State == keystore.StateUnsealed && len(st.LostVersions) == 0:
		return errors.New("the keystore is open: there is nothing to restore")
	case st.State == keystore.StateUnsealed && *path == "":
		return fmt.Errorf("--file is needed: key version(s) %v are lost and only a recovery file that has them brings them back", st.LostVersions)
	case st.State == keystore.StateUninitialised && *path == "":
		return errors.New("--file is needed: this keystore was never set up here")
	}
	req := keystore.Request{Op: keystore.OpRestore, Mode: *mode, Versions: want, Partial: *partial}
	if *path != "" {
		if req.File, err = os.ReadFile(*path); err != nil {
			return err
		}
		var in struct {
			RecoveryCode string `json:"recoveryCode"`
		}
		if json.Unmarshal(req.File, &in) == nil && in.RecoveryCode != "" {
			req.Code = []byte(in.RecoveryCode)
		}
	}
	if len(req.Code) == 0 {
		if req.Code, err = h.prompt("Recovery code: "); err != nil {
			return err
		}
	}
	if st.State != keystore.StateUnsealed && h.needsPassphrase(*mode) {
		if req.Passphrase, err = h.newPassphrase(*generate); err != nil {
			return err
		}
	}
	r, err := h.client.Do(ctx, req)
	if err != nil {
		return err
	}
	_, _ = fmt.Fprintf(h.out, "Restored: the keystore is %s, protected by %s, with %d key version(s).\n", r.Status.State, r.Status.Mode, len(r.Status.Versions))
	if lost := r.Status.LostVersions; len(lost) > 0 {
		_, _ = fmt.Fprintf(h.out, "Not restored: key version(s) %v. What they wrap cannot be read until a restore brings them; "+
			"the console shows which organizations that touches.\n", lost)
	}
	return nil
}

// newPassphrase gets the passphrase for a new protection: typed twice, or,
// with generate, six words from the EFF large list that the person writes down
// and types back once to show they have them.
func (h *host) newPassphrase(generate bool) ([]byte, error) {
	if generate {
		p, err := keystore.GeneratePassphrase(0)
		if err != nil {
			return nil, err
		}
		_, _ = fmt.Fprintf(h.out, "\nThe passphrase. It unseals the keystore after each start and is kept nowhere. Write it down now.\n\n    %s\n\n", p)
		again, err := h.prompt("Type the passphrase again to prove you have it: ")
		if err != nil {
			return nil, err
		}
		if string(again) != p {
			return nil, errors.New("that is not the passphrase shown")
		}
		return again, nil
	}
	p1, err := h.prompt("Choose a passphrase of at least 16 characters, or run again with --generate for a six-word one (it unseals the keystore after each start): ")
	if err != nil {
		return nil, err
	}
	p2, err := h.prompt("Again: ")
	if err != nil {
		return nil, err
	}
	if string(p1) != string(p2) {
		return nil, errors.New("the two passphrases differ")
	}
	return p1, nil
}

func (h *host) newVersion() error {
	r, err := h.client.Do(context.Background(), keystore.Request{Op: keystore.OpNewVersion})
	if err != nil {
		return err
	}
	_, _ = fmt.Fprintf(h.out, "KEK version %d made. It wraps nothing until its recovery is verified:\n    easyrmm-keystore verify-recovery --bundle %s\n", r.Version, r.BundlePath)
	return nil
}
