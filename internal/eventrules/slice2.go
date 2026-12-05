package eventrules

import (
	"errors"
	"regexp"
	"strings"
	"time"
)

// Slice 2 of ADR-0068: presets, counts, archived logs and the lines a file
// of events is cut from. The presets and the rules for an archive's name
// live here, in the one set of rules both sides compile.

// Preset is a saved filter for one of the diagnostics the requirement names.
// Presets are shared by everyone; a person's own are saved searches.
type Preset struct {
	Key         string      `json:"key"`
	Name        string      `json:"name"`
	Description string      `json:"description"`
	Channels    []string    `json:"channels"`
	Providers   []string    `json:"providers,omitempty"`
	IDs         []IDRange   `json:"ids,omitempty"`
	Levels      []int       `json:"levels,omitempty"`
	Time        *TimeFilter `json:"time,omitempty"`
	// Sensitive says the preset reads the Security log, which needs
	// permission to see it.
	Sensitive bool `json:"sensitive,omitempty"`
	// Confirmed says every provider and ID was checked against a page of
	// Microsoft's; the others are the ADR's candidates and are listed so.
	Confirmed bool `json:"confirmed,omitempty"`
}

func ids(n ...int) []IDRange {
	out := make([]IDRange, len(n))
	for i, v := range n {
		out[i] = IDRange{From: v}
	}
	return out
}

var last7 = &TimeFilter{Last: "7d"}

// Presets are the diagnostics the console offers (ADR-0068, Presets, counts
// and saved searches). A preset's providers and IDs are alternatives within
// each filter, so a preset can match a little more than its table's pairs;
// it never matches less.
func Presets() []Preset {
	return []Preset{
		{Key: "unexpected-shutdowns", Name: "Unexpected shutdowns", Channels: []string{"System"},
			Description: "Kernel-Power 41 and 6008, with planned (1074) and clean (6006) shutdowns beside them.",
			Providers:   []string{"Microsoft-Windows-Kernel-Power", "EventLog", "User32"}, IDs: ids(41, 6008, 1074, 6006), Time: last7, Confirmed: true},
		{Key: "blue-screens", Name: "Blue screens", Channels: []string{"System"},
			Description: "A restart after a bug check: Kernel-Power 41, the bug check report (1001) and volmgr 46.",
			Providers:   []string{"Microsoft-Windows-Kernel-Power", "Microsoft-Windows-WER-SystemErrorReporting", "volmgr"}, IDs: ids(41, 1001, 46), Time: last7},
		{Key: "disk-storage", Name: "Disk and storage errors", Channels: []string{"System"},
			Description: "Disk, file system and volume errors: bad blocks, retried and reset requests, a disk removed without warning, and a file system that needs chkdsk.",
			Providers:   []string{"disk", "Ntfs", "Microsoft-Windows-Ntfs", "volmgr", "storahci", "stornvme", "storport"}, IDs: ids(7, 11, 51, 55, 98, 129, 153, 157, 46), Levels: []int{1, 2, 3}, Time: last7},
		{Key: "update-failures", Name: "Windows Update failures", Channels: []string{"System", "Microsoft-Windows-WindowsUpdateClient/Operational"},
			Description: "Windows Update could not install an update.",
			Providers:   []string{"Microsoft-Windows-WindowsUpdateClient"}, IDs: ids(20, 25, 31), Time: last7},
		{Key: "service-crashes", Name: "Service crashes", Channels: []string{"System"},
			Description: "A service stopped unexpectedly, failed to start or timed out.",
			Providers:   []string{"Service Control Manager"}, IDs: ids(7031, 7034, 7023, 7024, 7000, 7009), Time: last7},
		{Key: "app-crashes", Name: "Application crashes", Channels: []string{"Application"},
			Description: "A program crashed or stopped responding.",
			Providers:   []string{"Application Error", "Application Hang", "Windows Error Reporting"}, IDs: ids(1000, 1002, 1001), Time: last7},
		{Key: "auth-failures", Name: "Authentication failures", Channels: []string{"Security"},
			Description: "Failed sign-ins (4625) and failed Kerberos pre-authentication (4771, on domain controllers). Needs permission to see the Security log.",
			IDs:         ids(4625, 4771), Time: last7, Sensitive: true, Confirmed: true},
		{Key: "driver-errors", Name: "Driver errors", Channels: []string{"System"},
			Description: "A driver failed to load or start.",
			Providers:   []string{"Service Control Manager", "Microsoft-Windows-Kernel-PnP"}, IDs: ids(7026, 219), Levels: []int{1, 2, 3}, Time: last7},
		{Key: "hardware-whea", Name: "Hardware errors and WHEA", Channels: []string{"System"},
			Description: "Hardware errors reported by Windows.",
			Providers:   []string{"Microsoft-Windows-WHEA-Logger"}, IDs: ids(1, 17, 18, 19, 46, 47), Time: last7},
		{Key: "network-problems", Name: "Network connectivity problems", Channels: []string{"System", "Microsoft-Windows-NetworkProfile/Operational"},
			Description: "DNS lookups that failed and networks that went away.",
			Providers:   []string{"Microsoft-Windows-DNS-Client", "Microsoft-Windows-NetworkProfile"}, IDs: ids(1014, 10001), Time: last7},
		{Key: "hyperv-vm-problems", Name: "Hyper-V virtual machine problems", Channels: []string{"Microsoft-Windows-Hyper-V-VMMS-Admin", "Microsoft-Windows-Hyper-V-Worker-Admin"},
			Description: "Critical, error and warning events of the Hyper-V management service and the virtual machine workers: a machine that reset, crashed or failed to start. Shown only on a Hyper-V host.",
			Levels:      []int{1, 2, 3}, Time: last7},
	}
}

