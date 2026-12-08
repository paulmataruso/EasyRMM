package logdetections

import (
	"slices"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/logblock"
)

func ev(id, msg string, f map[string]string) logblock.Event {
	return logblock.Event{ID: id, Message: msg, Fields: f}
}

func TestMatches(t *testing.T) {
	cases := []struct {
		name   string
		source string
		e      logblock.Event
		want   []string
	}{
		{"security 1102", "windows.security", ev("1102", "x", map[string]string{"provider": "Microsoft-Windows-Eventlog"}), []string{LogCleared}},
		{"system 104 other provider", "windows.system", ev("104", "x", map[string]string{"provider": "Other"}), nil},
		{"system 104", "windows.system", ev("104", "x", map[string]string{"provider": "Microsoft-Windows-Eventlog"}), []string{LogCleared}},
		{"audit policy windows", "windows.security", ev("4719", "", nil), []string{AuditPolicyChanged}},
		{"audit policy linux", "linux.audit", ev("CONFIG_CHANGE", "", nil), []string{AuditPolicyChanged}},
		{"defender threat", "windows.defender", ev("1116", "", nil), []string{MalwareFound}},
		{"defender off", "windows.defender", ev("5001", "", nil), []string{ProtectionOff}},
		{"tamper", "windows.defender", ev("5013", "", nil), []string{TamperBlocked}},
		{"clamav", "linux.av", ev("", "/tmp/eicar: Eicar-Test-Signature FOUND", nil), []string{MalwareFound}},
		{"clamav ok", "linux.av", ev("", "/tmp/a: OK", nil), nil},
		{"admins", "windows.security", ev("4732", "", map[string]string{"TargetSid": "S-1-5-32-544"}), []string{PrivilegedGroup}},
		{"domain admins", "windows.security", ev("4728", "", map[string]string{"TargetSid": "S-1-5-21-1-2-3-512"}), []string{PrivilegedGroup}},
		{"other group", "windows.security", ev("4732", "", map[string]string{"TargetSid": "S-1-5-32-545"}), nil},
		{"domain users", "windows.security", ev("4728", "", map[string]string{"TargetSid": "S-1-5-21-1-2-3-513"}), nil},
		{"sudo group", "linux.auth", ev("gpasswd", "add 'bob' to group 'sudo'", map[string]string{"identifier": "gpasswd"}), []string{PrivilegedGroup}},
		{"wheel group", "linux.auth", ev("usermod", "add 'bob' to shadow group 'wheel'", map[string]string{"identifier": "usermod"}), []string{PrivilegedGroup}},
		{"other linux group", "linux.auth", ev("gpasswd", "add 'bob' to group 'docker'", map[string]string{"identifier": "gpasswd"}), nil},
		{"4625", "windows.security", ev("4625", "", nil), []string{FailedSignins}},
		{"sshd failed", "linux.auth", ev("sshd", "Failed password for root from 1.2.3.4 port 22 ssh2", map[string]string{"identifier": "sshd"}), []string{FailedSignins}},
		{"sshd invalid", "linux.auth", ev("sshd", "Invalid user x from 1.2.3.4", map[string]string{"identifier": "sshd"}), []string{FailedSignins}},
		{"sshd accepted", "linux.auth", ev("sshd", "Accepted password for bob", map[string]string{"identifier": "sshd"}), nil},
		{"sudo refused", "linux.auth", ev("sudo", "bob : user NOT in sudoers ; TTY=pts/0", map[string]string{"identifier": "sudo"}), []string{SudoRefused}},
		{"sudo ok", "linux.auth", ev("sudo", "bob : TTY=pts/0 ; COMMAND=/bin/ls", map[string]string{"identifier": "sudo"}), nil},
		{"account created", "windows.security", ev("4720", "", nil), []string{AccountCreated}},
		// The Hyper-V console's own temporary account (made by the agent as SYSTEM) is not an alert; one made by anyone else, or with
		// another name, still is.
		{"console account made by the agent", "windows.security", ev("4720", "", map[string]string{"TargetUserName": "EasyRMM-C-0a1b2c3d", "SubjectLogonId": "0x3E7"}), nil},
		{"console-looking account made by a person", "windows.security", ev("4720", "", map[string]string{"TargetUserName": "EasyRMM-C-0a1b2c3d", "SubjectLogonId": "0x1a2b3"}), []string{AccountCreated}},
		{"console-looking account with no creator", "windows.security", ev("4720", "", map[string]string{"TargetUserName": "EasyRMM-C-0a1b2c3d"}), []string{AccountCreated}},
		{"another shape made by SYSTEM", "windows.security", ev("4720", "", map[string]string{"TargetUserName": "EasyRMM-C-0A1B2C3D", "SubjectLogonId": "0x3e7"}), []string{AccountCreated}},
		{"add user", "linux.audit", ev("ADD_USER", "", nil), []string{AccountCreated}},
		{"locked", "windows.security", ev("4740", "", nil), []string{AccountLocked}},
		{"service 7045", "windows.system", ev("7045", "", map[string]string{"provider": "Service Control Manager"}), []string{ServiceInstalled}},
		{"service 4697", "windows.security", ev("4697", "", nil), []string{ServiceInstalled}},
		{"hyperv reset", "windows.hyperv", ev("18560", "", map[string]string{"provider": "Microsoft-Windows-Hyper-V-Worker"}), []string{HyperVVMCrashed}},
		{"hyperv fatal", "windows.hyperv", ev("18590", "", map[string]string{"provider": "Microsoft-Windows-Hyper-V-Worker"}), []string{HyperVVMCrashed}},
		{"hyperv vmms same id", "windows.hyperv", ev("18560", "", map[string]string{"provider": "Microsoft-Windows-Hyper-V-VMMS"}), nil},
		{"hyperv other id", "windows.hyperv", ev("18500", "", map[string]string{"provider": "Microsoft-Windows-Hyper-V-Worker"}), nil},
		{"hyperv id from other source", "windows.system", ev("18560", "", map[string]string{"provider": "Microsoft-Windows-Hyper-V-Worker"}), nil},
		{"nothing", "windows.application", ev("1", "", nil), nil},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if got := Matches(c.source, c.e); !slices.Equal(got, c.want) {
				t.Fatalf("got %v, want %v", got, c.want)
			}
		})
	}
}

func TestCatalogIsConsistent(t *testing.T) {
	seen := map[string]bool{}
	for _, d := range Defs {
		if seen[d.Key] || d.Name == "" || d.Description == "" || d.What == "" || d.match == nil {
			t.Fatalf("bad detection %+v", d)
		}
		seen[d.Key] = true
		if d.Severity != "warning" && d.Severity != "critical" {
			t.Fatalf("%s: severity %q", d.Key, d.Severity)
		}
		if (d.Mode == Counted) != (d.Threshold > 0 && d.Minutes > 0) {
			t.Fatalf("%s: threshold and minutes belong to counted detections only", d.Key)
		}
		if got, ok := ByKey(d.Key); !ok || got.Key != d.Key || !Valid(d.Key) {
			t.Fatalf("%s: lookup", d.Key)
		}
	}
	if Valid("nope") {
		t.Fatal("unknown key is valid")
	}
}

func TestHyperVCrashIsOffByDefault(t *testing.T) {
	d, ok := ByKey(HyperVVMCrashed)
	if !ok || d.On || d.Mode != Sticky || d.Severity != "warning" {
		t.Fatalf("%+v", d)
	}
}
