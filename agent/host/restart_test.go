package host

import (
	"encoding/xml"
	"strings"
	"testing"
	"time"
)

// The restart is a timer systemd owns: its own unit, a delay, and systemctl.
func TestSystemdRestartCommand(t *testing.T) {
	args := systemdRestart("/usr/bin/systemctl", "easyrmm-agent.service", time.Unix(1_800_000_000, 0))
	want := "--quiet --no-block --collect --unit=easyrmm-restart-1800000000 --timer-property=AccuracySec=1s --on-active=5s /usr/bin/systemctl restart easyrmm-agent.service"
	if got := strings.Join(args, " "); got != want {
		t.Errorf("got  %s\nwant %s", got, want)
	}
}

// The task's definition is what the scheduler is given: well formed, no
// trigger, SYSTEM, and a PowerShell that restarts the service and removes
// the task.
func TestRestartTaskDefinition(t *testing.T) {
	def := restartXML(`C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe`, "EasyRMMAgent")
	var task struct {
		Triggers  []string `xml:"Triggers"`
		User      string   `xml:"Principals>Principal>UserId"`
		OnDemand  string   `xml:"Settings>AllowStartOnDemand"`
		Command   string   `xml:"Actions>Exec>Command"`
		Arguments string   `xml:"Actions>Exec>Arguments"`
	}
	if err := xml.Unmarshal([]byte(strings.Replace(def, `encoding="UTF-16"`, `encoding="UTF-8"`, 1)), &task); err != nil {
		t.Fatalf("not well formed: %v\n%s", err, def)
	}
	if len(task.Triggers) != 0 || task.User != "S-1-5-18" || task.OnDemand != "true" {
		t.Errorf("%+v", task)
	}
	if !strings.HasSuffix(task.Command, "powershell.exe") {
		t.Errorf("runs %q", task.Command)
	}
	for _, want := range []string{"Start-Sleep -Seconds 5", "Restart-Service -Name 'EasyRMMAgent' -Force", "Unregister-ScheduledTask -TaskName 'EasyRMM restart EasyRMMAgent'"} {
		if !strings.Contains(task.Arguments, want) {
			t.Errorf("the script lacks %q: %s", want, task.Arguments)
		}
	}
}
