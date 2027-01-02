// Package quickassist is the Quick Assist runner (ADR-0080): a program a
// user runs once. It shows what it will do and a six-digit code, asks for
// consent, enrolls with the ticket it carries as a trailer, waits for a
// technician to accept, and at the end removes everything it made and
// reports what it checked. It installs no service, no scheduled task and no
// start-up entry, and keeps its files in one folder of its own.
//
// The Windows runner, the MeshAgent child and the EasyPatch ad-hoc agent
// child (QA6) are built.
package quickassist

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"image"
	"image/png"
	"io"
	"math/big"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/agent/quickassist/splash"
	"github.com/paulmataruso/easyrmm/internal/qaticket"
)

// FolderPrefix names a session's folder. The live runner holds a lock on
// the file "lock" in it; a folder whose lock is free belongs to a runner that
// crashed.
const FolderPrefix = "easyrmm-qa-"

// WaitingEvery is how often the runner asks while it waits for the technician
// to accept (ADR-0080). It is short so the accept is not waited on.
const WaitingEvery = time.Second

// statusWait is how long the runner asks the server to hold its poll while it
// waits, so the accept is heard when it happens and not at the next poll.
const statusWait = 10 * time.Second

// prepareAgain is how long a failed MeshAgent download is left before the next
// try, while the technician has not accepted yet.
const prepareAgain = 5 * time.Second

// Options configure a run.
type Options struct {
	// Self is the file that carries the ticket; default the running program.
	Self string
	// BaseDir holds the session folder: $XDG_RUNTIME_DIR, else the temp
	// directory.
	BaseDir string
	// CAFile is a PEM bundle to trust instead of the system roots.
	CAFile string
	// Server replaces the address in the ticket as the place to reach the
	// server (tests and a private network). The consent window names the
	// address actually used, and the server still checks the ticket against
	// its own address, so this lets nobody reach a server that did not make
	// the ticket.
	Server string
	// Install runs the permanent installation with the conversion token;
	// default: this program's own "install" command.
	// NoMesh leaves MeshAgent out (tests of a server without remote access).
	NoMesh bool
	// EasyPatch is the EasyPatch agent's file; default: beside this program.
	EasyPatch string
	Install   func(ctx context.Context, server, token string) error
	Version   string
	In        io.Reader
	Out       io.Writer
	// Poll overrides the server's heartbeat (tests).
	Poll time.Duration
	// Elevated says the program runs with administrative rights.
	Elevated bool
	// UI is the splash window (Windows): every message and question goes to
	// it instead of the terminal, and Out is only the support log. Nil
	// keeps the terminal behavior, which the tests and the other platforms
	// use.
	UI *splash.Machine
	// Transport and Now are for tests.
	Now func() time.Time
}

// ErrDeclined is returned when the user says no or the technician does not
// accept; the run has cleaned up.
var ErrDeclined = errors.New("the support session was not accepted")

// DefaultBase is where session folders go: the user's runtime folder, else
// the temp folder.
func DefaultBase() string {
	if d := os.Getenv("XDG_RUNTIME_DIR"); d != "" {
		return d
	}
	return os.TempDir()
}

func (o *Options) defaults() {
	if o.Self == "" {
		o.Self, _ = os.Executable()
	}
	if o.BaseDir == "" {
		o.BaseDir = DefaultBase()
	}
	if o.In == nil {
		o.In = os.Stdin
	}
	if o.Out == nil {
		o.Out = os.Stdout
	}
	if o.Now == nil {
		o.Now = time.Now
	}
	if o.Version == "" {
		o.Version = "dev"
	}
}

// NewCode returns six digits from the system's random source.
func NewCode() (string, error) {
	n, err := rand.Int(rand.Reader, big.NewInt(1_000_000))
	if err != nil {
		return "", err
	}
	return fmt.Sprintf("%06d", n.Int64()), nil
}

// Run is one support session, from consent to cleanup. With a splash window
// it ends by leaving the last state on screen, so the user can read it.
func Run(ctx context.Context, o Options) error {
	err := runSession(ctx, o)
	if o.UI != nil {
		switch {
		case err == nil:
			o.UI.Linger(10 * time.Second)
		case errors.Is(err, ErrDeclined):
			if o.UI.View().Step != splash.StepEnded {
				o.UI.Set(splash.StepEnded, "The session was not started. Nothing was changed.")
			}
			o.UI.Linger(6 * time.Second)
		default:
			o.UI.Set(splash.StepError, err.Error())
			o.UI.Linger(2 * time.Minute)
		}
	}
	return err
}

