package hardware

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Constructed answers from the ACS and NVM Express layouts, not captured from
// a drive.

// ataLogEntry is one descriptor of the SMART self-test log: the test's
// subcommand, the status byte and the drive's hours.
type ataLogEntry struct {
	test, status uint8
	hours        uint16
}

// ataSelfTestLogBytes is log 06h with the entries, the oldest first, so that
// the latest is the last one; the index points at it.
func ataSelfTestLogBytes(entries ...ataLogEntry) []byte {
	b := make([]byte, 512)
	binary.LittleEndian.PutUint16(b, 1)
	for i, e := range entries {
		d := b[2+i*24:]
		d[0], d[1] = e.test, e.status
		binary.LittleEndian.PutUint16(d[2:], e.hours)
	}
	b[508] = byte(len(entries))
	return sum(b)
}

// nvmeLogEntry is one entry of the Device Self-test log.
type nvmeLogEntry struct {
	code, result uint8
	hours        uint64
}

// nvmeSelfTestLogBytes is log 06h with the entries, the latest first; the
// others are unused (result 0Fh). current is the current operation.
func nvmeSelfTestLogBytes(current uint8, entries ...nvmeLogEntry) []byte {
	b := make([]byte, 564)
	b[0] = current
	for i := range 20 {
		e := b[4+i*28:]
		if i >= len(entries) {
			e[0] = 0x0F
			continue
		}
		e[0] = entries[i].code<<4 | entries[i].result
		binary.LittleEndian.PutUint64(e[4:], entries[i].hours)
	}
	return b
}

func TestParseATASelfTestLog(t *testing.T) {
	// Oldest first: a failed short test, an extended one that passed, a
	// test the host aborted, and a short one still running.
	log := ataSelfTestLogBytes(
		ataLogEntry{0x01, 0x70, 100}, ataLogEntry{0x02, 0x00, 200}, ataLogEntry{0x81, 0x10, 300}, ataLogEntry{0x01, 0xF9, 400})
	got, err := parseATASelfTestLog(log)
	if err != nil {
		t.Fatal(err)
	}
	want := []agentproto.SelfTestEntry{
		{Test: "short", Outcome: "running", Hours: 400}, {Test: "short", Outcome: "aborted", Hours: 300},
		{Test: "extended", Outcome: "passed", Hours: 200}, {Test: "short", Outcome: "failed", Hours: 100},
	}
	if !slices.Equal(got, want) {
		t.Fatalf("entries %+v, want %+v", got, want)
	}
	out, hours := selfTestFacts(got, nil)
	if !sameFact(out, read(agentproto.SelfTestPassed)) || !sameFact(hours, read(200)) {
		t.Errorf("facts %s, %s: the latest completed test is the extended one", factString(out), factString(hours))
	}
}

func TestATAOutcomes(t *testing.T) {
	for status, want := range map[uint8]string{0: "passed", 1: "aborted", 2: "aborted", 3: "failed", 4: "failed", 5: "failed",
		6: "failed", 7: "failed", 8: "failed", 9: "aborted", 14: "aborted", 15: "running"} {
		if got := ataOutcome(status); got != want {
			t.Errorf("status %d: %s, want %s", status, got, want)
		}
	}
	for n, want := range map[uint8]string{1: "short", 0x81: "short", 2: "extended", 0x82: "extended", 3: "other", 4: "other", 0x7F: "other"} {
		if got := ataTestName(n); got != want {
			t.Errorf("test %d: %s, want %s", n, got, want)
		}
	}
}

func TestATASelfTestLogWraps(t *testing.T) {
	// 21 descriptors, the latest in slot 3 (index 3): the order runs 3, 2, 1,
	// then 21, 20, ...
	b := make([]byte, 512)
	for slot := range 21 {
		d := b[2+slot*24:]
		d[0], d[1] = 1, 0
		binary.LittleEndian.PutUint16(d[2:], uint16(slot+1)) //nolint:gosec // small
	}
	b[508] = 3
	got, err := parseATASelfTestLog(sum(b))
	if err != nil || len(got) != 21 {
		t.Fatalf("%d entries, %v", len(got), err)
	}
	for i, e := range got[:4] {
		if want := []int64{3, 2, 1, 21}[i]; e.Hours != want {
			t.Errorf("entry %d: %d hours, want %d", i, e.Hours, want)
		}
	}
}

