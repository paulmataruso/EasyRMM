package hardware

import (
	"context"
	"encoding/binary"
	"runtime/debug"
	"strconv"
	"strings"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Drive self-tests (ADR-0065, slice 7). Two parts:
//
//   - the drive's self-test log, read with every reading (ata.go, nvme.go) by
//     the read-only commands of the list, and turned into the SelfTest and
//     SelfTestHours facts the server judges;
//   - a job a person asked for (RunSelfTest), which starts the drive's own
//     short or extended test through the same storage APIs, or reads the log.
//     Windows only today: on Linux the signed script runs smartctl.
//
// A reading never starts a test.

// ATA SMART self-test log (log 06h, ACS "SMART self-test log data
// structure"): a revision word, 21 descriptors of 24 bytes, a vendor word, the
// index of the latest descriptor (1 to 21, 0 when there is none), and the
// checksum.
const (
	ataSelfTestCount = 21
	ataSelfTestEntry = 24
	ataSelfTestIndex = 508
)

// parseATASelfTestLog reads the log's entries, the latest first. A
// descriptor of all zeros is unused. Each has the test (LBA low of the
// command that started it), a status byte (the result in bits 7:4, 0Fh a
// test in progress) and the drive's power-on hours at its end.
func parseATASelfTestLog(b []byte) ([]agentproto.SelfTestEntry, error) {
	if len(b) != sector {
		return nil, badAnswer("SMART self-test log: %d bytes, want %d", len(b), sector)
	}
	if !checksummed(b) {
		return nil, badChecksum("SMART self-test log")
	}
	latest := int(b[ataSelfTestIndex])
	if latest == 0 {
		return nil, nil
	}
	if latest > ataSelfTestCount {
		return nil, badAnswer("SMART self-test log: index %d", latest)
	}
	var out []agentproto.SelfTestEntry
	for i := range ataSelfTestCount {
		slot := (latest - 1 - i + ataSelfTestCount) % ataSelfTestCount
		e := b[2+slot*ataSelfTestEntry : 2+(slot+1)*ataSelfTestEntry]
		if allZero(e) {
			continue
		}
		out = append(out, agentproto.SelfTestEntry{
			Test: ataTestName(e[0]), Outcome: ataOutcome(e[1] >> 4), Hours: int64(binary.LittleEndian.Uint16(e[2:4])),
		})
	}
	return out, nil
}

func allZero(b []byte) bool {
	for _, c := range b {
		if c != 0 {
			return false
		}
	}
	return true
}

// ataTestName names the test by its subcommand: 01h and 81h short, 02h and
// 82h extended; the others (conveyance, selective) are "other".
func ataTestName(n uint8) string {
	switch n & 0x7F {
	case smartShortOffline:
		return "short"
	case smartExtendedOff:
		return "extended"
	}
	return "other"
}

// ataOutcome reads the self-test execution status nibble: 0 completed
// without error; 1 aborted by the host and 2 interrupted by a reset (not
// outcomes of the drive); 3 to 8 a failure of one kind or another; 0Fh in
// progress. The reserved values are taken as aborted, never as a pass.
func ataOutcome(status uint8) string {
	switch {
	case status == 0:
		return "passed"
	case status >= 3 && status <= 8:
		return "failed"
	case status == 0x0F:
		return "running"
	}
	return "aborted"
}

// NVMe Device Self-test log (log 06h; NVM Express Base): the current
// operation and its completion, a reserved word, and 20 result entries of
// 28 bytes, the latest first.
const (
	nvmeSelfTestCount  = 20
	nvmeSelfTestEntry  = 28
	nvmeSelfTestHeader = 4
)

// parseNVMeSelfTestLog reads the log: its entries, the latest first, and
// whether a test is running now (the current operation, bits 3:0 of byte 0).
// An entry's result is in bits 3:0 of its first byte (0Fh: unused), its
// test code in bits 7:4, and the power-on hours in bytes 4 to 11.
func parseNVMeSelfTestLog(b []byte) (entries []agentproto.SelfTestEntry, running bool, err error) {
	if len(b) != nvmeSelfTestHeader+nvmeSelfTestCount*nvmeSelfTestEntry {
		return nil, false, badAnswer("NVMe self-test log: %d bytes, want 564", len(b))
	}
	running = b[0]&0x0F != 0
	for i := range nvmeSelfTestCount {
		e := b[nvmeSelfTestHeader+i*nvmeSelfTestEntry : nvmeSelfTestHeader+(i+1)*nvmeSelfTestEntry]
		result := e[0] & 0x0F
		if result == 0x0F {
			continue
		}
		hours := int64(-1)
		if h := binary.LittleEndian.Uint64(e[4:12]); h <= 1<<62 {
			hours = int64(h) //nolint:gosec // bounded above
		}
		out := agentproto.SelfTestEntry{Test: nvmeTestName(e[0] >> 4), Outcome: nvmeOutcome(result), Hours: hours}
		entries = append(entries, out)
	}
	return entries, running, nil
}

// nvmeTestName names a self-test code: 1 short, 2 extended.
func nvmeTestName(code uint8) string {
	switch code {
	case 1:
		return "short"
	case 2:
		return "extended"
	}
	return "other"
}

// nvmeOutcome reads a result: 0 completed without error; 5 a fatal or
// unknown error and 6 and 7 a completed test with failed segments; every
// other value is an abort (by the host, a reset, a namespace removed, a
// format, a sanitize or an unknown reason), not an outcome of the drive.
func nvmeOutcome(result uint8) string {
	switch result {
	case 0:
		return "passed"
	case 5, 6, 7:
		return "failed"
	}
	return "aborted"
}

// selfTestFacts turns a log into the two facts: the outcome of the latest
// test that completed (a test aborted or running is skipped) and its power-on
// hours. A log with no completed test is unsupported (no_self_test); a log
// that could not be read, the failure's fact.
func selfTestFacts(entries []agentproto.SelfTestEntry, err error) (outcome, hours agentproto.Fact) {
	if err != nil {
		f := asFailure(err).fact()
		return f, f
	}
	for _, e := range entries {
		var v int64
		switch e.Outcome {
		case "passed":
			v = agentproto.SelfTestPassed
		case "failed":
			v = agentproto.SelfTestFailed
		default:
			continue
		}
		hours = agentproto.NotRead(agentproto.FactUnknown, agentproto.ReasonNotValid)
		if e.Hours >= 0 {
			hours = agentproto.Read(e.Hours)
		}
		return agentproto.Read(v), hours
	}
	none := agentproto.NotRead(agentproto.FactUnsupported, agentproto.ReasonNoSelfTest)
	return none, none
}

// ataSelfTestLog reads the log where the SMART log directory lists it
// (nothing is tried blind). ok is false when the drive keeps no log.
func ataSelfTestLog(d ataDevice, dir directory) (entries []agentproto.SelfTestEntry, ok bool, err error) {
	if dir == nil || dir.pages(logSelfTest) == 0 {
		return nil, false, nil
	}
	data, _, err := d.ata(smartReadLog(logSelfTest, 1))
	if err != nil {
		return nil, true, err
	}
	entries, err = parseATASelfTestLog(data)
	return entries, true, err
}

// ataSelfTestFacts is a reading's self-test facts. A failure other than a
// fatal one is the facts' own state and does not fail the reading.
func ataSelfTestFacts(d ataDevice, dir directory) (outcome, hours agentproto.Fact, err error) {
	entries, ok, err := ataSelfTestLog(d, dir)
	if fatal(err) {
		return outcome, hours, err
	}
	if !ok {
		notKept := agentproto.NotRead(agentproto.FactUnsupported, agentproto.ReasonNotKept)
		return notKept, notKept, nil
	}
	outcome, hours = selfTestFacts(entries, err)
	return outcome, hours, nil
}

// nvmeSelfTestEntries reads the Device Self-test log.
func nvmeSelfTestEntries(d nvmeDevice) (entries []agentproto.SelfTestEntry, running bool, err error) {
	data, err := d.nvme(nvmeSelfTestLog)
	if err != nil {
		return nil, false, err
	}
	return parseNVMeSelfTestLog(data)
}

// nvmeStarter is an NVMe device that can start a self-test: the Device
// Self-test command is not a query, so a transport that only queries (and
// Linux's today) does not have it.
type nvmeStarter interface {
	nvmeDevice
	// startSelfTest sends one of the two commands of nvmeStartNames.
	startSelfTest(c nvmeCommand) error
}

// RunSelfTest is the native job's handler (agentproto.NativeDiskSelfTest):
// it starts the named disk's own self-test, or reads its log, and returns the
// one result line. A test runs inside the drive and the job ends once the
// drive has accepted it. Nothing else is sent: a start is refused while a
// test is already running, and nothing aborts a test.
func (r *Reader) RunSelfTest(ctx context.Context, p agentproto.DiskSelfTestParams) string {
	bad := func(code, msg string) string {
		return agentproto.NativeResult(agentproto.NativeDiskSelfTestVersion, nil, code, msg)
	}
	switch p.Action {
	case agentproto.SelfTestShort, agentproto.SelfTestExtended, agentproto.SelfTestLog:
	default:
		return bad("bad_params", "The action must be short, extended or log.")
	}
	st := r.Inventory.Storage()
	if st.Virtualization == "container" {
		return bad("unavailable", "The agent runs in a container and cannot reach the drive.")
	}
	for _, d := range st.Disks {
		if d.Name != p.Disk {
			continue
		}
		f, t := r.platform().plan(r.Inventory.Root, d)
		if f != nil {
			return bad("not_testable", "EasyRMM cannot reach this drive ("+f.reason+").")
		}
		done := make(chan string, 1)
		go func() {
			defer func() {
				if x := recover(); x != nil {
					r.log().Error("a self-test failed in the agent", "disk", p.Disk, "panic", x, "stack", string(debug.Stack()))
					done <- bad("agent_error", "The agent failed while talking to the drive.")
				}
			}()
			done <- r.selfTestTarget(t, p)
		}()
		select {
		case out := <-done:
			return out
		case <-ctx.Done():
			return bad("timeout", "The drive did not answer in time.")
		}
	}
	return bad("no_disk", "This computer has no such disk now.")
}

// selfTestTarget tries each path of the target, and for a disk whose bus does
// not tell its protocol NVMe first, then ATA, as a reading does.
func (r *Reader) selfTestTarget(t target, p agentproto.DiskSelfTestParams) string {
	var last string
	for _, path := range t.paths {
		protos := []protocol{t.proto}
		if t.proto == protoEither {
			protos = []protocol{protoNVMe, protoATA}
		}
		for _, proto := range protos {
			res, err := r.selfTestOn(path, proto, p)
			if err == nil {
				return selfTestText(res) + agentproto.NativeResult(agentproto.NativeDiskSelfTestVersion, res, "", "")
			}
			last = selfTestError(err)
			if !refused(err) {
				return agentproto.NativeResult(agentproto.NativeDiskSelfTestVersion, nil, asFailure(err).reason, last)
			}
		}
	}
	return agentproto.NativeResult(agentproto.NativeDiskSelfTestVersion, nil, agentproto.ReasonDeviceRefused, last)
}

// selfTestText is what a person reads in the run's output, ahead of the one
// result line: that the drive accepted a test, or its log, latest first.
func selfTestText(res agentproto.DiskSelfTestResult) string {
	if res.Started {
		return "The drive accepted the " + res.Action + " self-test and runs it by itself. Read its log afterwards for the result.\n"
	}
	if len(res.Entries) == 0 {
		return "The drive's self-test log has no entries.\n"
	}
	var b strings.Builder
	b.WriteString("Self-test log of " + res.Disk + ", latest first:\n")
	for _, e := range res.Entries {
		hours := "unknown"
		if e.Hours >= 0 {
			hours = strconv.FormatInt(e.Hours, 10)
		}
		b.WriteString("  " + e.Test + " test: " + e.Outcome + ", at " + hours + " power-on hours\n")
	}
	return b.String()
}

// selfTestError says in words why the drive could not be used.
func selfTestError(err error) string {
	f := asFailure(err)
	switch f.reason {
	case agentproto.ReasonAccessDenied:
		return "The system refused access to the drive."
	case agentproto.ReasonDeviceRefused, agentproto.ReasonStorageDriver, agentproto.ReasonProtocolNotRead:
		return "The drive or its driver does not take this command" + detailSuffix(f.detail)
	case agentproto.ReasonTimeout, agentproto.ReasonTimedOutRecently:
		return "The drive did not answer in time."
	case agentproto.ReasonNoSMART:
		return "The drive does not support SMART."
	case agentproto.ReasonSMARTOff:
		return "SMART is turned off on this drive; EasyRMM does not turn it on."
	case agentproto.ReasonNoSelfTest:
		return "The drive keeps no self-test log."
	case "self_test_running":
		return "A self-test is already running on this drive."
	}
	return "The drive could not be used" + detailSuffix(f.detail)
}

func detailSuffix(d string) string {
	if d == "" {
		return "."
	}
	return ": " + d + "."
}

// selfTestOn runs the action through one protocol of one path.
func (r *Reader) selfTestOn(path string, proto protocol, p agentproto.DiskSelfTestParams) (agentproto.DiskSelfTestResult, error) {
	res := agentproto.DiskSelfTestResult{Action: p.Action, Disk: p.Disk}
	if proto == protoNVMe {
		d, err := r.platform().openNVMe(path)
		if err != nil {
			return res, err
		}
		defer d.close()
		return nvmeSelfTest(d, p, res)
	}
	d, err := r.platform().openATA(path, true)
	if err != nil {
		return res, err
	}
	defer d.close()
	return ataSelfTest(d, p, res)
}

func nvmeSelfTest(d nvmeDevice, p agentproto.DiskSelfTestParams, res agentproto.DiskSelfTestResult) (agentproto.DiskSelfTestResult, error) {
	data, err := d.nvme(nvmeIdentifyController)
	if err != nil {
		return res, err
	}
	id, err := parseIdentifyController(data)
	if err != nil {
		return res, err
	}
	if !id.selfTest {
		return res, fail(agentproto.FactUnsupported, agentproto.ReasonNoSelfTest, "")
	}
	entries, running, err := nvmeSelfTestEntries(d)
	if err != nil {
		return res, err
	}
	if p.Action == agentproto.SelfTestLog {
		res.Entries = entries
		return res, nil
	}
	if running {
		return res, fail(agentproto.FactUnavailable, "self_test_running", "")
	}
	s, ok := d.(nvmeStarter)
	if !ok {
		return res, fail(agentproto.FactUnsupported, agentproto.ReasonProtocolNotRead, "this system's NVMe path only reads")
	}
	c := nvmeSelfTestShort
	if p.Action == agentproto.SelfTestExtended {
		c = nvmeSelfTestExtended
	}
	if err := checkNVMeStart(c); err != nil {
		return res, err
	}
	if err := s.startSelfTest(c); err != nil {
		return res, err
	}
	res.Started = true
	return res, nil
}

func ataSelfTest(d ataDevice, p agentproto.DiskSelfTestParams, res agentproto.DiskSelfTestResult) (agentproto.DiskSelfTestResult, error) {
	data, _, err := d.ata(ataIdentify)
	if err != nil {
		return res, err
	}
	id, err := parseIdentify(data)
	switch {
	case err != nil:
		return res, err
	case !id.smart:
		return res, fail(agentproto.FactUnsupported, agentproto.ReasonNoSMART, "")
	case !id.smartOn:
		return res, fail(agentproto.FactUnavailable, agentproto.ReasonSMARTOff, "")
	}
	dir, err := readDirectory(d, smartReadLog(logDirectory, 1), "SMART log directory")
	if err != nil {
		return res, err
	}
	entries, ok, err := ataSelfTestLog(d, dir)
	if err != nil {
		return res, err
	}
	if !ok {
		return res, fail(agentproto.FactUnsupported, agentproto.ReasonNoSelfTest, "")
	}
	if p.Action == agentproto.SelfTestLog {
		res.Entries = entries
		return res, nil
	}
	for _, e := range entries {
		if e.Outcome == "running" {
			return res, fail(agentproto.FactUnavailable, "self_test_running", "")
		}
	}
	c := ataSelfTestShort
	if p.Action == agentproto.SelfTestExtended {
		c = ataSelfTestExtended
	}
	if _, _, err := d.ata(c); err != nil {
		return res, err
	}
	res.Started = true
	return res, nil
}
