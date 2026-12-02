package host

import (
	"encoding/xml"
	"strings"
	"testing"
)

// The task's definition is what the scheduler is given: a well-formed
// document that runs the system's sc.exe, and nothing of the agent's, as
// SYSTEM, every five minutes and after the computer starts, on battery too.
func TestWatchdogDefinition(t *testing.T) {
	def := watchdogXML(`C:\Windows\System32\sc.exe`, "EasyRMMAgent", "EasyRMM Agent")
	var task struct {
		Description string `xml:"RegistrationInfo>Description"`
		Interval    string `xml:"Triggers>TimeTrigger>Repetition>Interval"`
		StopAtEnd   string `xml:"Triggers>TimeTrigger>Repetition>StopAtDurationEnd"`
		BootDelay   string `xml:"Triggers>BootTrigger>Delay"`
		User        string `xml:"Principals>Principal>UserId"`
		OnBattery   string `xml:"Settings>DisallowStartIfOnBatteries"`
		StopBattery string `xml:"Settings>StopIfGoingOnBatteries"`
		Instances   string `xml:"Settings>MultipleInstancesPolicy"`
		Command     string `xml:"Actions>Exec>Command"`
		Arguments   string `xml:"Actions>Exec>Arguments"`
	}
	// The scheduler reads UTF-16; the declaration says so, and Go's decoder
	// would refuse it for a string that is UTF-8 here.
	if err := xml.Unmarshal([]byte(strings.Replace(def, `encoding="UTF-16"`, `encoding="UTF-8"`, 1)), &task); err != nil {
		t.Fatalf("the definition is not well formed: %v\n%s", err, def)
	}
	if !strings.HasPrefix(def, `<?xml version="1.0" encoding="UTF-16"?>`) {
		t.Error("the definition does not declare UTF-16")
	}
	if task.Command != `C:\Windows\System32\sc.exe` || task.Arguments != "start EasyRMMAgent" {
		t.Errorf("runs %q %q", task.Command, task.Arguments)
	}
	if task.Interval != "PT5M" || task.StopAtEnd != "false" || task.BootDelay != "PT3M" {
		t.Errorf("every %q (stops: %q), %q after start-up", task.Interval, task.StopAtEnd, task.BootDelay)
	}
	if task.User != "S-1-5-18" || task.OnBattery != "false" || task.StopBattery != "false" || task.Instances != "IgnoreNew" {
		t.Errorf("as %q, not on battery %q, stops on battery %q, instances %q", task.User, task.OnBattery, task.StopBattery, task.Instances)
	}
	if !strings.Contains(task.Description, "EasyRMM Agent") || !strings.Contains(task.Description, "disable it") {
		t.Errorf("description %q", task.Description)
	}
}

// A name with characters XML keeps for itself stays one value.
func TestWatchdogDefinitionEscapes(t *testing.T) {
	def := watchdogXML(`C:\Tools & Co\sc.exe`, "A<B", `R&D "Agent"`)
	var task struct {
		Description string `xml:"RegistrationInfo>Description"`
		Command     string `xml:"Actions>Exec>Command"`
		Arguments   string `xml:"Actions>Exec>Arguments"`
	}
	if err := xml.Unmarshal([]byte(strings.Replace(def, `encoding="UTF-16"`, `encoding="UTF-8"`, 1)), &task); err != nil {
		t.Fatalf("not well formed: %v", err)
	}
	if task.Command != `C:\Tools & Co\sc.exe` || task.Arguments != "start A<B" || !strings.Contains(task.Description, `R&D "Agent"`) {
		t.Errorf("%q %q %q", task.Command, task.Arguments, task.Description)
	}
}

func TestWatchdogTaskName(t *testing.T) {
	if got := WatchdogTask(AgentWindowsService); got != "EasyRMM start EasyRMMAgent" {
		t.Errorf("task name %q", got)
	}
}