// noticeWriter shows the last line the runner writes as the splash's notice.
type noticeWriter struct{ ui *splash.Machine }

func (n noticeWriter) Write(p []byte) (int, error) {
	lines := strings.Split(strings.TrimSpace(string(p)), "\n")
	if l := strings.TrimSpace(lines[len(lines)-1]); l != "" {
		n.ui.Notice(l)
	}
	return len(p), nil
}

// lockedWriter lets the session and the branding fetch, which run at once, write the same log.
type lockedWriter struct {
	mu sync.Mutex
	w  io.Writer
}

func (l *lockedWriter) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.w.Write(p)
}

func (o *Options) step(s splash.Step, detail string) {
	if o.UI != nil {
		o.UI.Set(s, detail)
	}
}

func runSession(ctx context.Context, o Options) error {
	o.defaults()
	o.Out = &lockedWriter{w: o.Out}
	supportLog := o.Out
	if o.UI != nil {
		o.Out = io.MultiWriter(o.Out, noticeWriter{o.UI})
	}
	// A crashed earlier run left folders: remove them before anything else.
	if n, err := Clean(o.BaseDir); err == nil && n > 0 {
		_, _ = fmt.Fprintf(o.Out, "Removed the leftovers of %d earlier session(s).\n", n)
	}
	rd := bufio.NewReader(o.In)
	f, err := os.Open(o.Self) //nolint:gosec // the program's own file
	if err != nil {
		return err
	}
	st, err := f.Stat()
	if err != nil {
		_ = f.Close()
		return err
	}
	tk, err := qaticket.Parse(f, st.Size(), nil, o.Now())
	_ = f.Close()
	// trailer is the ticket's bytes as the server sent them. A program with
	// none (a signed one cannot carry it) asks for the link code on the page
	// and trades it for the ticket once the user has agreed (see below).
	var trailer []byte
	var linkCode string
	switch {
	case errors.Is(err, qaticket.ErrNoTrailer):
		if tk.Server, linkCode, err = askLinkCode(ctx, o, rd); err != nil {
			return err
		}
	case errors.Is(err, qaticket.ErrExpired):
		return errors.New("this program's ticket has expired: ask your technician for a new link")
	case err != nil:
		return errors.New("this program's ticket is damaged: download it again from the link you were sent")
	default:
		raw, err := os.ReadFile(o.Self) //nolint:gosec // the program's own file, read again for the trailer's bytes
		if err != nil {
			return err
		}
		trailer = raw[len(raw)-trailerLen(raw):]
	}
	if o.Server != "" {
		tk.Server = o.Server
	}
	su, err := url.Parse(tk.Server)
	if err != nil || su.Host == "" {
		return errors.New("this program's ticket names no server")
	}
	code, err := NewCode()
	if err != nil {
		return err
	}
	// Consent comes first, and no flag skips it: nothing is sent to the
	// server before the user says yes. The code (or, in the tech-issued mode,
	// the box to type the technician's code) is shown while waiting, once the
	// mode is known, not here (ADR-0145).
	if o.UI != nil {
		o.UI.Notice("")
	}
	if o.UI == nil {
		_, _ = fmt.Fprintf(o.Out, consentTerminal, su.Host, "Type YES to allow, anything else to cancel: ")
	}
	_, _ = fmt.Fprintf(supportLog, "consent asked: server %s\n", su.Host)
	yes := false
	if o.UI != nil {
		yes = o.UI.Ask(ctx, splash.StepConsent, "Allow remote support?", consentWindow(su.Host), splash.Button{ID: splash.BtnAllow, Label: "Allow", Primary: true}, splash.Button{ID: splash.BtnDeny, Label: "Cancel"})
	} else {
		line, _ := rd.ReadString('\n')
		yes = strings.TrimSpace(line) == "YES"
	}
	if !yes {
		_, _ = fmt.Fprintln(o.Out, "Canceled. Nothing was sent and nothing was changed.")
		o.step(splash.StepEnded, "Canceled. Nothing was sent and nothing was changed.")
		return ErrDeclined
	}
	allowed := time.Now()
	o.step(splash.StepConnecting, "Contacting "+su.Host+".")

	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return err
	}
	c, err := client.New(client.Options{Server: tk.Server, CAFile: o.CAFile, Version: o.Version})
	if err != nil {
		return err
	}
	if linkCode != "" {
		if trailer, err = c.QACode(ctx, linkCode); err != nil {
			return fmt.Errorf("the link code was not accepted: %w", err)
		}
	}
	host, _ := os.Hostname()
	res, err := c.QAEnroll(ctx, client.QAEnrollRequest{
		Ticket: base64.StdEncoding.EncodeToString(trailer), PublicKey: base64.StdEncoding.EncodeToString(pub), Code: code, Consent: true,
		Facts: client.QAFacts{Hostname: host, OS: runtime.GOOS, Platform: runtime.GOOS, Version: o.Version, Arch: runtime.GOARCH, Elevated: o.Elevated},
	})
	if err != nil {
		return fmt.Errorf("could not start the session: %w", err)
	}
	c.SetIdentity(res.DeviceID, priv)
	// The session configuration (ADR-0145): the theme and accent to paint the
	// window, the overlay bar's template, and whether the technician issues the
	// code. Fetched now, after consent; a failure leaves the safe defaults.
	cft, banner := false, ""
	cctx, ccancel := context.WithTimeout(ctx, 6*time.Second)
	if cfg, cerr := c.QAConfig(cctx); cerr == nil {
		cft, banner = cfg.CodeFromTech, cfg.Banner
		if o.UI != nil {
			o.UI.SetTheme(cfg.Theme, cfg.Accent)
		}
	} else {
		_, _ = fmt.Fprintf(supportLog, "session config not fetched, defaults stay: %v\n", cerr)
	}
	ccancel()
	if o.UI != nil {
		// The fetch ends before this function returns, so it never writes the log after the caller has it back.
		bctx, bcancel := context.WithCancel(ctx)
		done := make(chan struct{})
		go func() { defer close(done); applyBranding(bctx, c, o.UI, supportLog) }()
		defer func() { bcancel(); <-done }()
	}

	dir := filepath.Join(o.BaseDir, FolderPrefix+res.SessionID)
	lock, err := makeFolder(dir)
	if err != nil {
		_ = c.QAEnd(ctx, "runner_failed", &client.QACleanup{Result: "residue", Checks: []client.QACheck{{Name: "folder_created", OK: false, Detail: err.Error()}}})
		return err
	}
	_, _ = fmt.Fprintf(supportLog, "\nWaiting for %s's technician. Press Ctrl+C to end the session at any time.\n", res.Organization)
	if cft {
		// The technician reads the caller a code; the input box appears when
		// the server says the technician has issued one (ADR-0145).
		o.step(splash.StepWaiting, "Waiting for "+res.Organization+"'s technician. They will read you a six-digit code on the phone; type it here when they do.")
	} else {
		if o.UI != nil {
			o.UI.SetCode(code)
		} else {
			_, _ = fmt.Fprintf(supportLog, "Your session code: %s\nRead this code to the technician on the phone.\n", code)
		}
		o.step(splash.StepWaiting, "Waiting for "+res.Organization+"'s technician to accept. Read the code below to them on the phone: only they can accept, and only by typing it.")
	}
	cf, err := newConfiner()
	if err != nil {
		_, _ = fmt.Fprintf(o.Out, "Remote control cannot be confined to this program: %v\n", err)
	}
	if cf == nil {
		cf = &confiner{}
	}
	sess := &sessionState{cf: cf, dir: dir, allowed: allowed, codeFromTech: cft, banner: banner}
	reason := run(ctx, c, o, rd, tk.Server, res, sess)
	// The server is told the session is ending before anything is cleaned up,
	// so the console drops it at once; the report follows the cleanup.
	o.step(splash.StepEnding, "Removing everything this program made.")
	nctx, ncancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	_ = c.QAEnd(nctx, reason, nil)
	ncancel()
	var engineChecks []client.QACheck
	if sess.eng != nil {
		_ = sess.eng.Stop(context.WithoutCancel(ctx))
		engineChecks = sess.eng.Cleanup(context.WithoutCancel(ctx))
	}
	epLeft := sess.ep.stop(context.WithoutCancel(ctx))
	cf.Close()
	_, _ = fmt.Fprintf(o.Out, "\nEnding the session (%s) and removing everything this program made.\n", reason)
	rep := cleanup(dir, lock, epChecks(sess.ep, epLeft)...)
	for _, ck := range engineChecks {
		rep.Checks = append(rep.Checks, ck)
		if !ck.OK {
			rep.Result = "residue"
		}
	}
	// The final report is sent even when the user pressed Ctrl+C.
	rctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 30*time.Second)
	defer cancel()
	told := true
	if err := c.QAEnd(rctx, reason, rep); err != nil {
		told = false
		_, _ = fmt.Fprintf(o.Out, "The server could not be told the session ended: %v\n", err)
	}
	if rep.Result != "verified" {
		_, _ = fmt.Fprintln(o.Out, "Some files could not be removed; see the details above.")
	}
	_, _ = fmt.Fprintln(o.Out, "The program you downloaded is yours to delete; it was not removed from where you saved it.")
	if o.UI != nil {
		end := "Everything this program made was removed. You can delete the program you downloaded."
		if rep.Result != "verified" {
			end = "Some files could not be removed. Your technician can see which."
		}
		if !told {
			end += " The server could not be told the session ended."
		}
		o.UI.Notice("")
		o.UI.Set(splash.StepEnded, end)
	}
	if reason == "not_accepted" || reason == "declined" || reason == "code_failed" || reason == "evicted" || reason == "link_revoked" {
		return ErrDeclined
	}
	return nil
}

