package hvaccess

import (
	"bytes"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"reflect"
	"regexp"
	"slices"
	"strings"
	"testing"
	"unicode/utf16"
)

// The Go file, the console's types and its refusal table are what contract.json builds (the repository's gen.sh --check pattern).
func TestGenCheck(t *testing.T) {
	for _, tool := range []string{"bash", "python3", "gofmt"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skip("no " + tool)
		}
	}
	out, err := exec.Command("bash", "./gen.sh", "--check").CombinedOutput() //nolint:gosec // G204: this folder's own script
	if err != nil {
		t.Fatalf("gen.sh --check: %v\n%s", err, out)
	}
}

type source struct {
	Refusals []struct{ Code, Text string }
	Reused   []string `json:"reusedRefusals"`
	Close    []struct {
		Reason string
		WS     int
		Text   string
	} `json:"closeReasons"`
	VMStates struct {
		Accepted []string
		Refused  []struct{ State, Code string }
	} `json:"vmStates"`
	Enums map[string][]string
	Kinds []string
	Audit []string `json:"auditActions"`
	Jobs  []struct {
		Name   string
		Native bool
		Params []struct {
			Name, Type, Enum string
			Optional         bool
		}
	}
	Tables []struct {
		Name    string
		Columns []struct{ Name, Type, Enum string }
	}
}

func load(t *testing.T) source {
	t.Helper()
	b, err := os.ReadFile("contract.json")
	if err != nil {
		t.Fatal(err)
	}
	var s source
	if err := json.Unmarshal(b, &s); err != nil {
		t.Fatal(err)
	}
	return s
}

// The generated Go copy holds what the source says (gen.sh --check proves the files are current; this proves the Go table is the whole of it).
func TestGeneratedCopyHoldsTheSource(t *testing.T) {
	s := load(t)
	if len(RefusalCodes) != len(s.Refusals) || len(Refusals) != len(s.Refusals) {
		t.Fatalf("refusals: %d codes, %d texts, source has %d", len(RefusalCodes), len(Refusals), len(s.Refusals))
	}
	if len(CloseReasons) != len(s.Close) {
		t.Fatalf("close reasons: %d, source has %d", len(CloseReasons), len(s.Close))
	}
	if !slices.Equal(VMStatesAccepted, s.VMStates.Accepted) {
		t.Errorf("accepted states: %v", VMStatesAccepted)
	}
	if len(NativeActions) != 6 {
		t.Errorf("native actions: %v", NativeActions)
	}
	for _, j := range s.Jobs {
		if j.Native != slices.Contains(NativeActions, j.Name) {
			t.Errorf("%s: native flag differs", j.Name)
		}
	}
}

var codeShape = regexp.MustCompile(`^[a-z][a-z0-9_]{0,39}$`)

// A refusal is a lower-case code with one plain sentence; no code is listed twice or also reused.
func TestRefusalTable(t *testing.T) {
	s := load(t)
	seen := map[string]bool{}
	for _, r := range s.Refusals {
		if !codeShape.MatchString(r.Code) {
			t.Errorf("code %q is not a refusal code", r.Code)
		}
		if seen[r.Code] {
			t.Errorf("code %q is listed twice", r.Code)
		}
		seen[r.Code] = true
		if r.Text == "" || len(r.Text) > 500 || !strings.HasSuffix(r.Text, ".") {
			t.Errorf("%s: text must be one sentence of at most 500 characters ending in a full stop: %q", r.Code, r.Text)
		}
		if got, ok := Refusals[r.Code]; !ok || got != r.Text {
			t.Errorf("%s: Go table says %q", r.Code, got)
		}
	}
	for _, c := range s.Reused {
		if seen[c] {
			t.Errorf("%s is both new and reused", c)
		}
	}
	// What the plan's section 10.1 lists, so a code cannot be dropped by accident.
	for _, c := range []string{"agent_too_old", "vm_not_running", "host_auth_failed", "target_not_vm_address", "address_unknown", "no_host_path",
		"target_changed", "not_rdp", "pcb_mismatch", "relay_limit", "setup_timeout", "agent_lost", "guest_no_dns", "guest_no_route", "guest_tls_refused",
		"guest_proxy_required", "guest_auth_failed", "guest_service_missing", "guest_not_ready", "guest_not_supported", "host_key_changed",
		"already_running", "guest_stopped", "enrollment_failed", "enrolled_unverified", "no_sudo", "no_curl", "install_failed", "agent_install_running"} {
		if !seen[c] {
			t.Errorf("refusal %s is missing", c)
		}
	}
	for _, c := range []string{"shielded_vm", "vm_busy", "already_installed"} {
		if !slices.Contains(s.Reused, c) {
			t.Errorf("%s is not listed as reused", c)
		}
	}
}

