package main

import (
	"context"
	"errors"
	"flag"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"time"

	"github.com/paulmataruso/easyrmm/agent/quickassist"
	"github.com/paulmataruso/easyrmm/agent/quickassist/splash"
)

// supportLogMax is how large the support log may grow before it starts over.
const supportLogMax = 1 << 20

// openSupportLog opens the file the runner writes what it does to, in the
// base folder beside the session folders (which are removed at the end); a
// log over 1 MB starts over. The file is private to the account that runs: on
// Windows the base folder carries a protected DACL (quickassist.PrepareBase).
func openSupportLog(base string) (*os.File, error) {
	if err := quickassist.PrepareBase(base); err != nil {
		return nil, err
	}
	path := filepath.Join(base, "quick-assist.log")
	flags := os.O_CREATE | os.O_WRONLY | os.O_APPEND
	if st, err := os.Stat(path); err == nil && st.Size() > supportLogMax {
		flags = os.O_CREATE | os.O_WRONLY | os.O_TRUNC
	}
	return os.OpenFile(path, flags, 0o600) //nolint:gosec // the runner's own log, in its own folder
}

// openSplash opens the real splash window (Windows) and returns it with the
// function that closes it.
func openSplash() (*splash.Machine, func(), error) {
	ui := splash.New()
	if err := splash.Start(ui); err != nil {
		return nil, nil, err
	}
	return ui, ui.Close, nil
}

// quickAssist is the Quick Assist runner (ADR-0080): one session, no
// service, no state in the agent's folder. The agent's own state store is
// never opened.
func (e *env) quickAssist(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("quick-assist", flag.ContinueOnError)
	clean := fs.Bool("clean", false, "remove what a crashed session left, and exit")
	self := fs.String("self", "", "the file that carries the ticket (default: this program)")
	base := fs.String("base-dir", "", "where the session folder is made (default: the user's runtime or temp folder)")
	caFile := fs.String("ca-file", "", "PEM file of a private certificate authority to trust")
	server := fs.String("server", "", "reach the server at this address instead of the one in the ticket (shown in the consent text)")
	poll := fs.Duration("poll", 0, "how often to ask the server about the session (default: the server's)")
	offered := fs.Bool("elevated", false, "administrator rights were already asked for (set by the program when it restarts itself)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 0 {
		return errors.New("quick-assist takes no arguments")
	}
	if *poll < 0 || (*poll != 0 && *poll < 100*time.Millisecond) {
		return errors.New("--poll is too short")
	}
	// On Windows the program asks for administrator rights first, through
	// UAC, by starting itself again; a user who says no continues without
	// them, with screen and inventory only (ADR-0080).
	if runtime.GOOS == "windows" && !e.isRoot() && !*offered && !*clean {
		if self, err := os.Executable(); err == nil && quickassist.Relaunch(self, append([]string{"quick-assist", "--elevated"}, args...)) {
			return nil
		}
	}
	if *base == "" {
		*base = quickassist.BaseFor(e.isRoot())
	}
	opts := quickassist.Options{Self: *self, BaseDir: *base, CAFile: *caFile, Server: *server, Version: Version, Poll: *poll, Elevated: e.isRoot(), Out: e.stdout}
	if *clean {
		n, err := quickassist.Clean(opts.BaseDir)
		if err != nil {
			return err
		}
		_, _ = e.stdout.Write([]byte("Removed " + strconv.Itoa(n) + " leftover session folder(s).\n"))
		return nil
	}
	// On Windows the program is a window, not a console: the splash shows what
	// the console would, asks the questions, and Out is the support log.
	openUI := e.quickAssistUI
	if openUI == nil && runtime.GOOS == "windows" {
		openUI = openSplash
	}
	if openUI != nil {
		logf, lerr := openSupportLog(*base)
		if lerr == nil {
			defer func() { _ = logf.Close() }()
		}
		ui, closeUI, serr := openUI()
		if serr != nil {
			if logf != nil {
				_, _ = logf.WriteString("the splash window could not be opened: " + serr.Error() + "\n")
			}
			return serr
		}
		if ui != nil {
			defer closeUI()
			opts.UI = ui
			if logf != nil {
				opts.Out = logf
			}
		}
	}
	err := quickassist.Run(ctx, opts)
	if errors.Is(err, quickassist.ErrDeclined) {
		return nil
	}
	return err
}