func TestParseATASelfTestLogRefuses(t *testing.T) {
	good := ataSelfTestLogBytes(ataLogEntry{1, 0, 5})
	bad := slices.Clone(good)
	bad[10] ^= 0xFF
	idx := slices.Clone(good)
	idx[508] = 22
	idx = sum(idx)
	for name, b := range map[string][]byte{"short": good[:100], "checksum": bad, "index": idx} {
		if _, err := parseATASelfTestLog(b); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	if got, err := parseATASelfTestLog(ataSelfTestLogBytes()); err != nil || got != nil {
		t.Errorf("an empty log: %v, %v", got, err)
	}
}

func TestParseNVMeSelfTestLog(t *testing.T) {
	log := nvmeSelfTestLogBytes(1,
		nvmeLogEntry{2, 7, 900}, nvmeLogEntry{1, 0, 800}, nvmeLogEntry{1, 2, 700}, nvmeLogEntry{0xE, 5, 600})
	got, running, err := parseNVMeSelfTestLog(log)
	if err != nil || !running {
		t.Fatalf("%v, running %v", err, running)
	}
	want := []agentproto.SelfTestEntry{
		{Test: "extended", Outcome: "failed", Hours: 900}, {Test: "short", Outcome: "passed", Hours: 800},
		{Test: "short", Outcome: "aborted", Hours: 700}, {Test: "other", Outcome: "failed", Hours: 600},
	}
	if !slices.Equal(got, want) {
		t.Fatalf("entries %+v, want %+v", got, want)
	}
	out, hours := selfTestFacts(got, nil)
	if !sameFact(out, read(agentproto.SelfTestFailed)) || !sameFact(hours, read(900)) {
		t.Errorf("facts %s, %s", factString(out), factString(hours))
	}
	for result, want := range map[uint8]string{0: "passed", 1: "aborted", 2: "aborted", 3: "aborted", 4: "aborted", 5: "failed", 6: "failed", 7: "failed", 8: "aborted", 9: "aborted"} {
		if got := nvmeOutcome(result); got != want {
			t.Errorf("result %d: %s, want %s", result, got, want)
		}
	}
	if _, _, err := parseNVMeSelfTestLog(log[:100]); err == nil {
		t.Error("a short log was accepted")
	}
	if got, running, err := parseNVMeSelfTestLog(nvmeSelfTestLogBytes(0)); err != nil || running || len(got) != 0 {
		t.Errorf("an empty log: %v, %v, %v", got, running, err)
	}
	// Hours above what a fact holds are not a value.
	huge := nvmeSelfTestLogBytes(0, nvmeLogEntry{1, 0, 1 << 63})
	if got, _, _ := parseNVMeSelfTestLog(huge); got[0].Hours != -1 {
		t.Errorf("hours %d, want -1", got[0].Hours)
	}
}

func TestSelfTestFactsNoCompletedTest(t *testing.T) {
	only := []agentproto.SelfTestEntry{{Test: "short", Outcome: "aborted", Hours: 1}, {Test: "short", Outcome: "running", Hours: 2}}
	for name, entries := range map[string][]agentproto.SelfTestEntry{"none": nil, "aborted and running": only} {
		out, hours := selfTestFacts(entries, nil)
		want := notRead(agentproto.FactUnsupported, agentproto.ReasonNoSelfTest)
		if !sameFact(out, want) || !sameFact(hours, want) {
			t.Errorf("%s: %s, %s", name, factString(out), factString(hours))
		}
	}
	out, _ := selfTestFacts(nil, badChecksum("SMART self-test log"))
	if out.State != agentproto.FactUnknown || out.Reason != agentproto.ReasonBadChecksum {
		t.Errorf("a log that could not be read: %s", factString(out))
	}
	out, hours := selfTestFacts([]agentproto.SelfTestEntry{{Test: "short", Outcome: "passed", Hours: -1}}, nil)
	if !sameFact(out, read(0)) || hours.State != agentproto.FactUnknown {
		t.Errorf("a pass with no hours: %s, %s", factString(out), factString(hours))
	}
}

// selfTestATA is a drive that keeps the self-test log, with the answers of a
// whole reading, and answers a start as a drive does.
func selfTestATA(t *testing.T, log []byte) *fakeATA {
	d := failingDrive(t)
	d.answers[smartReadLog(logDirectory, 1)] = answer{data: directoryBytes(map[uint8]uint16{
		logSummaryErrors: 1, logDeviceStatistics: 8, logSelfTest: 1,
	})}
	d.answers[smartReadLog(logSelfTest, 1)] = answer{data: log}
	d.answers[ataSelfTestShort] = answer{regs: registers(0, 0x4F, 0xC2)}
	d.answers[ataSelfTestExtended] = answer{regs: registers(0, 0x4F, 0xC2)}
	return d
}

func TestReadATAReadsTheSelfTestLogAndNeverStartsATest(t *testing.T) {
	d := selfTestATA(t, ataSelfTestLogBytes(ataLogEntry{0x02, 0x00, 5}, ataLogEntry{0x01, 0x70, 35_000}))
	h, err := readATA(d, false)
	if err != nil {
		t.Fatal(err)
	}
	wantFacts2(t, h, read(agentproto.SelfTestFailed), read(35_000))
	for _, name := range d.sent {
		if strings.Contains(name, "EXECUTE") || name == "" {
			t.Errorf("a reading sent %q", name)
		}
	}
	if !slices.Contains(d.sent, "SMART READ LOG 06h") {
		t.Errorf("the log was not read: %v", d.sent)
	}
}

func wantFacts2(t *testing.T, h agentproto.DiskHealth, outcome, hours agentproto.Fact) {
	t.Helper()
	if !sameFact(h.SelfTest, outcome) || !sameFact(h.SelfTestHours, hours) {
		t.Errorf("self-test %s, hours %s; want %s, %s", factString(h.SelfTest), factString(h.SelfTestHours), factString(outcome), factString(hours))
	}
}

func TestReadATASelfTestLogNotKeptOrBroken(t *testing.T) {
	// No directory entry: not kept, and the log is not tried.
	h, err := readATA(failingDrive(t), false)
	if err != nil {
		t.Fatal(err)
	}
	wantFacts2(t, h, notKept, notKept)
	// A log with a bad checksum is the fact's own state; the reading stands.
	bad := ataSelfTestLogBytes(ataLogEntry{1, 0, 1})
	bad[3] ^= 1
	h, err = readATA(selfTestATA(t, bad), false)
	if err != nil {
		t.Fatal(err)
	}
	if h.SelfTest.State != agentproto.FactUnknown || h.SelfTest.Reason != agentproto.ReasonBadChecksum {
		t.Errorf("self-test %s", factString(h.SelfTest))
	}
	// A timeout while reading it fails the reading, as at any step.
	d := selfTestATA(t, nil)
	d.answers[smartReadLog(logSelfTest, 1)] = answer{err: timedOut("stuck")}
	if _, err := readATA(d, false); !is(err, agentproto.ReasonTimeout) {
		t.Errorf("a timeout: %v", err)
	}
}

// startingNVMe is an NVMe drive that keeps the self-test log and starts a
// test.
type startingNVMe struct {
	*fakeNVMe
	started []nvmeCommand
	err     error
}

func (d *startingNVMe) startSelfTest(c nvmeCommand) error {
	if err := checkNVMeStart(c); err != nil {
		d.t.Errorf("a command not on the start list: %v", err)
		return err
	}
	d.started = append(d.started, c)
	return d.err
}

func selfTestNVMe(t *testing.T, oacs uint16, log []byte) *startingNVMe {
	id := identifyControllerBytes(343)
	binary.LittleEndian.PutUint16(id[256:], oacs)
	d := nvmeDrive(t, healthLogBytes(0, 310, 100, 10, 3, nil), id)
	if log != nil {
		d.answers[nvmeSelfTestLog] = answer{data: log}
	}
	return &startingNVMe{fakeNVMe: d}
}

func TestReadNVMeReadsTheSelfTestLog(t *testing.T) {
	d := selfTestNVMe(t, 1<<4, nvmeSelfTestLogBytes(0, nvmeLogEntry{1, 0, 77}))
	h, err := readNVMe(d)
	if err != nil {
		t.Fatal(err)
	}
	wantFacts2(t, h, read(agentproto.SelfTestPassed), read(77))
	if len(d.started) != 0 {
		t.Error("a reading started a test")
	}
	// A controller without the command keeps no log.
	h, err = readNVMe(selfTestNVMe(t, 0, nil))
	if err != nil {
		t.Fatal(err)
	}
	wantFacts2(t, h, notKept, notKept)
	// Supported, but the log is refused: the fact's state, not the reading's.
	h, err = readNVMe(selfTestNVMe(t, 1<<4, nil))
	if err != nil {
		t.Fatal(err)
	}
	if h.SelfTest.State != agentproto.FactUnsupported || h.SelfTest.Reason != agentproto.ReasonDeviceRefused {
		t.Errorf("self-test %s", factString(h.SelfTest))
	}
	// A timeout reading it fails the reading.
	t2 := selfTestNVMe(t, 1<<4, nil)
	t2.answers[nvmeSelfTestLog] = answer{err: timedOut("stuck")}
	if _, err := readNVMe(t2); !is(err, agentproto.ReasonTimeout) {
		t.Errorf("a timeout: %v", err)
	}
}

func resultOf(t *testing.T, line string) (ok bool, code string, data agentproto.DiskSelfTestResult) {
	t.Helper()
	lines := strings.Split(strings.TrimSpace(line), "\n")
	body, found := strings.CutPrefix(lines[len(lines)-1], agentproto.NativeResultPrefix)
	if !found {
		t.Fatalf("not a result line: %q", line)
	}
	var env struct {
		OK    bool                          `json:"ok"`
		Data  agentproto.DiskSelfTestResult `json:"data"`
		Error struct{ Code string }         `json:"error"`
	}
	if err := json.Unmarshal([]byte(body), &env); err != nil {
		t.Fatal(err)
	}
	return env.OK, env.Error.Code, env.Data
}

func TestATASelfTestJob(t *testing.T) {
	short := agentproto.DiskSelfTestParams{Action: agentproto.SelfTestShort, Disk: "PhysicalDrive1"}
	idle := ataSelfTestLogBytes(ataLogEntry{0x01, 0x00, 5})

	d := selfTestATA(t, idle)
	res, err := ataSelfTest(d, short, agentproto.DiskSelfTestResult{})
	if err != nil || !res.Started {
		t.Fatalf("start: %+v, %v", res, err)
	}
	if last := d.sent[len(d.sent)-1]; last != "" { // a start has no name in the read list
		t.Errorf("the last command was %q", last)
	}
	// The extended test is its own command.
	d2 := selfTestATA(t, idle)
	d2.answers[ataSelfTestExtended] = answer{regs: registers(0, 0x4F, 0xC2)}
	if res, err := ataSelfTest(d2, agentproto.DiskSelfTestParams{Action: agentproto.SelfTestExtended}, agentproto.DiskSelfTestResult{}); err != nil || !res.Started {
		t.Fatalf("extended: %+v, %v", res, err)
	}

	// The log action reads and starts nothing.
	d3 := selfTestATA(t, idle)
	res, err = ataSelfTest(d3, agentproto.DiskSelfTestParams{Action: agentproto.SelfTestLog}, agentproto.DiskSelfTestResult{})
	if err != nil || res.Started || len(res.Entries) != 1 {
		t.Fatalf("log: %+v, %v", res, err)
	}
	for _, name := range d3.sent {
		if name == "" {
			t.Error("the log action sent a start")
		}
	}

	// A running test is not replaced.
	d4 := selfTestATA(t, ataSelfTestLogBytes(ataLogEntry{0x02, 0xF5, 9}))
	if _, err := ataSelfTest(d4, short, agentproto.DiskSelfTestResult{}); err == nil || !strings.Contains(selfTestError(err), "already running") {
		t.Errorf("a running test: %v", err)
	}
	for _, name := range d4.sent {
		if name == "" {
			t.Error("a test was started over a running one")
		}
	}

	// SMART off and no SMART are refused before anything is sent; a drive
	// that keeps no log is refused; a drive that aborts the command says so.
	for name, id := range map[string][]byte{"smart off": identifyBytes(true, false, false), "no smart": identifyBytes(false, false, false)} {
		d := selfTestATA(t, idle)
		d.answers[ataIdentify] = answer{data: id}
		if _, err := ataSelfTest(d, short, agentproto.DiskSelfTestResult{}); err == nil {
			t.Errorf("%s: started", name)
		}
	}
	d5 := failingDrive(t)
	if _, err := ataSelfTest(d5, short, agentproto.DiskSelfTestResult{}); !is(err, agentproto.ReasonNoSelfTest) {
		t.Errorf("no log: %v", err)
	}
	d6 := selfTestATA(t, idle)
	delete(d6.answers, ataSelfTestShort)
	if _, err := ataSelfTest(d6, short, agentproto.DiskSelfTestResult{}); !is(err, agentproto.ReasonDeviceRefused) {
		t.Errorf("refused start: %v", err)
	}
}

func TestNVMeSelfTestJob(t *testing.T) {
	short := agentproto.DiskSelfTestParams{Action: agentproto.SelfTestShort}
	d := selfTestNVMe(t, 1<<4, nvmeSelfTestLogBytes(0, nvmeLogEntry{1, 0, 5}))
	res, err := nvmeSelfTest(d, short, agentproto.DiskSelfTestResult{})
	if err != nil || !res.Started || len(d.started) != 1 || d.started[0] != nvmeSelfTestShort {
		t.Fatalf("short: %+v, %v, %v", res, err, d.started)
	}
	d = selfTestNVMe(t, 1<<4, nvmeSelfTestLogBytes(0))
	if _, err := nvmeSelfTest(d, agentproto.DiskSelfTestParams{Action: agentproto.SelfTestExtended}, agentproto.DiskSelfTestResult{}); err != nil || d.started[0] != nvmeSelfTestExtended {
		t.Fatalf("extended: %v, %v", err, d.started)
	}
	d = selfTestNVMe(t, 1<<4, nvmeSelfTestLogBytes(1))
	if _, err := nvmeSelfTest(d, short, agentproto.DiskSelfTestResult{}); err == nil || len(d.started) != 0 {
		t.Errorf("over a running test: %v, %v", err, d.started)
	}
	d = selfTestNVMe(t, 0, nil)
	if _, err := nvmeSelfTest(d, short, agentproto.DiskSelfTestResult{}); !is(err, agentproto.ReasonNoSelfTest) {
		t.Errorf("no support: %v", err)
	}
	d = selfTestNVMe(t, 1<<4, nvmeSelfTestLogBytes(0, nvmeLogEntry{2, 6, 9}))
	res, err = nvmeSelfTest(d, agentproto.DiskSelfTestParams{Action: agentproto.SelfTestLog}, agentproto.DiskSelfTestResult{})
	if err != nil || len(res.Entries) != 1 || res.Entries[0].Outcome != "failed" || len(d.started) != 0 {
		t.Fatalf("log: %+v, %v", res, err)
	}
	// A transport that only queries cannot start a test.
	if _, err := nvmeSelfTest(d.fakeNVMe, short, agentproto.DiskSelfTestResult{}); !is(err, agentproto.ReasonProtocolNotRead) {
		t.Errorf("a transport that only queries: %v", err)
	}
	// A start the drive refuses is the drive's refusal.
	d = selfTestNVMe(t, 1<<4, nvmeSelfTestLogBytes(0))
	d.err = deviceRefused("NVMe status 002h")
	if _, err := nvmeSelfTest(d, short, agentproto.DiskSelfTestResult{}); !is(err, agentproto.ReasonDeviceRefused) {
		t.Errorf("a refused start: %v", err)
	}
}

func TestSelfTestErrorWords(t *testing.T) {
	for _, c := range []struct {
		err  error
		want string
	}{
		{fail(agentproto.FactUnknown, agentproto.ReasonAccessDenied, ""), "refused access"},
		{deviceRefused("status 2"), "does not take this command: status 2."},
		{timedOut("x"), "did not answer"},
		{fail(agentproto.FactUnavailable, agentproto.ReasonSMARTOff, ""), "turned off"},
		{errors.New("plain"), "could not be used"},
	} {
		if got := selfTestError(c.err); !strings.Contains(got, c.want) {
			t.Errorf("%v: %q, want %q", c.err, got, c.want)
		}
	}
}

// RunSelfTest's argument checks run before any disk is touched.
func TestRunSelfTestRefusesBadParams(t *testing.T) {
	r := &Reader{}
	line := r.RunSelfTest(context.Background(), agentproto.DiskSelfTestParams{Action: "abort", Disk: "PhysicalDrive0"})
	if ok, code, _ := resultOf(t, line); ok || code != "bad_params" {
		t.Errorf("%q", line)
	}
}

func TestNVMeStartCommandBuffer(t *testing.T) {
	le := binary.LittleEndian
	b := nvmeStartCommand(nvmeSelfTestExtended)
	if len(b) != 144 {
		t.Fatalf("%d bytes", len(b))
	}
	for off, want := range map[int]uint32{0: 1, 4: 84, 8: 3, 24: 64, 40: 30, 56: 1, 32: 0, 36: 0, 28: 0, 80 + 4: 0xFFFFFFFF, 80 + 40: 2, 80 + 44: 0} {
		if got := le.Uint32(b[off:]); got != want {
			t.Errorf("offset %d: %#x, want %#x", off, got, want)
		}
	}
	if b[80] != 0x14 {
		t.Errorf("opcode %#x, want 14h", b[80])
	}
	// The short test differs only in the self-test code.
	s := nvmeStartCommand(nvmeSelfTestShort)
	if le.Uint32(s[80+40:]) != 1 {
		t.Error("short is not STC 1")
	}
}

func TestNVMeStartAnswer(t *testing.T) {
	le := binary.LittleEndian
	ans := func(status, code uint32) []byte {
		b := nvmeStartCommand(nvmeSelfTestShort)
		le.PutUint32(b[16:], status)
		le.PutUint32(b[20:], code)
		return b
	}
	if err := nvmeStartAnswer(ans(1, 0), 144); err != nil {
		t.Errorf("success: %v", err)
	}
	if err := nvmeStartAnswer(ans(2, 0x20B), 144); !is(err, agentproto.ReasonDeviceRefused) || !strings.Contains(err.Error(), "20Bh") {
		t.Errorf("an NVMe error: %v", err)
	}
	if err := nvmeStartAnswer(ans(0xFF, 0), 144); !is(err, agentproto.ReasonStorageDriver) {
		t.Errorf("not supported: %v", err)
	}
	if err := nvmeStartAnswer(ans(5, 0), 144); !is(err, agentproto.ReasonIOError) {
		t.Errorf("busy: %v", err)
	}
	if err := nvmeStartAnswer(ans(1, 0), 20); !is(err, agentproto.ReasonBadAnswer) {
		t.Errorf("a short answer: %v", err)
	}
}

// Only the two start commands are on the start lists, and a change of any
// field of either is refused.
func TestStartCommandsAreExactlyTheTwo(t *testing.T) {
	for c := range ataStartNames {
		for what, m := range ataMutations(c) {
			if _, ok := ataStartNames[m]; ok {
				continue
			}
			if _, ok := ataNames[m]; ok {
				continue
			}
			if err := checkATA(m); !errors.Is(err, errNotAllowed) {
				t.Errorf("start command with %s changed: %v", what, err)
			}
		}
	}
	for c := range nvmeStartNames {
		for what, m := range nvmeMutations(c) {
			if _, ok := nvmeStartNames[m]; ok {
				continue
			}
			if err := checkNVMeStart(m); !errors.Is(err, errNotAllowed) {
				t.Errorf("NVMe start command with %s changed: %v", what, err)
			}
		}
		// A start is not a read, and a read is not a start.
		if err := checkNVMe(c); !errors.Is(err, errNotAllowed) {
			t.Errorf("a start command passes the read check: %v", err)
		}
	}
	for c := range nvmeNames {
		if err := checkNVMeStart(c); !errors.Is(err, errNotAllowed) {
			t.Errorf("a read passes the start check: %v", err)
		}
	}
	// SMART ENABLE and DISABLE, and the captive and abort subcommands, are not
	// on any list.
	for _, f := range []uint16{0xD8, 0xD9} {
		c := ataSelfTestShort
		c.features = f
		if err := checkATA(c); err == nil {
			t.Errorf("feature %02Xh accepted", f)
		}
	}
	for _, sub := range []uint64{0x00, 0x03, 0x04, 0x7F, 0x81, 0x82, 0x84, 0xFF} {
		c := ataSelfTestShort
		c.lba = smartLBA | sub
		if err := checkATA(c); err == nil {
			t.Errorf("subcommand %02Xh accepted", sub)
		}
	}
}