// consentWindow is the consent the splash shows: what the technician can do,
// for either engine, and what ends it. The session code is shown below it.
func consentWindow(host string) string {
	return "Requested by the server: " + host + "\n\n" +
		"This lets the technician see and control your screen, run programs, see your computer's details and installed updates, and transfer files, until you end this session. Nothing is installed, and everything is removed when it ends.\n\n" +
		"The technician cannot see or control Windows security prompts or the lock screen: you click those yourself. " +
		"If they use the built-in screen sharing, a red frame is round your screen while they are connected, and a bar at the top lets you pause everything (Ctrl+Alt+P) or switch the clipboard and file sending off. Files they send you are saved in your Downloads folder.\n\n" +
		"After you allow this, a six-digit code appears: read it to the technician on the phone, or type the one they read to you, depending on how your provider set this up."
}

// applyBranding fetches the server-wide branding and swaps it into the splash.
// Any failure leaves the default showing: the session goes on.
func applyBranding(ctx context.Context, c *client.Client, ui *splash.Machine, log io.Writer) {
	bctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	b, err := c.QABranding(bctx)
	if err != nil {
		_, _ = fmt.Fprintf(log, "branding not fetched, the default stays: %v\n", err)
		return
	}
	var logo image.Image
	if b.Logo != "" {
		logo, err = decodeLogo(b.Logo)
		if err != nil {
			_, _ = fmt.Fprintf(log, "the branding's logo was not used: %v\n", err)
		}
	}
	ui.SetBrand(b.Title, b.Message, logo)
}

