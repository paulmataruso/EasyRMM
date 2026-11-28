package automation

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

func node(id, typ, cfg string) Node {
	return Node{ID: id, Type: typ, Config: json.RawMessage(cfg)}
}

func validGraph() WorkflowGraph {
	return WorkflowGraph{
		Nodes: []Node{
			node("t", NodeTrigger, `{"kind":"alert","alertKind":"offline"}`),
			node("c", NodeCondition, `{"kind":"platform","value":"windows"}`),
			node("a", NodeAction, `{"kind":"add_tag","tag":"windows-offline"}`),
			node("d", NodeDelay, `{"minutes":5}`),
			node("b", NodeAction, `{"kind":"suppress_alert"}`),
		},
		Edges: []Edge{
			{Source: "t", Target: "c"},
			{Source: "c", Target: "a", Label: LabelTrue},
			{Source: "c", Target: "d", Label: LabelFalse},
			{Source: "d", Target: "b"},
		},
	}
}

func problems(t *testing.T, g WorkflowGraph) map[string]string {
	t.Helper()
	err := g.Validate()
	if err == nil {
		return nil
	}
	e, ok := apperr.As(err)
	if !ok {
		t.Fatalf("Validate returned %v, not an apperr", err)
	}
	return e.Fields
}

func TestValidateAcceptsAGoodGraph(t *testing.T) {
	g := validGraph()
	if p := problems(t, g); p != nil {
		t.Fatalf("valid graph rejected: %v", p)
	}
}

func TestValidateTriggerMustExistOnce(t *testing.T) {
	g := validGraph()
	g.Nodes = g.Nodes[1:]
	g.Edges = g.Edges[1:]
	if p := problems(t, g); p["graph"] == "" {
		t.Fatalf("a graph without a trigger passed: %v", p)
	}
	g = validGraph()
	g.Nodes = append(g.Nodes, node("t2", NodeTrigger, `{"kind":"manual"}`))
	g.Edges = append(g.Edges, Edge{Source: "t2", Target: "b"})
	if p := problems(t, g); p["graph"] == "" {
		t.Fatalf("two triggers passed: %v", p)
	}
}

func TestValidateRejectsCycles(t *testing.T) {
	g := validGraph()
	g.Edges = append(g.Edges, Edge{Source: "b", Target: "d"})
	if p := problems(t, g); p["graph"] != "The workflow loops back on itself." {
		t.Fatalf("cycle not found: %v", p)
	}
	g = validGraph()
	g.Edges = append(g.Edges, Edge{Source: "a", Target: "a"})
	if p := problems(t, g); p["graph"] == "" {
		t.Fatalf("self loop passed")
	}
}

func TestValidateEdges(t *testing.T) {
	g := validGraph()
	g.Edges = append(g.Edges, Edge{Source: "b", Target: "missing"})
	if p := problems(t, g); p["graph"] == "" {
		t.Fatalf("edge to nowhere passed")
	}
	g = validGraph()
	g.Edges = append(g.Edges, Edge{Source: "b", Target: "t"})
	if p := problems(t, g); p["graph"] == "" {
		t.Fatalf("edge into the trigger passed")
	}
	g = validGraph()
	g.Edges[1].Label = ""
	if p := problems(t, g); p["nodes.c"] == "" {
		t.Fatalf("unlabelled condition edge passed: %v", p)
	}
	g = validGraph()
	g.Nodes = append(g.Nodes, node("orphan", NodeAction, `{"kind":"suppress_alert"}`))
	if p := problems(t, g); p["nodes.orphan"] == "" {
		t.Fatalf("unreachable node passed: %v", p)
	}
}

func TestValidateActionsNeedConfig(t *testing.T) {
	cases := map[string]string{
		"no kind":            `{}`,
		"unknown":            `{"kind":"format_disk"}`,
		"script without id":  `{"kind":"run_script"}`,
		"script bad id":      `{"kind":"run_script","scriptId":"nope"}`,
		"email no recipient": `{"kind":"send_email","subject":"x"}`,
		"email bad address":  `{"kind":"send_email","to":["not-an-address"],"subject":"x"}`,
		"email no subject":   `{"kind":"send_email","to":["a@example.com"]}`,
		"email header":       `{"kind":"send_email","to":["a@example.com"],"subject":"x\nBcc: y"}`,
		"tag empty":          `{"kind":"add_tag"}`,
		"tag too long":       `{"kind":"remove_tag","tag":"` + strings.Repeat("a", MaxTagLength+1) + `"}`,
		"group bad":          `{"kind":"move_group","groupId":"x"}`,
	}
	for name, cfg := range cases {
		g := validGraph()
		g.Nodes[2] = node("a", NodeAction, cfg)
		if p := problems(t, g); p["nodes.a"] == "" {
			t.Errorf("%s: passed validation", name)
		}
	}
	good := []string{
		`{"kind":"run_script","scriptId":"` + uuid.NewString() + `","args":["-x"]}`,
		`{"kind":"send_email","to":["a@example.com"],"subject":"Alert {{alertName}}"}`,
		`{"kind":"move_group","groupId":"` + uuid.NewString() + `"}`,
		`{"kind":"remove_tag","tag":"x"}`,
	}
	for _, cfg := range good {
		g := validGraph()
		g.Nodes[2] = node("a", NodeAction, cfg)
		if p := problems(t, g); p != nil {
			t.Errorf("%s rejected: %v", cfg, p)
		}
	}
}

