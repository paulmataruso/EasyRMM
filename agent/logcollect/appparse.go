package logcollect

import (
	"encoding/json"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/internal/logblock"
)

// Parsers of the lines of the catalog's log files. Each reads one line and
// reports false for a line that is not an event (a header, a blank, a
// continuation); the source is filled in by the reader.

// LineParser reads one line of a log file.
type LineParser func(line string) (logblock.Event, bool)

// ParserFor returns the parser of a catalog format. The W3C and DHCP parsers
// remember the column names a file's header gave, so each reader gets its own.
func ParserFor(format string) LineParser {
	switch format {
	case "nginx-error":
		return ParseNginxError
	case "apache-error":
		return ParseApacheError
	case "combined":
		return ParseCombined
	case "docker-json":
		return ParseDockerJSON
	case "w3c":
		return (&w3c{def: iisFields}).parse
	case "httperr":
		return (&w3c{def: httperrFields, httperr: true}).parse
	case "dhcp-audit":
		return ParseDHCPAudit
	}
	return nil
}

var nginxErrRE = regexp.MustCompile(`^(\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}) \[(\w+)\] (\d+)#\d+: (?:\*(\d+) )?(.*)$`)

// nginxTail finds ", client: 1.2.3.4, server: example.com, request: ..." at the
// end of an error line.
var nginxTailRE = regexp.MustCompile(`, (client|server|request|upstream|host|referrer): ("[^"]*"|[^,]*)`)

func errLevel(l string) string {
	switch strings.ToLower(l) {
	case "emerg", "alert", "crit", "error", "fatal":
		return "error"
	case "warn", "warning":
		return "warn"
	case "debug", "trace1", "trace2", "trace3", "trace4", "trace5", "trace6", "trace7", "trace8":
		return "debug"
	}
	return "info"
}

// ParseNginxError reads "2026/12/10 04:10:11 [error] 1234#1234: *5 message, client: ...".
func ParseNginxError(line string) (logblock.Event, bool) {
	m := nginxErrRE.FindStringSubmatch(line)
	if m == nil {
		return logblock.Event{}, false
	}
	t, err := time.ParseInLocation("2006/01/02 15:04:05", m[1], time.Local)
	if err != nil {
		return logblock.Event{}, false
	}
	e := logblock.Event{Time: t.UTC(), Level: errLevel(m[2]), Message: m[5], Fields: map[string]string{"pid": m[3], "log": "error"}}
	if m[4] != "" {
		e.Fields["connection"] = m[4]
	}
	for _, kv := range nginxTailRE.FindAllStringSubmatch(m[5], -1) {
		e.Fields[kv[1]] = strings.Trim(kv[2], `"`)
	}
	e.ID = m[2]
	return e, true
}

var apacheErrRE = regexp.MustCompile(`^\[([^\]]+)\] \[([^\]]+)\] (?:\[pid (\d+)(?::tid \d+)?\] )?(?:\[client ([^\]]+)\] )?(.*)$`)

// ParseApacheError reads "[Thu Dec 10 04:10:11.123456 2026] [core:error] [pid 123:tid 4] [client 1.2.3.4:5] message".
func ParseApacheError(line string) (logblock.Event, bool) {
	m := apacheErrRE.FindStringSubmatch(line)
	if m == nil {
		return logblock.Event{}, false
	}
	var t time.Time
	var err error
	for _, layout := range []string{"Mon Jan _2 15:04:05.999999 2006", "Mon Jan _2 15:04:05 2006"} {
		if t, err = time.ParseInLocation(layout, m[1], time.Local); err == nil {
			break
		}
	}
	if err != nil {
		return logblock.Event{}, false
	}
	module, level, ok := strings.Cut(m[2], ":")
	if !ok {
		module, level = "", m[2]
	}
	e := logblock.Event{Time: t.UTC(), Level: errLevel(level), ID: module, Message: m[5], Fields: map[string]string{"log": "error"}}
	if m[3] != "" {
		e.Fields["pid"] = m[3]
	}
	if m[4] != "" {
		host, _, _ := strings.Cut(m[4], ":")
		e.Fields["client"] = host
	}
	return e, true
}

var combinedRE = regexp.MustCompile(`^(\S+) \S+ (\S+) \[([^\]]+)\] "([^"]*)" (\d{3}) (\d+|-)(?: "([^"]*)" "([^"]*)")?`)

// ParseCombined reads the "combined" access log format both web servers write.
// A 5xx response is an error, a 4xx a warning.
func ParseCombined(line string) (logblock.Event, bool) {
	m := combinedRE.FindStringSubmatch(line)
	if m == nil {
		return logblock.Event{}, false
	}
	t, err := time.Parse("02/Jan/2006:15:04:05 -0700", m[3])
	if err != nil {
		return logblock.Event{}, false
	}
	e := logblock.Event{Time: t.UTC(), ID: m[5], Level: "info", Message: m[4] + " " + m[5],
		Fields: map[string]string{"client": m[1], "request": m[4], "status": m[5], "log": "access"}}
	if m[2] != "-" {
		e.Fields["user"] = m[2]
	}
	if m[6] != "-" {
		e.Fields["bytes"] = m[6]
	}
	if m[8] != "" && m[8] != "-" {
		e.Fields["agent"] = m[8]
	}
	switch m[5][0] {
	case '5':
		e.Level = "error"
	case '4':
		e.Level = "warn"
	}
	return e, true
}