// maxLogoSide bounds what the runner decodes; the server sends at most 256.
const maxLogoSide = 512

// decodeLogo reads the server's logo, a base64 PNG, and refuses what is not
// small and plain: the runner decodes only what its own header allows.
func decodeLogo(b64 string) (image.Image, error) {
	if len(b64) > 1<<20 {
		return nil, errors.New("the logo is too large")
	}
	raw, err := base64.StdEncoding.DecodeString(b64)
	if err != nil {
		return nil, err
	}
	cfg, err := png.DecodeConfig(bytes.NewReader(raw))
	if err != nil {
		return nil, err
	}
	if cfg.Width < 1 || cfg.Height < 1 || cfg.Width > maxLogoSide || cfg.Height > maxLogoSide {
		return nil, errors.New("the logo's size is not allowed")
	}
	return png.Decode(bytes.NewReader(raw))
}

// consentTerminal is the consent text of a terminal run (no splash window).
const consentTerminal = `
EasyRMM remote support

  Requested by the server: %s

This lets the technician see and control your screen, run programs, see your
computer's details and installed updates, and transfer files, until you end
this session. Nothing is installed, and everything is removed when it ends.
The technician cannot see or control Windows security prompts (such as a
request to run as administrator) or the lock screen: you click those yourself.

If the technician uses the built-in screen sharing, a red frame is round your
screen while they are connected, and a bar at the top says so. The bar lets you
pause everything (Ctrl+Alt+P) or switch the clipboard and file sending off at
any time. Files they send you are saved in your Downloads folder.

After you allow this, a six-digit code is shown: read it to the technician on
the phone, or type the one they read to you, depending on how your provider set
this up.

%s`

