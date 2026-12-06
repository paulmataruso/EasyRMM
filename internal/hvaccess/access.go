package hvaccess

import "slices"

// VMStateOK says a VM in this state may be reached (Running, or running but critical).
func VMStateOK(state string) bool { return slices.Contains(VMStatesAccepted, state) }

// VMStateRefusal is the refusal code for a VM in a state that is not accepted: "vm_not_running". The second result is false
// for a state the contract does not know, which a caller treats as not running too.
func VMStateRefusal(state string) (string, bool) {
	c, ok := vmStatesRefused[state]
	return c, ok
}

// CloseReasonFor finds a close reason by name.
func CloseReasonFor(reason string) (CloseReason, bool) {
	for _, c := range CloseReasons {
		if c.Reason == reason {
			return c, true
		}
	}
	return CloseReason{}, false
}

// BrowserOpcodeAllowed says the server may pass this Guacamole opcode from the browser to guacd. The clipboard opcodes need
// the organization's clipboard setting; any opcode not listed closes the session with CloseProtocolViolation.
func BrowserOpcodeAllowed(op string, clipboard bool) bool {
	if slices.Contains(BrowserOpcodes, op) {
		return true
	}
	return clipboard && slices.Contains(BrowserClipboardOpcodes, op)
}

// InstallStateOpen says an install in this state holds its VM: it is the partial unique index's condition.
func InstallStateOpen(state string) bool { return slices.Contains(InstallOpenStates, state) }
