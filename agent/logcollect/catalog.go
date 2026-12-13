package logcollect

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/internal/logblock"
)

// The application catalog (ADR-0060 amendment, zero-touch discovery). The
// collector reads the system logs of every computer; it also reads the logs of
// the well-known services installed on it, without anyone naming them: the
// catalog says where each keeps its logs, and the agent (which runs as root or
// SYSTEM) looks, once a minute, for what is installed and writes what it found
// to the collector's spool (apps.json), the way it hands over the organization's
// source settings. Nothing is installed or configured on the computer; a
// service that is not there is not read.
//
// Defaults avoid volume: an application's journal and error logs are read at
// warning and above (some services keep every line of a short list of events),
// and access logs and Docker containers' output are read only where an
// organization turns the source on in its source settings. A message already in
// the journal is never also read from a file.

// AppsFile is the spool file the agent writes what it found to.
const AppsFile = "apps.json"

// App is one application of the catalog.
type App struct {
	// Source is the name its events are stored under, one of
	// agentproto.AppLogSources.
	Source string
	// Label is its name in the console.
	Label string
	// OS is "linux" or "windows".
	OS string
	// OptIn sources are read only where the organization turns them on.
	OptIn bool
	// Units are the systemd units (any may be a glob) whose journal is read
	// when one of them is installed.
	Units []string
	// Files are the log files (globs): the current one, and for a name
	// without a glob the one rotated just before it.
	Files []string
	// Format names the parser of the files' lines.
	Format string
	// Channels are Windows event channels, read where they exist.
	Channels []string
	// Filter is the default filter of the source; nil keeps everything.
	Filter *Filter
}

func warnUp() *Filter { return &Filter{MinLevel: "warn"} }

func keepWords(words ...string) *Filter {
	return &Filter{MinLevel: "warn", KeepIf: func(e logblock.Event) bool {
		m := strings.ToLower(e.Message)
		for _, w := range words {
			if strings.Contains(m, w) {
				return true
			}
		}
		return false
	}}
}

// Catalog is every application the collector can find. Its sources are listed
// in agentproto.AppLogSources, so that an organization can tune them.
var Catalog = []App{
	{Source: "linux.nginx", Label: "nginx", OS: "linux", Units: []string{"nginx.service"}, Files: []string{"/var/log/nginx/error.log"}, Format: "nginx-error", Filter: &Filter{All: true}},
	{Source: "linux.nginx.access", Label: "nginx access log", OS: "linux", OptIn: true, Files: []string{"/var/log/nginx/access.log"}, Format: "combined", Filter: &Filter{All: true}},
	{Source: "linux.apache", Label: "Apache", OS: "linux", Units: []string{"apache2.service", "httpd.service"}, Files: []string{"/var/log/apache2/error.log", "/var/log/httpd/error_log"}, Format: "apache-error", Filter: &Filter{All: true}},
	{Source: "linux.apache.access", Label: "Apache access log", OS: "linux", OptIn: true, Files: []string{"/var/log/apache2/access.log", "/var/log/httpd/access_log"}, Format: "combined", Filter: &Filter{All: true}},
	{Source: "linux.bind", Label: "BIND", OS: "linux", Units: []string{"named.service", "bind9.service", "named-chroot.service"},
		Filter: keepWords("refused", "denied", "servfail", "lame server", "zone transfer", "dnssec", "unexpected rcode", "timed out")},
	{Source: "linux.dhcpd", Label: "DHCP server", OS: "linux", Units: []string{"isc-dhcp-server.service", "dhcpd.service", "kea-dhcp4-server.service", "kea-dhcp4.service", "kea-dhcp6-server.service"},
		Filter: keepWords("dhcpnak", "dhcpdecline", "no free leases", "no addresses", "not authoritative", "wrong network", "abandoned", "conflict")},
	{Source: "linux.docker", Label: "Docker", OS: "linux", Units: []string{"docker.service", "containerd.service"}, Filter: warnUp()},
	{Source: "linux.docker.containers", Label: "Docker containers' output", OS: "linux", OptIn: true, Files: []string{"/var/lib/docker/containers/*/*-json.log"}, Format: "docker-json", Filter: &Filter{All: true}},
	{Source: "linux.postgresql", Label: "PostgreSQL", OS: "linux", Units: []string{"postgresql.service", "postgresql@*.service"}, Filter: warnUp()},
	{Source: "linux.mysql", Label: "MySQL and MariaDB", OS: "linux", Units: []string{"mysql.service", "mysqld.service", "mariadb.service"}, Filter: warnUp()},
	{Source: "linux.postfix", Label: "Postfix", OS: "linux", Units: []string{"postfix.service", "postfix@*.service"}, Filter: warnUp()},
	{Source: "linux.dovecot", Label: "Dovecot", OS: "linux", Units: []string{"dovecot.service"}, Filter: warnUp()},
	{Source: "linux.fail2ban", Label: "Fail2ban", OS: "linux", Units: []string{"fail2ban.service"}, Filter: keepWords(" ban ", " unban ", "found")},
	{Source: "linux.samba", Label: "Samba", OS: "linux", Units: []string{"smbd.service", "nmbd.service", "smb.service", "samba.service", "samba-ad-dc.service"}, Filter: warnUp()},
	{Source: "linux.cups", Label: "CUPS", OS: "linux", Units: []string{"cups.service", "cups-browsed.service"}, Filter: warnUp()},

	{Source: "windows.iis", Label: "IIS and HTTP.sys errors", OS: "windows", Files: []string{`%SystemRoot%\System32\LogFiles\HTTPERR\httperr*.log`}, Format: "httperr", Filter: &Filter{All: true}},
	{Source: "windows.iis.access", Label: "IIS access log", OS: "windows", OptIn: true, Files: []string{`%SystemDrive%\inetpub\logs\LogFiles\W3SVC*\u_ex*.log`}, Format: "w3c", Filter: &Filter{All: true}},
	{Source: "windows.dns", Label: "DNS Server", OS: "windows", Channels: []string{"DNS Server"}, Filter: warnUp()},
	{Source: "windows.directory", Label: "Active Directory", OS: "windows", Channels: []string{"Directory Service"}, Filter: warnUp()},
	{Source: "windows.dfsr", Label: "DFS Replication", OS: "windows", Channels: []string{"DFS Replication"}, Filter: warnUp()},
	{Source: "windows.dhcp", Label: "DHCP Server", OS: "windows", Channels: []string{"Microsoft-Windows-DHCP Server Events/Admin", "Microsoft-Windows-DHCP Server Events/Operational"}, Filter: warnUp()},
	{Source: "windows.dhcp.audit", Label: "DHCP Server audit log", OS: "windows", OptIn: true, Files: []string{`%SystemRoot%\System32\dhcp\DhcpSrvLog-*.log`}, Format: "dhcp-audit", Filter: &Filter{All: true}},
}

