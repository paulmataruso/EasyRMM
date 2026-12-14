//go:build windows

package bginfo

import "testing"

// The call exists on this Windows and answers for a session that is not there without panicking: no remote end.
func TestSessionRemoteOnThisWindows(t *testing.T) {
	if err := procWinStationQuery.Find(); err != nil {
		t.Fatalf("WinStationQueryInformationW is not in winsta.dll here: %v", err)
	}
	if r := sessionRemote(0xFFFF0); r.IsValid() {
		t.Fatalf("a session that does not exist has the remote end %v", r)
	}
}