func TestValidateConditionsAndDelays(t *testing.T) {
	for _, cfg := range []string{`{"kind":"platform","value":"beos"}`, `{"kind":"group","value":"x"}`, `{"kind":"tag"}`,
		`{"kind":"expression","expression":"platform ~ windows"}`, `{"kind":"expression","expression":"colour == \"red\""}`, `{}`} {
		g := validGraph()
		g.Nodes[1] = node("c", NodeCondition, cfg)
		if p := problems(t, g); p["nodes.c"] == "" {
			t.Errorf("%s passed", cfg)
		}
	}
	g := validGraph()
	g.Nodes[1] = node("c", NodeCondition, `{"kind":"expression","expression":"platform == \"windows\" && tag != vip"}`)
	if p := problems(t, g); p != nil {
		t.Errorf("good expression rejected: %v", p)
	}
	g = validGraph()
	g.Nodes[3] = node("d", NodeDelay, `{"minutes":0}`)
	if p := problems(t, g); p["nodes.d"] == "" {
		t.Errorf("zero delay passed")
	}
	g = validGraph()
	g.Nodes[3] = node("d", NodeDelay, `{"minutes":61}`)
	if p := problems(t, g); p["nodes.d"] == "" {
		t.Errorf("long delay passed")
	}
	g = validGraph()
	g.Nodes[3] = node("d", NodeDelay, `{"minutes":60}`)
	g.Nodes = append(g.Nodes, node("d2", NodeDelay, `{"minutes":60}`), node("d3", NodeDelay, `{"minutes":1}`))
	g.Edges = append(g.Edges, Edge{Source: "b", Target: "d2"}, Edge{Source: "d2", Target: "d3"})
	if p := problems(t, g); p["graph"] == "" {
		t.Errorf("total delay over the limit passed: %v", p)
	}
}

func TestValidateTriggers(t *testing.T) {
	for _, cfg := range []string{`{}`, `{"kind":"volcano"}`, `{"kind":"schedule"}`, `{"kind":"schedule","cron":"61 * * * *"}`} {
		g := validGraph()
		g.Nodes[0] = node("t", NodeTrigger, cfg)
		if p := problems(t, g); p["nodes.t"] == "" {
			t.Errorf("%s passed", cfg)
		}
	}
	for _, k := range triggerKinds {
		cfg := `{"kind":"` + k + `","cron":"*/5 * * * *"}`
		g := validGraph()
		g.Nodes[0] = node("t", NodeTrigger, cfg)
		if p := problems(t, g); p != nil {
			t.Errorf("%s rejected: %v", cfg, p)
		}
	}
}

func TestValidateLimitsAndIDs(t *testing.T) {
	g := validGraph()
	g.Nodes = append(g.Nodes, node("a", NodeAction, `{"kind":"suppress_alert"}`))
	if p := problems(t, g); p["nodes.a"] == "" {
		t.Errorf("duplicate id passed")
	}
	g = validGraph()
	g.Nodes[4].ID = "bad id!"
	if p := problems(t, g); p["graph"] == "" {
		t.Errorf("bad id passed")
	}
	g = WorkflowGraph{}
	for i := 0; i <= MaxNodes; i++ {
		g.Nodes = append(g.Nodes, node(uuid.NewString(), NodeAction, `{"kind":"suppress_alert"}`))
	}
	if p := problems(t, g); p["graph"] == "" {
		t.Errorf("too many nodes passed")
	}
	g = validGraph()
	g.Nodes[2].Config = json.RawMessage(`[1,2]`)
	if p := problems(t, g); p["nodes.a"] == "" {
		t.Errorf("malformed config passed")
	}
	if p := problems(t, WorkflowGraph{}); p["graph"] == "" {
		t.Errorf("an empty graph passed")
	}
}

func TestCheckGraphDraftsNeedOnlyLimits(t *testing.T) {
	g := WorkflowGraph{Nodes: []Node{node("x", NodeAction, `{}`)}}
	if err := checkGraph(&g, false); err != nil {
		t.Fatalf("a draft was refused: %v", err)
	}
	if err := checkGraph(&g, true); err == nil {
		t.Fatalf("an invalid enabled workflow was accepted")
	}
}

