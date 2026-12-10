//go:build linux

package sshmgr

import (
	"context"
	"strconv"
	"strings"
)

// SELinux: a port other than 22 must be labeled ssh_port_t before sshd may
// bind it. The label is added after the change is armed, and recorded so that
// the revert takes it out again (ssh.semanage in the change's runtime folder).

const semanagePackage = "policycoreutils-python-utils"

// semanagePorts is `semanage port -l` as a map from SELinux type to ports.
type semanagePorts map[string][]string

func parseSemanage(out string) semanagePorts {
	m := semanagePorts{}
	for _, l := range strings.Split(out, "\n") {
		f := strings.Fields(l)
		if len(f) < 3 || f[1] != "tcp" {
			continue
		}
		for _, p := range strings.Split(strings.Join(f[2:], " "), ",") {
			if p = strings.TrimSpace(p); p != "" {
				m[f[0]] = append(m[f[0]], p)
			}
		}
	}
	return m
}

// typeOf is the SELinux type that owns a port, "" when none does.
func (m semanagePorts) typeOf(port int) string {
	for t, list := range m {
		for _, p := range list {
			if portInSpec(p, port) {
				return t
			}
		}
	}
	return ""
}

// selinux decides what the change needs for its new ports and refuses what
// cannot be made to work. It reads only.
func (pl *plan) selinux(ctx context.Context, e *Env, pv *Preview) {
	if e.SELinux == nil || !e.SELinux() || len(pl.newPorts) == 0 {
		return
	}
	out, err := e.Run(ctx, "semanage", "port", "-l")
	if err != nil || out.Code != 0 {
		// semanage is not installed: it can be, on a dnf or yum computer.
		for _, mgr := range []string{"dnf", "yum"} {
			if o, err := e.Run(ctx, mgr, "--version"); err == nil && o.Code == 0 {
				pl.install = semanagePackage
				pl.semaPorts = append(pl.semaPorts, pl.newPorts...)
				pv.add("selinux_install", "The change installs "+semanagePackage+" first, to label the new port for SELinux.", true)
				return
			}
		}
		pv.add("selinux_port", "SELinux is enforcing and sshd may only use labeled ports. semanage is not installed and cannot be installed here, so the new port cannot be allowed.", false)
		return
	}
	m := parseSemanage(out.Stdout)
	for _, p := range pl.newPorts {
		switch t := m.typeOf(p); t {
		case "ssh_port_t":
		case "":
			pl.semaPorts = append(pl.semaPorts, p)
		default:
			pv.add("selinux_port", "Port "+strconv.Itoa(p)+" is labeled "+t+" in SELinux, so sshd may not use it. Choose another port.", false)
		}
	}
}

// installSemanage installs the package that holds semanage. It returns a
// message when that fails.
func (e *Env) installSemanage(ctx context.Context, pkg string) string {
	for _, mgr := range []string{"dnf", "yum"} {
		if o, err := e.Run(ctx, mgr, "--version"); err != nil || o.Code != 0 {
			continue
		}
		if o, err := e.Run(ctx, mgr, "-y", "install", pkg); err == nil && o.Code == 0 {
			return ""
		}
		return pkg + " could not be installed, so the port cannot be labeled for SELinux. The change is back as it was."
	}
	return "No package manager is here to install " + pkg + "."
}

// semanageAdd labels a port for sshd.
func (e *Env) semanageAdd(ctx context.Context, port int) string {
	o, err := e.Run(ctx, "semanage", "port", "-a", "-t", "ssh_port_t", "-p", "tcp", strconv.Itoa(port))
	if err != nil || o.Code != 0 {
		return "SELinux would not label port " + strconv.Itoa(port) + " for sshd. The change is back as it was."
	}
	return ""
}