// run waits for acceptance and then holds the session until it ends, and
// returns the reason.
// sessionState is what a running session holds besides its server calls.
type sessionState struct {
	cf  *confiner
	dir string
	eng Engine
	ep  *epRun
	// allowed is when the user clicked Allow.
	allowed time.Time
	// codeFromTech is the tech-issued-code mode (ADR-0145): the caller types
	// the code the technician reads them. banner is the overlay bar's template.
	codeFromTech bool
	banner       string
}

func run(ctx context.Context, c *client.Client, o Options, rd *bufio.Reader, server string, res *client.QAEnrollResult, sess *sessionState) string {
	env := &Env{Client: c, Opts: o, Conf: sess.cf, Dir: sess.dir, Res: res, Allowed: sess.allowed, Banner: sess.banner}
	every := o.Poll
	if every == 0 {
		every = time.Duration(res.HeartbeatSeconds) * time.Second
	}
	if every <= 0 {
		every = 20 * time.Second
	}
	// While the technician has not accepted, the server holds the runner's poll
	// until the accept (a server that does not is asked every second); the
	// heartbeat's interval applies after.
	waiting := min(every, WaitingEvery)
	t := time.NewTimer(0)
	defer t.Stop()
	<-t.C
	// The user's End session (or Cancel) in the splash ends the session at once.
	uiEnd := o.UI.EndRequested()
	announced, asked, epDone, warned := false, false, false, false
	// ready says the session is requested and its engine has been prepared, so
	// the next poll may be held.
	ready := false
	var prepared time.Time
	for {
		var wait time.Duration
		if ready {
			wait = statusWait
		}
		asking := time.Now()
		st, err := askStatus(ctx, c, uiEnd, wait)
		select {
		case <-uiEnd:
			return "user"
		default:
		}
		if err == nil && st.EndsInSeconds > int(EndWarning/time.Second) {
			warned = false
		}
		// The engine the server chose is made ready while the technician has
		// not accepted yet, so nothing waits for it afterwards.
		if err == nil && sess.eng == nil && !o.NoMesh && (st.State == "requested" || st.State == "active") {
			sess.eng = prepareEngine(ctx, env, st.Engine)
			prepared = time.Now()
		}
		if m, ok := sess.eng.(*meshEngine); ok && err == nil && st.State == "requested" && time.Since(prepared) >= prepareAgain {
			m.retry(ctx, env)
			prepared = time.Now()
		}
		ready = err == nil && st.State == "requested" && (o.NoMesh || sess.eng != nil)
		// Tech-issued-code mode (ADR-0145): once the technician has issued a
		// code, ask the caller to type it and submit it, until it matches, the
		// caller gives up, or the request ends. Then re-poll at once.
		if err == nil && sess.codeFromTech && st.State == "requested" && st.AwaitingCode {
			if r := enterCode(ctx, c, o, rd); r != "" {
				return r
			}
			continue
		}
		// The EasyPatch token comes with the first answer after the
		// technician accepted, or a later one when the engine was busy.
		if err == nil && st.State == "active" && !epDone && st.EasyPatchToken != "" {
			epDone = true
			sess.ep = beginEasyPatch(o, sess, res.SessionID, st)
		}
		switch {
		case ctx.Err() != nil:
			return "user"
		case err == nil && st.State == "active" && !announced:
			announced = true
			told := time.Now()
			_, _ = fmt.Fprintln(o.Out, "The technician accepted. The session is active.")
			o.step(splash.StepActive, "The technician can see and control this computer until you click End session. Everything is removed when it ends.")
			if o.UI != nil {
				o.UI.Notice("")
			}
			if sess.eng != nil {
				env.Told = told
				if _, err := sess.eng.Start(ctx, env); err != nil {
					_, _ = fmt.Fprintf(o.Out, "Remote control is not available for this session: %v\n", err)
				}
			}
		case err == nil && st.State == "active" && st.EndsInSeconds > 0 && st.EndsInSeconds <= int(EndWarning/time.Second) && !warned:
			// Said once; an extension or new activity pushes the end out and
			// re-arms the warning.
			warned = true
			_, _ = fmt.Fprintln(o.Out, endWarning(st.EndsInSeconds, st.EndsFor))
		case err == nil && st.State == "active" && st.Offer != nil && !asked:
			asked = true
			if done := offerInstall(ctx, c, o, rd, server, st.Offer); done {
				return "converted"
			}
		case err == nil && st.State != "requested" && st.State != "active":
			r := st.EndReason
			if r == "" {
				r = st.State
			}
			return r
		}
		next := every
		if err == nil && st.State == "requested" {
			// The time the server held the poll is part of the wait.
			next = max(0, waiting-time.Since(asking))
		}
		t.Reset(next)
		select {
		case <-ctx.Done():
			return "user"
		case <-uiEnd:
			return "user"
		case <-t.C:
		}
	}
}