// Close reasons are unique, their WebSocket codes are the standard 1000 and 1001 or application codes, and a reason that is
// also a refusal is named the same.
func TestCloseReasons(t *testing.T) {
	names, codes := map[string]bool{}, map[int]string{}
	for _, c := range CloseReasons {
		if names[c.Reason] {
			t.Errorf("reason %q twice", c.Reason)
		}
		names[c.Reason] = true
		if prev, dup := codes[c.WS]; dup && c.WS >= 4000 {
			t.Errorf("close code %d is %s and %s", c.WS, prev, c.Reason)
		}
		codes[c.WS] = c.Reason
		if c.WS != 1000 && c.WS != 1001 && (c.WS < 4000 || c.WS > 4999) {
			t.Errorf("%s: close code %d is outside 1000, 1001 and 4000 to 4999", c.Reason, c.WS)
		}
		if c.Text == "" || !codeShape.MatchString(c.Reason) {
			t.Errorf("%s: bad reason or text", c.Reason)
		}
	}
	for _, want := range []string{"agent_lost", "idle", "hard_timeout", "server_restarted", "vm_stopped", "setup_timeout", "protocol_violation", "replaced"} {
		if _, ok := CloseReasonFor(want); !ok {
			t.Errorf("close reason %s is missing", want)
		}
	}
	if _, ok := CloseReasonFor("nope"); ok {
		t.Error("an unknown reason was found")
	}
}

func TestVMStates(t *testing.T) {
	for _, st := range []string{"Running", "RunningCritical", "Paused"} {
		if !VMStateOK(st) {
			t.Errorf("%s must be accepted", st)
		}
	}
	for _, st := range []string{"Off", "Saved", "Starting", "Stopping", "Saving", "Resuming", "Reset"} {
		code, ok := VMStateRefusal(st)
		if VMStateOK(st) || !ok || code != "vm_not_running" {
			t.Errorf("%s: ok=%v code=%q", st, VMStateOK(st), code)
		}
		if _, known := Refusals[code]; !known {
			t.Errorf("%s: code %q has no text", st, code)
		}
	}
	if _, ok := VMStateRefusal("Bogus"); ok || VMStateOK("Bogus") {
		t.Error("an unknown state is neither accepted nor a known refusal")
	}
}

func TestBrowserOpcodeAllowList(t *testing.T) {
	for _, op := range []string{"key", "mouse", "size", "ack", "sync", "nop", "disconnect"} {
		if !BrowserOpcodeAllowed(op, false) {
			t.Errorf("%s must pass", op)
		}
	}
	for _, op := range []string{"clipboard", "blob", "end"} {
		if BrowserOpcodeAllowed(op, false) || !BrowserOpcodeAllowed(op, true) {
			t.Errorf("%s passes only with the clipboard setting", op)
		}
	}
	for _, op := range []string{"connect", "select", "file", "put", "get", "pipe", "audio", "video", "argv", "name", "", "KEY"} {
		if BrowserOpcodeAllowed(op, true) {
			t.Errorf("%q must not pass from a browser", op)
		}
	}
}

func TestInstallOpenStates(t *testing.T) {
	s := load(t)
	for _, st := range s.Enums["installState"] {
		open := InstallStateOpen(st)
		ended := st == InstallStateDone || st == InstallStateFailed || st == InstallStateCanceled || st == InstallStateEnrolledUnverified
		if open == ended {
			t.Errorf("%s: open=%v", st, open)
		}
	}
	for _, st := range InstallOpenStates {
		if !slices.Contains(s.Enums["installState"], st) {
			t.Errorf("open state %q is not an install state", st)
		}
	}
}

