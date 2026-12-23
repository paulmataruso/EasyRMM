package jobs

import (
	"context"
	"encoding/json"
	"os"
	"testing"

	"golang.org/x/sys/windows/registry"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// A real .msi (testdata/msi, built by CI) is installed and removed through
// Windows Installer: the arguments reach it as written and the registry
// detection rule answers before and after. It needs an administrator.
func TestMSIInstallAndUninstallOnWindows(t *testing.T) {
	path := os.Getenv("EASYRMM_TEST_MSI")
	if path == "" {
		t.Skip("EASYRMM_TEST_MSI names no package")
	}
	body, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	const key = `SOFTWARE\EasyRMMTestPackage`
	run := func(action string) agentproto.ResultRequest {
		in := privParams(body, agentproto.PackageMSI, action)
		in.InstallArgs = `NOTE="two words"`
		in.Detect = &agentproto.DetectionRule{Kind: agentproto.DetectRegistry, Value: `HKLM\` + key}
		raw, _ := json.Marshal(in)
		res := privateInstall(context.Background(), agentproto.JobPayload{Params: raw, TimeoutSeconds: 300}, t.TempDir(), &fakeSource{body: body})
		t.Logf("%s: %s %s %s %s", action, res.Status, res.Error, res.Stdout, res.Stderr)
		return res
	}
	t.Cleanup(func() { run("uninstall") })

	if res := run("install"); res.Status != agentproto.RunSucceeded || res.ExitCode == nil || *res.ExitCode != 0 {
		t.Fatal("the package did not install")
	}
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, key, registry.QUERY_VALUE|registry.WOW64_64KEY)
	if err != nil {
		t.Fatal(err)
	}
	note, _, err := k.GetStringValue("Note")
	_ = k.Close()
	if err != nil || note != "two words" {
		t.Errorf("the property arrived as %q, %v", note, err)
	}
	if res := run("uninstall"); res.Status != agentproto.RunSucceeded {
		t.Fatal("the package was not removed")
	}
	if there, err := registryKeyExists(`HKLM\` + key); err != nil || there {
		t.Errorf("the key is still there: %v %v", there, err)
	}
}