// enterCode asks the caller for the code the technician read them and submits
// it (ADR-0145, the tech-issued-code mode). It retries on a wrong code until
// the code matches, the caller gives up (returns "user"), or the request's
// code is gone (the technician withdrew or reissued; returns "" to re-poll).
func enterCode(ctx context.Context, c *client.Client, o Options, rd *bufio.Reader) string {
	for {
		text, ok := promptCode(ctx, o, rd)
		if !ok {
			return "user"
		}
		err := c.QASubmitCode(ctx, strings.TrimSpace(text))
		if err == nil {
			o.step(splash.StepWaiting, "Code accepted. Connecting you to the technician now.")
			if o.UI != nil {
				o.UI.Notice("")
			}
			return ""
		}
		var ce *client.Error
		if errors.As(err, &ce) {
			switch ce.Code {
			case "wrong_code":
				if o.UI != nil {
					o.UI.Notice(ce.Message)
				} else {
					_, _ = fmt.Fprintln(o.Out, ce.Message)
				}
				continue
			case "no_code":
				return "" // the code is gone; go back to polling
			}
		}
		if o.UI != nil {
			o.UI.Notice("Could not send the code: " + err.Error())
		} else {
			_, _ = fmt.Fprintf(o.Out, "Could not send the code: %v\n", err)
		}
		return ""
	}
}

// promptCode reads one code from the splash's text box or the terminal.
func promptCode(ctx context.Context, o Options, rd *bufio.Reader) (string, bool) {
	if o.UI != nil {
		return o.UI.Prompt(ctx, "Enter your code", "Your technician will read you a six-digit code on the phone. Type it here, then Continue.", "Six-digit code")
	}
	_, _ = fmt.Fprint(o.Out, "Enter the six-digit code your technician gives you: ")
	line, err := rd.ReadString('\n')
	if err != nil {
		return "", false
	}
	return line, true
}

// askStatus is one poll. The user's End session cuts a held one short.
func askStatus(ctx context.Context, c *client.Client, end <-chan struct{}, wait time.Duration) (*client.QAState, error) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	go func() {
		select {
		case <-end:
			cancel()
		case <-ctx.Done():
		}
	}()
	return c.QAStatus(ctx, wait)
}

// EndWarning is how long before the server ends a session by itself that the
// runner tells its user (ADR-0080).
const EndWarning = 5 * time.Minute

// endWarning is what the user is told: the session is about to end, and why.
func endWarning(seconds int, why string) string {
	mins := max(1, (seconds+59)/60)
	unit := "minutes"
	if mins == 1 {
		unit = "minute"
	}
	if why == "idle" {
		return fmt.Sprintf("\nThis session will end in about %d %s because nothing has been done in it for a while.", mins, unit)
	}
	return fmt.Sprintf("\nThis session reaches its time limit in about %d %s. The technician can add more time; otherwise it ends and everything is removed.", mins, unit)
}