func TestExpressionParsing(t *testing.T) {
	terms, err := parseExpression(`platform == "windows" && tag != vip && severity == critical`)
	if err != nil || len(terms) != 3 {
		t.Fatalf("parse: %v %v", terms, err)
	}
	if !terms[1].negate || terms[1].value != "vip" || terms[0].negate {
		t.Fatalf("terms wrong: %+v", terms)
	}
}

func TestCron(t *testing.T) {
	at := func(s string) time.Time {
		tm, err := time.Parse(time.RFC3339, s)
		if err != nil {
			t.Fatal(err)
		}
		return tm
	}
	cases := []struct {
		expr, when string
		want       bool
	}{
		{"* * * * *", "2026-11-28T10:07:00Z", true},
		{"*/15 * * * *", "2026-11-28T10:30:00Z", true},
		{"*/15 * * * *", "2026-11-28T10:31:00Z", false},
		{"0 3 * * *", "2026-11-28T03:00:00Z", true},
		{"0 3 * * *", "2026-11-28T04:00:00Z", false},
		{"0 9-17 * * 1-5", "2026-11-27T12:00:00Z", true},  // Friday
		{"0 9-17 * * 1-5", "2026-11-28T12:00:00Z", false}, // Saturday
		{"5,35 * * * *", "2026-11-28T10:35:00Z", true},
		{"0 0 1 1 *", "2027-01-01T00:00:00Z", true},
	}
	for _, c := range cases {
		spec, err := parseCron(c.expr)
		if err != nil {
			t.Fatalf("%s: %v", c.expr, err)
		}
		if got := spec.matches(at(c.when)); got != c.want {
			t.Errorf("%s at %s = %v, want %v", c.expr, c.when, got, c.want)
		}
	}
	for _, bad := range []string{"", "* * * *", "60 * * * *", "* 24 * * *", "* * 0 * *", "a * * * *", "*/0 * * * *", "5-1 * * * *"} {
		if _, err := parseCron(bad); err == nil {
			t.Errorf("%q parsed", bad)
		}
	}
}

func TestTriggerMatches(t *testing.T) {
	org, dev := uuid.New(), uuid.New()
	w := &Workflow{Graph: WorkflowGraph{Nodes: []Node{node("t", NodeTrigger, `{"kind":"alert","alertKind":"cpu"}`)}}}
	if !triggerMatches(w, AlertEvent{Org: org, Device: dev, AlertKind: "cpu"}) {
		t.Error("matching alert did not match")
	}
	if triggerMatches(w, AlertEvent{Org: org, Device: dev, AlertKind: "disk"}) {
		t.Error("filtered alert matched")
	}
	if triggerMatches(w, DeviceEvent{Type: EventDeviceOffline, Org: org, Device: dev}) {
		t.Error("another kind matched")
	}
	w.Graph.Nodes[0] = node("t", NodeTrigger, `{"kind":"alert"}`)
	if !triggerMatches(w, AlertEvent{Org: org, Device: dev, AlertKind: "disk"}) {
		t.Error("unfiltered alert trigger did not match")
	}
}

func TestScheduleDue(t *testing.T) {
	w := &Workflow{Graph: WorkflowGraph{Nodes: []Node{node("t", NodeTrigger, `{"kind":"schedule","cron":"30 2 * * *"}`)}}}
	if !scheduleDue(w, time.Date(2026, 11, 28, 2, 30, 0, 0, time.UTC)) {
		t.Error("due minute missed")
	}
	if scheduleDue(w, time.Date(2026, 11, 28, 2, 31, 0, 0, time.UTC)) {
		t.Error("another minute fired")
	}
	w.Graph.Nodes[0] = node("t", NodeTrigger, `{"kind":"manual","cron":"* * * * *"}`)
	if scheduleDue(w, time.Now()) {
		t.Error("a manual trigger fired on a schedule")
	}
}

func TestEventRecord(t *testing.T) {
	var ev Event = ScheduleEvent{Workflow: uuid.New(), Org: uuid.New(), At: time.Date(2026, 11, 28, 1, 2, 3, 0, time.UTC)}
	if ev.Kind() != EventSchedule || ev.DeviceID() != uuid.Nil {
		t.Fatal("schedule event wrong")
	}
	r := eventRecord(ev)
	if r["kind"] != "schedule" || r["scheduledFor"] != "2026-11-28T01:02:03Z" || r["workflowId"] == nil {
		t.Fatalf("record: %v", r)
	}
}

func TestExpandAndOneLine(t *testing.T) {
	got := oneLine(expand("Alert {{alertName}}\r\nBcc: x", map[string]string{"alertName": "CPU\nhigh"}))
	if got != "Alert CPU high Bcc: x" {
		t.Fatalf("got %q", got)
	}
}
