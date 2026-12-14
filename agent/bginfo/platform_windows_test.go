//go:build windows

package bginfo

import (
	"errors"
	"testing"

	"golang.org/x/sys/windows"
)

// The call takes exactly sizeof(WINSTATIONREMOTEADDRESS). With any other length it answers ERROR_INVALID_PARAMETER before it looks
// at the session, so the agent never learned a session's remote end (rc.42's wallpaper on the brokered relay). The console session
// has no remote end, so the right length still fails, but with another error.
func TestSessionRemoteBufferLength(t *testing.T) {
	session := windows.WTSGetActiveConsoleSessionId()
	if _, err := querySessionRemote(session, 64); !errors.Is(err, windows.ERROR_INVALID_PARAMETER) {
		t.Fatalf("a 64-byte buffer: want ERROR_INVALID_PARAMETER, got %v", err)
	}
	if _, err := querySessionRemote(session, remoteAddressSize); errors.Is(err, windows.ERROR_INVALID_PARAMETER) {
		t.Fatalf("a %d-byte buffer is refused as a wrong length", remoteAddressSize)
	}
}

// The call exists on this Windows and answers for a session that is not there without panicking: no remote end.
func TestSessionRemoteOnThisWindows(t *testing.T) {
	if err := procWinStationQuery.Find(); err != nil {
		t.Fatalf("WinStationQueryInformationW is not in winsta.dll here: %v", err)
	}
	if r := sessionRemote(0xFFFF0); r.IsValid() {
		t.Fatalf("a session that does not exist has the remote end %v", r)
	}
}
