//go:build !windows

package bginfo

import (
	"errors"
	"io"
	"time"
)

// SubcommandName is the agent's hidden subcommand that runs in the user's
// session on Windows.
const SubcommandName = "wallpaper-helper"

// NewPlatform returns nil: there is no session wallpaper off Windows.
func NewPlatform(exe, dir string) Platform { return nil }

// RunHelper is only meaningful on Windows.
func RunHelper(args []string, out io.Writer) error {
	return errors.New("the wallpaper helper runs on Windows only")
}

func uptime() time.Duration { return 0 }

func machineDomain() string { return "" }