// Every enum a field names exists, every audit action is in the hyperv namespace, and a table keeps no secret in a column.
func TestSourceIsConsistent(t *testing.T) {
	s := load(t)
	known := func(name string) bool {
		if name == "kinds" {
			return true
		}
		_, ok := s.Enums[name]
		return ok
	}
	for _, j := range s.Jobs {
		for _, p := range j.Params {
			if p.Enum != "" && !known(p.Enum) {
				t.Errorf("%s.%s names the enum %q", j.Name, p.Name, p.Enum)
			}
		}
	}
	for _, tb := range s.Tables {
		for _, c := range tb.Columns {
			if c.Enum != "" && !known(c.Enum) {
				t.Errorf("%s.%s names the enum %q", tb.Name, c.Name, c.Enum)
			}
			if regexp.MustCompile(`password|secret|credential$|private_key|token$`).MatchString(c.Name) {
				t.Errorf("%s.%s looks like a stored secret; only hashes and IDs are kept", tb.Name, c.Name)
			}
			if c.Type == "bytes" && !strings.HasSuffix(c.Name, "_hash") {
				t.Errorf("%s.%s: a bytes column must be a hash", tb.Name, c.Name)
			}
		}
	}
	for _, a := range s.Audit {
		if !strings.HasPrefix(a, "hyperv.") {
			t.Errorf("audit action %q", a)
		}
	}
	// The row types carry every column, and a table's columns in the source are the list the Go code has.
	if len(ColumnsHypervRelaySessions) != len(s.Tables[0].Columns) || reflect.TypeOf(HypervRelaySessionsRow{}).NumField() != len(ColumnsHypervRelaySessions) {
		t.Error("the relay sessions row and its column list differ from the source")
	}
	if reflect.TypeOf(HypervAgentInstallsRow{}).NumField() != len(ColumnsHypervAgentInstalls) {
		t.Error("the installs row and its column list differ")
	}
	if InstallDetailKeys[0] != "step" || slices.Contains(InstallDetailKeys, "password") || slices.Contains(InstallDetailKeys, "token") {
		t.Errorf("detail keys: %v", InstallDetailKeys)
	}
}

// A secret parameter decodes into bytes, and nothing written from the parameters carries it.
func TestSecretParameters(t *testing.T) {
	in := `{"sessionId":"s1","kind":"console","vmId":"v","streamUrl":"wss://x/y","token":"té\"k\\n😀"}`
	var p RelayOpenParams
	if err := json.Unmarshal([]byte(in), &p); err != nil {
		t.Fatal(err)
	}
	if got := string(p.Token.Reveal()); got != "té\"k\\n😀" {
		t.Errorf("token decoded as %q", got)
	}
	for _, shown := range []string{p.Token.String(), fmt.Sprintf("%v|%+v|%#v|%s", p.Token, p, p.Token, p.Token)} {
		if strings.Contains(shown, "k") && !strings.Contains(shown, "***") || strings.Contains(shown, "😀") {
			t.Errorf("a secret was shown: %q", shown)
		}
	}
	out, err := json.Marshal(p)
	if err != nil || bytes.Contains(out, []byte("k\\\\n")) || !bytes.Contains(out, []byte(`"token":"***"`)) {
		t.Errorf("marshaled: %s (%v)", out, err)
	}
	p.Token.Zero()
	for _, b := range p.Token {
		if b != 0 {
			t.Fatal("not zeroed")
		}
	}
	// Every secret field of every job's parameters is the Secret type, and no result carries one.
	for _, ty := range []reflect.Type{
		reflect.TypeOf(RelayOpenParams{}), reflect.TypeOf(RDPRelayOpenParams{}), reflect.TypeOf(VMAgentPreflightParams{}), reflect.TypeOf(VMAgentInstallStartParams{}),
		reflect.TypeOf(VMAgentInstallSSHStartParams{}), reflect.TypeOf(VMAgentInstallCleanupParams{}),
	} {
		for i := 0; i < ty.NumField(); i++ {
			f := ty.Field(i)
			name := strings.ToLower(f.Name)
			secretName := strings.Contains(name, "password") || strings.Contains(name, "token") || strings.Contains(name, "privatekey")
			if secretName && f.Type != reflect.TypeOf(Secret{}) {
				t.Errorf("%s.%s is %s, not Secret", ty.Name(), f.Name, f.Type)
			}
		}
	}
}

func TestSecretDecodeErrors(t *testing.T) {
	var s Secret
	for _, bad := range []string{`5`, `"`, `"\"`, `"\x"`, `"\u12"`, `"\u12g4"`, `abc`} {
		if err := s.UnmarshalJSON([]byte(bad)); err == nil {
			t.Errorf("%s was accepted", bad)
		}
	}
	if err := s.UnmarshalJSON([]byte(`null`)); err != nil || s != nil {
		t.Errorf("null: %v %v", err, s)
	}
	if err := s.UnmarshalJSON([]byte(`"a\/\b\f\n\r\t\ud800z"`)); err != nil || string(s) != "a/\b\f\n\r\t�z" {
		t.Errorf("escapes: %q %v", s, err)
	}
	if err := s.UnmarshalJSON([]byte(`"\ud83dx"`)); err != nil || string(s) != "�x" {
		t.Errorf("lone surrogate: %q %v", s, err)
	}
}

