package inventory

import (
	"reflect"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

const testPasswd = `root:x:0:0:root:/root:/bin/bash
daemon:x:1:1:daemon:/usr/sbin:/usr/sbin/nologin
toor:x:0:0:second root:/root:/bin/sh
alice:x:1000:1000:Alice:/home/alice:/bin/bash
bob:x:1001:1001:Bob:/home/bob:/bin/bash
svc:x:998:998:Service:/var/lib/svc:/usr/sbin/nologin
guest:x:1002:1002:Guest:/home/guest:/bin/bash
# a comment
+@nis::::::
`

const testShadow = `root:$6$hash:19000:0:99999:7:::
daemon:*:19000:0:99999:7:::
toor:!$6$locked:19000:0:99999:7:::
alice:$6$hash:19000:0:99999:7:::
bob:$6$hash:19000:0:99999:7:::
svc::19000:0:99999:7:::
guest::19000:0:99999:7:::
`

const testGroup = `root:x:0:
sudo:x:27:alice,root
wheel:x:10:bob
admin:x:110:alice
users:x:100:guest
`

func TestLinuxAccountsFindExtraRootAndSudoMembers(t *testing.T) {
	priv, insecure := linuxAccounts(testPasswd, testShadow, testGroup)
	wantPriv := []agentproto.PrivilegedAccount{
		{Name: "alice", Why: "sudo", Enabled: true},
		{Name: "bob", Why: "sudo", Enabled: true},
		{Name: "toor", Why: "uid0", Enabled: false}, // its password is locked
	}
	if !reflect.DeepEqual(priv, wantPriv) {
		t.Errorf("privileged = %+v", priv)
	}
	// svc has an empty password but cannot sign in; guest can, so only guest is insecure.
	if want := []agentproto.AccountIssue{{Name: "guest", Issue: "no_password"}}; !reflect.DeepEqual(insecure, want) {
		t.Errorf("insecure = %+v", insecure)
	}
}

func TestLinuxAccountsWithNoShadowReportNoEmptyPasswords(t *testing.T) {
	_, insecure := linuxAccounts(testPasswd, "", testGroup)
	if len(insecure) != 0 {
		t.Errorf("insecure without a shadow = %+v", insecure)
	}
}

func TestWindowsAccounts(t *testing.T) {
	now := time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)
	users := []winUser{
		{Name: "Administrator", Flags: ufNormalAccount | ufAccountDisable},
		{Name: "tess", Flags: ufNormalAccount, LastLogon: now.AddDate(0, 0, -5)},
		{Name: "old", Flags: ufNormalAccount, LastLogon: now.AddDate(0, 0, -200)},
		{Name: "newbie", Flags: ufNormalAccount}, // never signed in: not idle
		{Name: "nopw", Flags: ufNormalAccount | ufPasswdNotReqd, LastLogon: now},
		{Name: "gone", Flags: ufNormalAccount | ufAccountDisable | ufPasswdNotReqd, LastLogon: now.AddDate(0, 0, -400)},
	}
	admins := []string{`HQ-PC\Administrator`, `HQ-PC\tess`, `ACME\Domain Admins`}
	priv, insecure, inactive := windowsAccounts(users, admins, "hq-pc", now)
	wantPriv := []agentproto.PrivilegedAccount{
		{Name: `ACME\Domain Admins`, Why: "administrators", Enabled: true},
		{Name: `HQ-PC\Administrator`, Why: "administrators", Enabled: false},
		{Name: `HQ-PC\tess`, Why: "administrators", Enabled: true},
	}
	if !reflect.DeepEqual(priv, wantPriv) {
		t.Errorf("privileged = %+v", priv)
	}
	if want := []agentproto.AccountIssue{{Name: "nopw", Issue: "password_not_required"}}; !reflect.DeepEqual(insecure, want) {
		t.Errorf("insecure = %+v (a disabled account is not listed)", insecure)
	}
	if want := []string{"old"}; !reflect.DeepEqual(inactive, want) {
		t.Errorf("inactive = %v", inactive)
	}
}

func TestSecurityListsAreBounded(t *testing.T) {
	var users []winUser
	var admins []string
	for i := range 100 {
		name := string(rune('a'+i%26)) + string(rune('a'+i/26))
		users = append(users, winUser{Name: name, Flags: ufNormalAccount | ufPasswdNotReqd, LastLogon: time.Unix(1, 0)})
		admins = append(admins, name)
	}
	priv, insecure, inactive := windowsAccounts(users, admins, "pc", time.Now())
	if len(priv) != agentproto.MaxSecurityAccounts || len(insecure) != agentproto.MaxSecurityAccounts || len(inactive) != agentproto.MaxSecurityAccounts {
		t.Errorf("lists: %d %d %d", len(priv), len(insecure), len(inactive))
	}
}
