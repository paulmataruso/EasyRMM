package hvaccess

import (
	"encoding/binary"
	"errors"
	"strings"

	"github.com/google/uuid"
)

// Why ParsePCB refused. Every refusal other than ErrPCBShort closes the relay with the close reason pcb_mismatch.
var (
	// ErrPCBShort says the bytes so far are a valid start but the PDU is not complete: read more.
	ErrPCBShort = errors.New("pre-connection PDU incomplete")
	// ErrPCBMalformed says the bytes are not an accepted pre-connection PDU.
	ErrPCBMalformed = errors.New("pre-connection PDU not accepted")
	// ErrPCBMismatch says the PDU is well formed but names another VM, or carries text the relay does not accept.
	ErrPCBMismatch = errors.New("pre-connection PDU names another virtual machine")
)

// ParsePCB reads the one pre-connection PDU the console relay accepts at the start of the viewer's bytes (the contract's
// pcb section). vmID is the authorized VM's ID. It returns how many bytes the PDU took, and whether it carried the enhanced
// suffix, which is accepted only when enhancedBuilt is true. It fails closed: anything not listed is an error, and the
// relay passes the bytes after the PDU through without interpreting them.
func ParsePCB(b []byte, vmID string, enhancedBuilt bool) (n int, enhanced bool, err error) {
	want, ok := guidText(vmID)
	if !ok {
		return 0, false, ErrPCBMalformed
	}
	if len(b) < 4 {
		return 0, false, ErrPCBShort
	}
	size := int(binary.LittleEndian.Uint32(b))
	if size < PCBSizeMin || size > PCBSizeMax {
		return 0, false, ErrPCBMalformed
	}
	if len(b) < size {
		return 0, false, ErrPCBShort
	}
	if size < 18 {
		return 0, false, ErrPCBMalformed
	}
	if binary.LittleEndian.Uint32(b[4:]) != 0 || binary.LittleEndian.Uint32(b[8:]) != 2 {
		return 0, false, ErrPCBMalformed
	}
	cch := int(binary.LittleEndian.Uint16(b[16:]))
	if cch < 1 || cch > PCBCharsMax || size != 18+2*cch {
		return 0, false, ErrPCBMalformed
	}
	units := b[18:size]
	// The string ends in one NUL, or in two: guacd's FreeRDP counts a second one in cchPCB (found by running the real guacd 1.6.0
	// through the relay, WP-A5; VMMS accepts it, as the spike's console sessions through guacd show). More than two is refused.
	end := cch
	for nuls := 0; end > 0 && nuls < 2 && binary.LittleEndian.Uint16(units[2*(end-1):]) == 0; nuls++ {
		end--
	}
	if end == cch {
		return 0, false, ErrPCBMalformed
	}
	text := make([]byte, 0, end)
	for i := 0; i < end; i++ {
		u := binary.LittleEndian.Uint16(units[2*i:])
		if u == 0 || u > 0x7f {
			return 0, false, ErrPCBMalformed
		}
		text = append(text, byte(u))
	}
	id, suffix, hasSuffix := strings.Cut(string(text), ";")
	if hasSuffix && (!enhancedBuilt || ";"+suffix != PCBEnhancedSuffix) {
		return 0, false, ErrPCBMismatch
	}
	got, ok := guidText(id)
	if !ok || got != want {
		return 0, false, ErrPCBMismatch
	}
	return size, hasSuffix, nil
}

// guidText returns the lower-case 36-character form of a GUID written plain or in a pair of braces. Other forms that
// uuid.Parse accepts (no hyphens, "urn:uuid:") are not accepted.
func guidText(s string) (string, bool) {
	if len(s) == 38 && s[0] == '{' && s[37] == '}' {
		s = s[1:37]
	}
	if len(s) != 36 {
		return "", false
	}
	if _, err := uuid.Parse(s); err != nil {
		return "", false
	}
	return strings.ToLower(s), true
}
