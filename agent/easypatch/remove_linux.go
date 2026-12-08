package easypatch

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
)

// Remove takes the EasyPatch agent's package off with the tool that installed it: the package that owns the agent's program, found with
// dpkg -S or rpm -qf, is removed by apt-get or dnf. It removes the package only: nothing else the package manager would sweep up with it
// is asked for. A device without the program has nothing to remove.
func (l linuxSystem) Remove(ctx context.Context) error {
	if _, err := os.Stat(l.agent); err != nil {
		return nil //nolint:nilerr // no program, nothing installed
	}
	if _, err := exec.LookPath("dpkg"); err == nil {
		_, out, err := run(ctx, "", nil, "dpkg", "-S", l.agent)
		if err != nil {
			return err
		}
		pkg := packageOwner("dpkg", string(out))
		if pkg == "" {
			return fmt.Errorf("dpkg does not say which package owns %s", l.agent)
		}
		code, out, err := run(ctx, "", []string{"DEBIAN_FRONTEND=noninteractive"}, "apt-get", "remove", "-y", pkg)
		return removeError("apt-get", code, out, err)
	}
	if _, err := exec.LookPath("rpm"); err == nil {
		_, out, err := run(ctx, "", nil, "rpm", "-qf", "--qf", "%{NAME}", l.agent)
		if err != nil {
			return err
		}
		pkg := packageOwner("rpm", string(out))
		if pkg == "" {
			return fmt.Errorf("rpm does not say which package owns %s", l.agent)
		}
		code, out, err := run(ctx, "", nil, "dnf", "remove", "-y", pkg)
		return removeError("dnf", code, out, err)
	}
	return fmt.Errorf("this device has neither dpkg nor rpm, so the EasyPatch agent at %s was left", l.agent)
}

func removeError(tool string, code int, out []byte, err error) error {
	switch {
	case err != nil:
		return err
	case code != 0:
		msg := fmt.Sprintf("%s could not remove the EasyPatch agent (exit code %d)", tool, code)
		if t := tail(out); t != "" {
			msg += ": " + t
		}
		return errors.New(msg)
	}
	return nil
}