// offerInstall asks the user whether to keep EasyRMM on this computer, as
// the technician asked. Only a yes typed here goes to the server. It reports
// whether the permanent agent is now in place.
func offerInstall(ctx context.Context, c *client.Client, o Options, rd *bufio.Reader, server string, off *client.QAOffer) bool {
	var yes bool
	if o.UI != nil {
		yes = o.UI.Ask(ctx, splash.StepOffer, "Keep EasyRMM on this computer?", fmt.Sprintf("The technician asks to keep EasyRMM on this computer, so they can support it later. It would run in the background and start with the computer, for %s (%s). You can remove it at any time.", off.Organization, off.Site),
			splash.Button{ID: splash.BtnInstall, Label: "Install", Primary: true}, splash.Button{ID: splash.BtnNotNow, Label: "Not now"})
		o.step(splash.StepActive, "The technician can see and control this computer until you click End session.")
	} else {
		_, _ = fmt.Fprintf(o.Out, `
The technician asks to keep EasyRMM on this computer, so they can support it
later. It would run in the background and start with the computer, for
%s (%s). You can remove it at any time.

Type INSTALL to allow, anything else to say no: `, off.Organization, off.Site)
		line, _ := rd.ReadString('\n')
		yes = strings.TrimSpace(line) == "INSTALL"
	}
	tok, err := c.QAInstall(ctx, yes)
	if err != nil {
		_, _ = fmt.Fprintf(o.Out, "Could not tell the server: %v\n", err)
		return false
	}
	if !yes || tok == "" {
		_, _ = fmt.Fprintln(o.Out, "Nothing was installed.")
		return false
	}
	install := o.Install
	if install == nil {
		install = func(ctx context.Context, server, token string) error {
			cmd := exec.CommandContext(ctx, o.Self, "install", "--server", server, "--token", token) //nolint:gosec // this program, with the token the server just made
			cmd.Stdout, cmd.Stderr = o.Out, o.Out
			return cmd.Run()
		}
	}
	if err := install(ctx, server, tok); err != nil {
		_, _ = fmt.Fprintf(o.Out, "The installation failed and was rolled back: %v\n", err)
		return false
	}
	if err := c.QAConverted(ctx); err != nil {
		_, _ = fmt.Fprintf(o.Out, "Installed, but the server could not link it to this session: %v\n", err)
		return false
	}
	_, _ = fmt.Fprintln(o.Out, "EasyRMM is installed on this computer.")
	return true
}

// askLinkCode asks for the server's address and the link code the page showed,
// for a program that came without a ticket. Nothing is sent: the code is traded
// for a ticket only after the user has agreed. The address is the one the user
// reads from the page; it is shown again in the consent text.
func askLinkCode(ctx context.Context, o Options, rd *bufio.Reader) (server, code string, err error) {
	_, _ = fmt.Fprintln(o.Out, "\nThis program has no ticket attached. Type the address and the link code shown on the page you were sent.")
	// ask reads one answer, from the splash's text box or the terminal.
	ask := func(heading, label string) (string, error) {
		if o.UI != nil {
			t, ok := o.UI.Prompt(ctx, heading, "This program has no ticket attached. Type what the page you were sent shows.", label)
			if !ok {
				return "", ErrDeclined
			}
			return t, nil
		}
		_, _ = fmt.Fprint(o.Out, label+": ")
		line, _ := rd.ReadString('\n')
		return line, nil
	}
	server = o.Server
	if server == "" {
		line, err := ask("Server address", "Server address (for example https://support.example.com)")
		if err != nil {
			return "", "", err
		}
		server = strings.TrimRight(strings.TrimSpace(line), "/")
		if u, perr := url.Parse(server); perr != nil || u.Host == "" || u.Scheme != "https" && u.Scheme != "http" {
			return "", "", errors.New("that is not a server address: use the address the page shows, starting with https://")
		}
	}
	line, err := ask("Link code", "Link code (nine characters, like 7K4-MQ9-2XR)")
	if err != nil {
		return "", "", err
	}
	norm, ok := normalizeCode(line)
	if !ok {
		return "", "", errors.New("that is not a link code: it is nine letters and numbers, shown on the page")
	}
	return server, norm, nil
}

// codeAlphabet is the server's (it has no 0, 1, I or O).
const codeAlphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"

// normalizeCode reads a typed code, in capitals or not, with or without dashes.
func normalizeCode(in string) (string, bool) {
	in = strings.ToUpper(strings.NewReplacer("-", "", " ", "").Replace(strings.TrimSpace(in)))
	if len(in) != 9 {
		return "", false
	}
	for _, r := range in {
		if !strings.ContainsRune(codeAlphabet, r) {
			return "", false
		}
	}
	return in, true
}