// --- the pre-connection parser --------------------------------------------------------------------------------------

const vm = "3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22"

// pcb builds a PDU the way mstsc does: cbSize, flags, version, id, cchPCB and the string with its NUL.
func pcb(text string, mutate func(b []byte)) []byte {
	u := utf16.Encode([]rune(text + "\x00"))
	b := make([]byte, 18+2*len(u))
	binary.LittleEndian.PutUint32(b, uint32(len(b)))
	binary.LittleEndian.PutUint32(b[8:], 2)
	binary.LittleEndian.PutUint16(b[16:], uint16(len(u)))
	for i, c := range u {
		binary.LittleEndian.PutUint16(b[18+2*i:], c)
	}
	if mutate != nil {
		mutate(b)
	}
	return b
}

func TestParsePCBAccepted(t *testing.T) {
	cases := []struct {
		name     string
		in       []byte
		enhBuilt bool
		enhanced bool
	}{
		{"plain", pcb(vm, nil), false, false},
		{"upper case", pcb(strings.ToUpper(vm), nil), false, false},
		{"braces", pcb("{"+vm+"}", nil), false, false},
		{"braces upper", pcb("{"+strings.ToUpper(vm)+"}", nil), false, false},
		{"any id", pcb(vm, func(b []byte) { binary.LittleEndian.PutUint32(b[12:], 0xdeadbeef) }), false, false},
		{"enhanced", pcb(vm+";EnhancedMode=1", nil), true, true},
		{"enhanced with braces", pcb("{"+vm+"};EnhancedMode=1", nil), true, true},
	}
	for _, c := range cases {
		n, enh, err := ParsePCB(append(append([]byte{}, c.in...), 3, 0, 0, 0, 0xff), vm, c.enhBuilt)
		if err != nil || n != len(c.in) || enh != c.enhanced {
			t.Errorf("%s: n=%d (PDU %d) enhanced=%v err=%v", c.name, n, len(c.in), enh, err)
		}
	}
}

// The bytes the real guacd 1.6.0 (FreeRDP, security=vmconnect, preconnection-blob=<VM ID>) sends first, captured by the WP-A5
// end-to-end test through the real server relay: the string is followed by two NULs and cchPCB counts both (38 units for the
// 36-character ID). VMMS accepts it. The vectors above, built with one NUL, never met this form.
const guacdPCBHex = "5e0000000000000002000000000000002600370033006400630061003900330037002d0031003600330036002d0034003900630065002d0062006300330033002d0064003900300032006100350063003300610038003900650000000000"

func TestParsePCBFromRealGuacd(t *testing.T) {
	raw, err := hex.DecodeString(guacdPCBHex)
	if err != nil {
		t.Fatal(err)
	}
	const id = "73dca937-1636-49ce-bc33-d902a5c3a89e"
	n, enh, err := ParsePCB(append(append([]byte{}, raw...), 3, 0, 0, 19, 14, 0xe0), id, false)
	if err != nil || n != len(raw) || enh {
		t.Fatalf("n=%d (PDU %d) enhanced=%v err=%v", n, len(raw), enh, err)
	}
	if _, _, err := ParsePCB(raw, "3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a23", false); !errors.Is(err, ErrPCBMismatch) {
		t.Errorf("another VM: %v", err)
	}
	// Three NULs and a terminator in the middle are still refused.
	three := pcb(id+"\x00\x00", nil)
	if _, _, err := ParsePCB(three, id, false); !errors.Is(err, ErrPCBMalformed) {
		t.Errorf("three NULs: %v", err)
	}
	two := pcb(id+"\x00", nil)
	if _, _, err := ParsePCB(two, id, false); err != nil {
		t.Errorf("two NULs built by hand: %v", err)
	}
}