func init() {
	for _, a := range Catalog {
		if a.Filter != nil {
			DefaultFilters[a.Source] = *a.Filter
		}
	}
}

// App finds a catalog entry by its source.
func AppFor(source string) (App, bool) {
	for _, a := range Catalog {
		if a.Source == source {
			return a, true
		}
	}
	return App{}, false
}

// Found is what the agent found installed.
type Found struct {
	Source string `json:"source"`
	// Units are the installed units of the application, journal-read.
	Units []string `json:"units,omitempty"`
	// Files says that at least one of its log files exists.
	Files bool `json:"files,omitempty"`
	// Channels are the Windows event channels of it that exist.
	Channels []string `json:"channels,omitempty"`
}

// channelThere says whether a Windows channel exists; replaced by tests.
var channelThere = ChannelExists

// AppLogFolder is the folder a file pattern of the catalog lives under, up to
// its first wildcard: the folder to give the collector read access to.
func AppLogFolder(pattern string) string {
	p := expandVars(pattern)
	if i := strings.IndexAny(p, "*?["); i >= 0 {
		p = p[:i]
	}
	if i := strings.LastIndexAny(p, `/\`); i >= 0 {
		return p[:i]
	}
	return ""
}

// Apps is the spool's apps.json.
type Apps struct {
	At    time.Time `json:"at"`
	Found []Found   `json:"found"`
}

// unitDirs are where systemd keeps unit files.
var unitDirs = []string{"/etc/systemd/system", "/run/systemd/system", "/usr/lib/systemd/system", "/lib/systemd/system"}

// Discover looks, as root, for the catalog's applications of this operating
// system. now is when it looked.
func Discover(goos string, now time.Time) Apps {
	out := Apps{At: now.UTC(), Found: []Found{}}
	for _, a := range Catalog {
		if a.OS != goos {
			continue
		}
		f := Found{Source: a.Source}
		for _, u := range a.Units {
			if unitInstalled(u) {
				f.Units = append(f.Units, u)
			}
		}
		if len(a.Files) > 0 && len(AppFilePaths(a.Files, 1)) > 0 {
			f.Files = true
		}
		for _, ch := range a.Channels {
			if channelThere(ch) {
				f.Channels = append(f.Channels, ch)
			}
		}
		if len(f.Units) > 0 || f.Files || len(f.Channels) > 0 {
			out.Found = append(out.Found, f)
		}
	}
	return out
}

func unitInstalled(unit string) bool {
	for _, d := range unitDirs {
		if m, err := filepath.Glob(filepath.Join(d, unit)); err == nil && len(m) > 0 {
			return true
		}
	}
	return false
}

// maxAppFiles bounds the files of one source read at once: the newest ones.
const maxAppFiles = 16

// AppFilePaths expands the patterns of a source into the files to read,
// oldest first (so the current file is last): the files that match, and for a
// pattern without a wildcard the file rotated just before it (name.1).
// Windows variables (%SystemRoot%, %SystemDrive%) are expanded. At most limit
// files are returned, the newest.
func AppFilePaths(patterns []string, limit int) []string {
	type file struct {
		path string
		mod  time.Time
	}
	var fs []file
	seen := map[string]bool{}
	add := func(p string) {
		if seen[p] {
			return
		}
		if fi, err := os.Stat(p); err == nil && fi.Mode().IsRegular() {
			seen[p] = true
			fs = append(fs, file{p, fi.ModTime()})
		}
	}
	for _, p := range patterns {
		p = expandVars(p)
		if strings.ContainsAny(p, "*?[") {
			m, _ := filepath.Glob(p)
			for _, x := range m {
				add(x)
			}
			continue
		}
		add(p + ".1")
		// logrotate's other names for the copy (dateext, .0, .old): a
		// copytruncate rotation leaves the live file in place, and only the
		// copy has the lines not yet read.
		for _, pat := range []string{p + ".*", p + "-*"} {
			m, _ := filepath.Glob(pat)
			for _, x := range m {
				if !isCompressed(x) {
					add(x)
				}
			}
		}
		add(p)
	}
	sort.SliceStable(fs, func(i, j int) bool { return fs[i].mod.Before(fs[j].mod) })
	if limit <= 0 || limit > maxAppFiles {
		limit = maxAppFiles
	}
	if len(fs) > limit {
		fs = fs[len(fs)-limit:]
	}
	out := make([]string, len(fs))
	for i, f := range fs {
		out[i] = f.path
	}
	return out
}

func expandVars(p string) string {
	for _, v := range []string{"SystemRoot", "SystemDrive"} {
		if strings.Contains(p, "%"+v+"%") {
			val := os.Getenv(v)
			if val == "" {
				val = map[string]string{"SystemRoot": `C:\Windows`, "SystemDrive": `C:`}[v]
			}
			p = strings.ReplaceAll(p, "%"+v+"%", val)
		}
	}
	return p
}

// ReadApps reads the spool's apps.json; a missing or damaged one is none found.
func ReadApps(spoolDir string) Apps {
	b, err := os.ReadFile(filepath.Join(spoolDir, AppsFile)) //nolint:gosec // a fixed name in the spool
	if err != nil {
		return Apps{}
	}
	var a Apps
	if json.Unmarshal(b, &a) != nil {
		return Apps{}
	}
	return a
}

// WriteApps writes apps.json when it differs from what is there (ignoring
// when it was looked), and reports whether it wrote.
func WriteApps(spoolDir string, a Apps) (bool, error) {
	if len(a.Found) == 0 {
		a.Found = []Found{}
	}
	old := ReadApps(spoolDir)
	oldJSON, _ := json.Marshal(old.Found)
	newJSON, _ := json.Marshal(a.Found)
	if _, err := os.Stat(filepath.Join(spoolDir, AppsFile)); err == nil && string(oldJSON) == string(newJSON) {
		return false, nil
	}
	b, err := json.Marshal(a)
	if err != nil {
		return false, err
	}
	path := filepath.Join(spoolDir, AppsFile)
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, b, 0o644); err != nil { //nolint:gosec // read by the collector's own user; holds no secret
		return false, err
	}
	return true, os.Rename(tmp, path)
}

var errNoApp = errors.New("logcollect: not an application of the catalog")

// AppFileSet opens the files of a catalog application for the agent to pass to
// the collector: only a source named in the catalog, only the paths its entry
// names. The collector sends a name, never a path.
func AppFileSet(source string) ([]*os.File, error) {
	a, ok := AppFor(source)
	if !ok || len(a.Files) == 0 || a.OS != "linux" {
		return nil, errNoApp
	}
	var out []*os.File
	for _, p := range AppFilePaths(a.Files, maxAppFiles) {
		f, err := os.Open(p) //nolint:gosec // a path the catalog's own patterns matched
		if err != nil {
			continue
		}
		out = append(out, f)
	}
	if len(out) == 0 {
		return nil, errors.New("no log file to read")
	}
	return out, nil
}