// ParseDockerJSON reads a container's json-file log: {"log":"...","stream":"stderr","time":"..."}.
func ParseDockerJSON(line string) (logblock.Event, bool) {
	var d struct {
		Log    string `json:"log"`
		Stream string `json:"stream"`
		Time   string `json:"time"`
	}
	if json.Unmarshal([]byte(line), &d) != nil || d.Time == "" {
		return logblock.Event{}, false
	}
	t, err := time.Parse(time.RFC3339Nano, d.Time)
	if err != nil {
		return logblock.Event{}, false
	}
	e := logblock.Event{Time: t.UTC(), Level: "info", Message: strings.TrimRight(d.Log, "\r\n"), Fields: map[string]string{"stream": d.Stream}}
	if d.Stream == "stderr" {
		e.Level = "warn"
	}
	return e, true
}

// w3c reads the W3C extended format IIS and HTTP.sys write: a "#Fields:" line
// names the columns of the lines after it. A reader that starts in the middle
// of a file has not seen it and uses the defaults.
type w3c struct {
	def     []string
	cols    []string
	httperr bool
}

var (
	iisFields     = strings.Fields("date time s-ip cs-method cs-uri-stem cs-uri-query s-port cs-username c-ip cs(User-Agent) cs(Referer) sc-status sc-substatus sc-win32-status time-taken")
	httperrFields = strings.Fields("date time c-ip c-port s-ip s-port cs-version cs-method cs-uri streamid sc-status s-siteid s-reason s-queuename")
)

func (w *w3c) parse(line string) (logblock.Event, bool) {
	if f, ok := strings.CutPrefix(line, "#Fields:"); ok {
		w.cols = strings.Fields(f)
		return logblock.Event{}, false
	}
	if line == "" || line[0] == '#' {
		return logblock.Event{}, false
	}
	cols := w.cols
	if cols == nil {
		cols = w.def
	}
	vals := strings.Fields(line)
	if len(vals) < 3 {
		return logblock.Event{}, false
	}
	row := make(map[string]string, len(cols))
	for i, c := range cols {
		if i < len(vals) && vals[i] != "-" {
			row[c] = vals[i]
		}
	}
	t, err := time.Parse("2006-01-02 15:04:05", row["date"]+" "+row["time"])
	if err != nil {
		return logblock.Event{}, false
	}
	e := logblock.Event{Time: t.UTC(), Level: "info", ID: row["sc-status"], Fields: map[string]string{}}
	for from, to := range map[string]string{"c-ip": "client", "s-ip": "server", "cs-method": "method", "cs-uri-stem": "uri", "cs-uri": "uri",
		"cs-username": "user", "sc-status": "status", "s-reason": "reason", "time-taken": "time_taken_ms", "s-port": "port", "s-queuename": "queue", "cs(User-Agent)": "agent"} {
		if v, ok := row[from]; ok {
			e.Fields[to] = v
		}
	}
	if w.httperr {
		e.Level = "warn"
		e.Fields["log"] = "httperr"
		e.Message = "HTTP.sys: " + row["s-reason"] + " " + row["cs-method"] + " " + row["cs-uri"] + " " + row["sc-status"]
		return e, true
	}
	e.Fields["log"] = "access"
	e.Message = strings.TrimSpace(row["cs-method"] + " " + row["cs-uri-stem"] + " " + row["sc-status"])
	switch {
	case strings.HasPrefix(row["sc-status"], "5"):
		e.Level = "error"
	case strings.HasPrefix(row["sc-status"], "4"):
		e.Level = "warn"
	}
	return e, true
}

// ParseDHCPAudit reads a Windows DHCP Server audit log line:
// "ID,Date,Time,Description,IP Address,Host Name,MAC Address,..." (local time).
// Rows 13 to 15 (an address in use, a lease denied) and the rogue-server
// detection rows (50 and up) are warnings.
func ParseDHCPAudit(line string) (logblock.Event, bool) {
	f := strings.Split(line, ",")
	if len(f) < 7 {
		return logblock.Event{}, false
	}
	id := strings.TrimSpace(f[0])
	n, err := strconv.Atoi(id)
	if err != nil {
		return logblock.Event{}, false
	}
	t, err := time.ParseInLocation("01/02/06 15:04:05", strings.TrimSpace(f[1])+" "+strings.TrimSpace(f[2]), time.Local)
	if err != nil {
		return logblock.Event{}, false
	}
	e := logblock.Event{Time: t.UTC(), ID: id, Level: "info", Message: strings.TrimSpace(f[3]),
		Fields: map[string]string{"address": strings.TrimSpace(f[4]), "hostname": strings.TrimSpace(f[5]), "mac": strings.TrimSpace(f[6])}}
	if n >= 13 && n <= 15 || n >= 50 {
		e.Level = "warn"
	}
	return e, true
}