// PresetByKey finds a preset.
func PresetByKey(key string) (Preset, bool) {
	for _, p := range Presets() {
		if p.Key == key {
			return p, true
		}
	}
	return Preset{}, false
}

// Count buckets.
const (
	BucketHour = "hour"
	BucketDay  = "day"
)

// SummaryBucket says how a count over the time filter is grouped: by the hour
// for ranges of up to 7 days, by the day up to 90. A count needs a range with
// a start. An open end is now.
func SummaryBucket(t *TimeFilter, now time.Time) (string, error) {
	if t == nil {
		return "", errors.New("a count needs a time range")
	}
	var span time.Duration
	if d, ok := relativeRanges[t.Last]; ok {
		span = d
	} else {
		from, to := t.Window(now)
		if from.IsZero() {
			return "", errors.New("a count needs a start time")
		}
		if to.IsZero() {
			to = now
		}
		span = to.Sub(from)
	}
	switch {
	case span <= SummaryHourly:
		return BucketHour, nil
	case span <= SummaryDaily:
		return BucketDay, nil
	}
	return "", errors.New("a count covers at most 90 days")
}

// Result lines of slice 2.
const (
	LineSummary = "summary"
	LineArchive = "archive"
	LineFile    = "file"
)

// SummaryGroup counts the events of one provider, ID and level.
type SummaryGroup struct {
	Provider string `json:"provider"`
	ID       int    `json:"id"`
	Level    int    `json:"level"`
	Count    int64  `json:"count"`
}

// SummaryBucket1 counts the events of one hour or day, which starts at Start
// (UTC).
type SummaryBucket1 struct {
	Start string `json:"start"`
	Count int64  `json:"count"`
}

// Summary is a count's result: the largest groups and the counts per bucket.
type Summary struct {
	T      string `json:"t"`
	Bucket string `json:"bucket"`
	Total  int64  `json:"total"`
	// Groups are the largest SummaryGroups groups, largest first; Omitted is
	// how many groups were left out.
	Groups  []SummaryGroup   `json:"groups"`
	Omitted int              `json:"omitted,omitempty"`
	Buckets []SummaryBucket1 `json:"buckets"`
}

// ArchiveLine is one archived log in the computer's log folder: the file's
// name without its extension, which is what a query names, the channel the
// name gives, and the file's size and time.
type ArchiveLine struct {
	T        string `json:"t"`
	Name     string `json:"name"`
	Channel  string `json:"channel"`
	Size     int64  `json:"size"`
	Modified string `json:"modified"`
}

// File kinds a run hands back (ADR-0068, Export, slice 5).
const (
	FileEvtx   = "evtx"
	FileJSONL  = "jsonl"
	FileBackup = "backup"
)

// FileLine says a run wrote a file the agent will upload: Name is the file
// as stored, Size and SHA256 are its own (before the agent compresses it).
// Count is the events in a file of lines.
type FileLine struct {
	T      string `json:"t"`
	Kind   string `json:"kind"`
	Name   string `json:"name"`
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
	Count  int64  `json:"count,omitempty"`
}

// archiveName matches the names Windows gives an archived log: Archive-, the
// channel with a slash written %4, and the time it was archived.
var archiveName = regexp.MustCompile(`^(?i)Archive-(.+)-\d{4}(?:-\d{2}){5}-\d{3}$`)

// IsArchive reports whether a name is an archived log's.
func IsArchive(name string) bool { return archiveName.MatchString(name) }

// ArchiveChannel is the channel an archive's name gives, with %4 as a slash,
// and false for a name that is not an archive's.
func ArchiveChannel(name string) (string, bool) {
	m := archiveName.FindStringSubmatch(name)
	if m == nil {
		return "", false
	}
	return strings.ReplaceAll(m[1], "%4", "/"), true
}

// ValidArchiveName checks a name a query may use for a file: an archive's
// name, with no path in it. It does not say the file exists.
func ValidArchiveName(name string) bool {
	return IsArchive(name) && !strings.ContainsAny(name, `/\:*?"<>|`) && !strings.Contains(name, "..")
}
