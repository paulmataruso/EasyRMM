package logcollect

import (
	"bufio"
	"os"
	"regexp"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/internal/logblock"
)

// SourceFile is the authentication log's file (linux.file, ADR-0060): read
// only where the journal keeps nothing, since elsewhere the journal holds the
// same messages, which rsyslog writes to those files from it, and reading both
// would store each twice.
const SourceFile = "linux.file"

// JournalKeepsNothing says whether this computer's journal keeps no messages:
// journald is configured with Storage=none, or is not running.
func JournalKeepsNothing() bool {
	return journalKeepsNothing("/etc/systemd/journald.conf", "/etc/systemd/journald.conf.d", "/run/systemd/journal/socket")
}

func journalKeepsNothing(conf, dropins, socket string) bool {
	if _, err := os.Stat(socket); err != nil {
		return true
	}
	storage := storageIn(conf)
	if des, err := os.ReadDir(dropins); err == nil {
		for _, de := range des { // read in name order: the last one wins
			if strings.HasSuffix(de.Name(), ".conf") {
				if s := storageIn(dropins + "/" + de.Name()); s != "" {
					storage = s
				}
			}
		}
	}
	return strings.EqualFold(storage, "none")
}

// storageIn is the Storage= setting a journald configuration file holds.
func storageIn(path string) string {
	f, err := os.Open(path) //nolint:gosec // journald's own configuration
	if err != nil {
		return ""
	}
	defer f.Close()
	var v string
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		if k, val, ok := strings.Cut(strings.TrimSpace(sc.Text()), "="); ok && strings.TrimSpace(k) == "Storage" {
			v = strings.TrimSpace(val)
		}
	}
	return v
}

var syslogRE = regexp.MustCompile(`^([A-Z][a-z]{2}) +(\d{1,2}) (\d{2}:\d{2}:\d{2}) (\S+) ([^\s:\[]+)(?:\[(\d+)\])?: (.*)$`)

// ParseSyslogLine reads a traditional syslog line, as auth.log and secure
// hold: "Dec  3 10:11:12 host sshd[1234]: message". The year is not in the
// line: it is this year's, or last year's for a month that has not come.
func ParseSyslogLine(line string) (logblock.Event, bool) {
	return parseSyslog(line, time.Now())
}

func parseSyslog(line string, now time.Time) (logblock.Event, bool) {
	m := syslogRE.FindStringSubmatch(line)
	if m == nil {
		return logblock.Event{}, false
	}
	t, err := time.ParseInLocation("2006 Jan _2 15:04:05", now.Format("2006")+" "+m[1]+" "+m[2]+" "+m[3], now.Location())
	if err != nil {
		return logblock.Event{}, false
	}
	if t.After(now.Add(48 * time.Hour)) {
		t = t.AddDate(-1, 0, 0)
	}
	e := logblock.Event{Time: t.UTC(), Source: SourceFile, Level: "info", ID: m[5], Message: m[7],
		Fields: map[string]string{"host": m[4], "identifier": m[5]}}
	if m[6] != "" {
		e.Fields["pid"] = m[6]
	}
	return e, true
}