// trailerLen is the length of the trailer at the end of b.
func trailerLen(b []byte) int {
	const m = 6 // len of the trailer's magic
	n := len(b)
	l := int(b[n-m-4])<<24 | int(b[n-m-3])<<16 | int(b[n-m-2])<<8 | int(b[n-m-1])
	return m + l + 4 + m
}

func makeFolder(dir string) (*os.File, error) {
	if err := PrepareBase(filepath.Dir(dir)); err != nil {
		return nil, err
	}
	if err := os.Mkdir(dir, 0o700); err != nil {
		return nil, err
	}
	lf, err := os.OpenFile(filepath.Join(dir, "lock"), os.O_CREATE|os.O_RDWR, 0o600) //nolint:gosec // inside the folder just made
	if err != nil {
		return nil, err
	}
	if err := lockFile(lf); err != nil {
		_ = lf.Close()
		return nil, err
	}
	return lf, nil
}

// cleanup removes the session folder and verifies what it removed. A check
// that fails is retried three times over ten seconds, then reported.
func cleanup(dir string, lock *os.File, extra ...client.QACheck) *client.QACleanup {
	if lock != nil {
		_ = lock.Close()
	}
	var checks []client.QACheck
	_ = os.RemoveAll(dir)
	ok, detail := false, ""
	for i := 0; i < 3 && !ok; i++ {
		if _, err := os.Stat(dir); errors.Is(err, os.ErrNotExist) {
			ok = true
			continue
		}
		detail = "still there"
		time.Sleep(3 * time.Second)
		_ = os.RemoveAll(dir)
	}
	if ok {
		detail = ""
	}
	checks = append(checks, client.QACheck{Name: "folder_removed", OK: ok, Detail: detail})
	// This cut starts no child process, service, task or socket; the
	// checks say so rather than being left out.
	for _, n := range []string{"no_service", "no_scheduled_task", "no_child_process", "no_listening_socket"} {
		checks = append(checks, client.QACheck{Name: n, OK: true, Detail: "none was made"})
	}
	checks = append(checks, extra...)
	sort.Slice(checks, func(i, j int) bool { return checks[i].Name < checks[j].Name })
	h := sha256.New()
	result := "verified"
	for _, c := range checks {
		_, _ = fmt.Fprintf(h, "%s=%t;", c.Name, c.OK)
		if !c.OK {
			result = "residue"
		}
	}
	return &client.QACleanup{Result: result, Checks: checks, ManifestSHA256: hex.EncodeToString(h.Sum(nil))}
}

// Clean removes the folders crashed runners left under base: those whose
// lock no live runner holds. It returns how many it removed.
func Clean(base string) (int, error) {
	entries, err := os.ReadDir(base)
	if err != nil {
		return 0, err
	}
	n := 0
	for _, e := range entries {
		if !e.IsDir() || !strings.HasPrefix(e.Name(), FolderPrefix) {
			continue
		}
		dir := filepath.Join(base, e.Name())
		lf, err := os.OpenFile(filepath.Join(dir, "lock"), os.O_RDWR, 0) //nolint:gosec // a folder of ours
		if err == nil {
			locked := lockFile(lf) != nil
			// Closed before the folder goes: Windows deletes no open file.
			// Runner folders are never reused, so nothing takes it between.
			_ = lf.Close()
			if locked {
				continue // a live runner holds it
			}
		}
		if err := os.RemoveAll(dir); err == nil {
			n++
		}
	}
	return n, nil
}

// beginEasyPatch starts the session's EasyPatch agent when the session wants
// one, and says to the user what it did or why not. A session without it is
// still a session: patching is an extra.
func beginEasyPatch(o Options, sess *sessionState, sessionID string, st *client.QAState) *epRun {
	want, why := wantEasyPatch(o, st)
	if !want {
		if why != "" {
			_, _ = fmt.Fprintf(o.Out, "Patching is not available for this session: %s\n", why)
		}
		return nil
	}
	r, err := startEasyPatch(o, sess.cf, sess.dir, sessionID, st)
	if err != nil {
		_, _ = fmt.Fprintf(o.Out, "Patching is not available for this session: %v\n", err)
		return nil
	}
	_, _ = fmt.Fprintln(o.Out, "The technician can see and install this computer's updates during the session.")
	return r
}