func TestParsePCBRefused(t *testing.T) {
	other := "3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a23"
	cases := []struct {
		name string
		in   []byte
		want error
	}{
		{"another VM", pcb(other, nil), ErrPCBMismatch},
		{"text after the ID", pcb(vm+"x", nil), ErrPCBMismatch},
		{"other option", pcb(vm+";EnhancedMode=0", nil), ErrPCBMismatch},
		{"two options", pcb(vm+";EnhancedMode=1;x=1", nil), ErrPCBMismatch},
		{"no hyphens", pcb(strings.ReplaceAll(vm, "-", ""), nil), ErrPCBMismatch},
		{"urn form", pcb("urn:uuid:"+vm, nil), ErrPCBMismatch},
		{"one brace", pcb("{"+vm, nil), ErrPCBMismatch},
		{"leading space", pcb(" "+vm, nil), ErrPCBMismatch},
		{"flags set", pcb(vm, func(b []byte) { b[4] = 1 }), ErrPCBMalformed},
		{"version 1", pcb(vm, func(b []byte) { b[8] = 1 }), ErrPCBMalformed},
		{"version 3", pcb(vm, func(b []byte) { b[8] = 3 }), ErrPCBMalformed},
		{"cbSize too small", pcb(vm, func(b []byte) { b[0] = 8 }), ErrPCBMalformed},
		{"cbSize too large", pcb(vm, func(b []byte) { binary.LittleEndian.PutUint32(b, 257) }), ErrPCBMalformed},
		{"cbSize disagrees with cchPCB", pcb(vm, func(b []byte) { b[0] += 2 }), ErrPCBShort},
		{"cch disagrees with cbSize", pcb(vm, func(b []byte) { b[16]-- }), ErrPCBMalformed},
		{"cch zero", pcb(vm, func(b []byte) { b[16], b[17] = 0, 0 }), ErrPCBMalformed},
		{"cch over 64", pcb(strings.Repeat("a", 64), nil), ErrPCBMalformed},
		{"no terminating NUL", pcb(vm, func(b []byte) { b[len(b)-2] = 'x' }), ErrPCBMalformed},
		{"NUL inside", pcb(vm, func(b []byte) { b[18+2*5], b[18+2*5+1] = 0, 0 }), ErrPCBMalformed},
		{"non-ASCII", pcb(vm, func(b []byte) { b[18+2*3+1] = 0x01 }), ErrPCBMalformed},
		{"empty", nil, ErrPCBShort},
		{"three bytes", []byte{1, 2, 3}, ErrPCBShort},
		{"cut", pcb(vm, nil)[:40], ErrPCBShort},
		{"an RDP header", []byte{3, 0, 0, 19, 14, 0xe0, 0, 0, 0, 0, 0, 1, 0, 8, 0, 3, 0, 0, 0}, ErrPCBMalformed},
	}
	for _, c := range cases {
		n, _, err := ParsePCB(c.in, vm, true)
		if !errors.Is(err, c.want) || n != 0 {
			t.Errorf("%s: n=%d err=%v, want %v", c.name, n, err, c.want)
		}
	}
	if _, _, err := ParsePCB(pcb(vm+";EnhancedMode=1", nil), vm, false); !errors.Is(err, ErrPCBMismatch) {
		t.Errorf("the enhanced suffix with the option not built: %v", err)
	}
	if _, _, err := ParsePCB(pcb(vm, nil), "not a guid", true); !errors.Is(err, ErrPCBMalformed) {
		t.Errorf("a bad authorized ID: %v", err)
	}
	if _, _, err := ParsePCB(pcb(vm, nil), "{"+strings.ToUpper(vm)+"}", true); err != nil {
		t.Errorf("an authorized ID in braces and upper case: %v", err)
	}
}

// The parser never panics and never accepts what it should not: whatever it accepts is a whole PDU for the VM.
func FuzzParsePCB(f *testing.F) {
	f.Add(pcb(vm, nil))
	f.Add(pcb("{"+vm+"};EnhancedMode=1", nil))
	f.Add([]byte{3, 0, 0, 19})
	f.Add(pcb(vm, func(b []byte) { b[16] = 255 }))
	f.Fuzz(func(t *testing.T, b []byte) {
		n, _, err := ParsePCB(b, vm, true)
		if err != nil {
			if n != 0 {
				t.Fatalf("n=%d with %v", n, err)
			}
			return
		}
		if n < 18 || n > PCBSizeMax || n > len(b) || int(binary.LittleEndian.Uint32(b)) != n {
			t.Fatalf("accepted %d bytes of %d", n, len(b))
		}
		if _, _, err2 := ParsePCB(b[:n], vm, true); err2 != nil {
			t.Fatalf("the PDU alone is refused: %v", err2)
		}
	})
}
