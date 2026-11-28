package automation

import (
	"encoding/json"
	"fmt"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// Node types.
const (
	NodeTrigger   = "trigger"
	NodeCondition = "condition"
	NodeAction    = "action"
	NodeDelay     = "delay"
)

// Condition kinds.
const (
	CondPlatform   = "platform"
	CondGroup      = "group"
	CondTag        = "tag"
	CondAlertKind  = "alert_kind"
	CondExpression = "expression"
)

// Action kinds.
const (
	ActRunScript     = "run_script"
	ActSendEmail     = "send_email"
	ActSuppressAlert = "suppress_alert"
	ActAddTag        = "add_tag"
	ActRemoveTag     = "remove_tag"
	ActMoveGroup     = "move_group"
)

// Edge labels leaving a condition node.
const (
	LabelTrue  = "true"
	LabelFalse = "false"
)

// Limits on a graph.
const (
	MaxNodes        = 100
	MaxEdges        = 300
	MaxDelayMinutes = 60
	// MaxTotalDelay bounds the delays of one workflow together, so that an
	// execution that outlives it is known to be dead.
	MaxTotalDelay  = 120
	MaxRecipients  = 20
	MaxTagLength   = 64
	MaxName        = 200
	MaxDescription = 2000
)

// Position is where the editor draws a node.
type Position struct {
	X float64 `json:"x"`
	Y float64 `json:"y"`
}

// Node is one step of a workflow.
type Node struct {
	ID       string          `json:"id"`
	Type     string          `json:"type"`
	Config   json.RawMessage `json:"config"`
	Position Position        `json:"position"`
}

// Edge joins two nodes. Label is "true" or "false" on an edge leaving a
// condition, and free text otherwise.
type Edge struct {
	Source string `json:"source"`
	Target string `json:"target"`
	Label  string `json:"label,omitempty"`
}

// WorkflowGraph is a workflow's nodes and the edges between them.
type WorkflowGraph struct {
	Nodes []Node `json:"nodes"`
	Edges []Edge `json:"edges"`
}

// nodeConfig is every setting a node may carry; each node type reads its
// own.
type nodeConfig struct {
	// Kind picks the trigger, condition or action.
	Kind string `json:"kind"`
	// Trigger.
	AlertKind string `json:"alertKind,omitempty"` // narrows an alert trigger
	Cron      string `json:"cron,omitempty"`
	// Condition.
	Value      string `json:"value,omitempty"`
	Expression string `json:"expression,omitempty"`
	// Actions.
	ScriptID string   `json:"scriptId,omitempty"`
	Args     []string `json:"args,omitempty"`
	To       []string `json:"to,omitempty"`
	Subject  string   `json:"subject,omitempty"`
	Body     string   `json:"body,omitempty"`
	Tag      string   `json:"tag,omitempty"`
	GroupID  string   `json:"groupId,omitempty"`
	// Delay.
	Minutes int `json:"minutes,omitempty"`
}

func (n Node) config() (nodeConfig, error) {
	var c nodeConfig
	if len(n.Config) == 0 {
		return c, nil
	}
	if err := json.Unmarshal(n.Config, &c); err != nil {
		return c, fmt.Errorf("its settings are not valid")
	}
	return c, nil
}

// Trigger returns the graph's trigger node.
func (g *WorkflowGraph) Trigger() (Node, bool) {
	for _, n := range g.Nodes {
		if n.Type == NodeTrigger {
			return n, true
		}
	}
	return Node{}, false
}

// out returns the edges leaving a node, in graph order.
func (g *WorkflowGraph) out(id string) []Edge {
	var es []Edge
	for _, e := range g.Edges {
		if e.Source == id {
			es = append(es, e)
		}
	}
	return es
}

func (g *WorkflowGraph) node(id string) (Node, bool) {
	for _, n := range g.Nodes {
		if n.ID == id {
			return n, true
		}
	}
	return Node{}, false
}

var nodeIDPattern = regexp.MustCompile(`^[A-Za-z0-9_.-]{1,64}$`)

// Validate checks that the graph can run: it has one trigger, every node is
// of a known type with the settings it needs, the edges join existing nodes
// and nothing loops. It returns every problem found, keyed by "nodes.<id>"
// or "graph".
func (g *WorkflowGraph) Validate() error {
	f := apperr.Fields{}
	if len(g.Nodes) > MaxNodes {
		f.Add("graph", fmt.Sprintf("Use at most %d nodes.", MaxNodes))
		return f.Err()
	}
	if len(g.Edges) > MaxEdges {
		f.Add("graph", fmt.Sprintf("Use at most %d connections.", MaxEdges))
		return f.Err()
	}
	ids := map[string]bool{}
	triggers := 0
	for _, n := range g.Nodes {
		key := "nodes." + n.ID
		if !nodeIDPattern.MatchString(n.ID) {
			f.Add("graph", "Every node needs an id of letters, digits, dots, dashes and underscores.")
			continue
		}
		if ids[n.ID] {
			f.Add(key, "Two nodes share this id.")
			continue
		}
		ids[n.ID] = true
		c, err := n.config()
		if err != nil {
			f.Add(key, "The node's settings are not valid.")
			continue
		}
		if n.Type == NodeTrigger {
			triggers++
		}
		if msg := checkNode(n.Type, c); msg != "" {
			f.Add(key, msg)
		}
	}
	delay := 0
	for _, n := range g.Nodes {
		if c, err := n.config(); err == nil && n.Type == NodeDelay {
			delay += c.Minutes
		}
	}
	f.Check(delay <= MaxTotalDelay, "graph", fmt.Sprintf("The delays add up to more than %d minutes.", MaxTotalDelay))
	f.Check(triggers == 1, "graph", "A workflow needs exactly one trigger.")

	incoming := map[string]int{}
	for _, e := range g.Edges {
		switch {
		case !ids[e.Source] || !ids[e.Target]:
			f.Add("graph", "A connection joins a node that does not exist.")
		case e.Source == e.Target:
			f.Add("graph", "A node cannot connect to itself.")
		default:
			incoming[e.Target]++
			if t, _ := g.node(e.Target); t.Type == NodeTrigger {
				f.Add("graph", "Nothing can lead into the trigger.")
			}
			if s, _ := g.node(e.Source); s.Type == NodeCondition && e.Label != LabelTrue && e.Label != LabelFalse {
				f.Add("nodes."+s.ID, `Connections leaving a condition must be labelled "true" or "false".`)
			}
		}
	}
	for _, n := range g.Nodes {
		if n.Type != NodeTrigger && ids[n.ID] && incoming[n.ID] == 0 {
			f.Add("nodes."+n.ID, "Nothing leads to this node.")
		}
	}
	if len(f) == 0 && g.hasCycle() {
		f.Add("graph", "The workflow loops back on itself.")
	}
	return f.Err()
}

func checkNode(typ string, c nodeConfig) string {
	switch typ {
	case NodeTrigger:
		if !slices.Contains(triggerKinds, c.Kind) {
			return "Choose what starts the workflow."
		}
		if c.Kind == EventSchedule {
			if _, err := parseCron(c.Cron); err != nil {
				return "The schedule is not a valid cron expression: " + err.Error()
			}
		}
	case NodeCondition:
		switch c.Kind {
		case CondPlatform:
			if !slices.Contains([]string{"windows", "linux", "macos", "other"}, c.Value) {
				return "Choose windows, linux, macos or other."
			}
		case CondGroup:
			if _, err := uuid.Parse(c.Value); err != nil {
				return "Choose a device group."
			}
		case CondTag:
			if !validTag(c.Value) {
				return "Enter a tag."
			}
		case CondAlertKind:
			if strings.TrimSpace(c.Value) == "" {
				return "Enter the alert kind."
			}
		case CondExpression:
			if _, err := parseExpression(c.Expression); err != nil {
				return err.Error()
			}
		default:
			return "Choose the condition to check."
		}
	case NodeAction:
		return checkAction(c)
	case NodeDelay:
		if c.Minutes < 1 || c.Minutes > MaxDelayMinutes {
			return fmt.Sprintf("Wait between 1 and %d minutes.", MaxDelayMinutes)
		}
	default:
		return "Unknown node type."
	}
	return ""
}

func checkAction(c nodeConfig) string {
	switch c.Kind {
	case ActRunScript:
		if _, err := uuid.Parse(c.ScriptID); err != nil {
			return "Choose a script."
		}
	case ActSendEmail:
		if len(c.To) == 0 || len(c.To) > MaxRecipients {
			return fmt.Sprintf("Enter between 1 and %d recipients.", MaxRecipients)
		}
		for _, a := range c.To {
			if !strings.Contains(a, "@") || strings.ContainsAny(a, " \r\n<>,;") {
				return "Enter valid e-mail addresses."
			}
		}
		if strings.TrimSpace(c.Subject) == "" || strings.ContainsAny(c.Subject, "\r\n") {
			return "Enter a one-line subject."
		}
	case ActSuppressAlert:
	case ActAddTag, ActRemoveTag:
		if !validTag(c.Tag) {
			return "Enter a tag."
		}
	case ActMoveGroup:
		if _, err := uuid.Parse(c.GroupID); err != nil {
			return "Choose a device group."
		}
	default:
		return "Choose the action to run."
	}
	return ""
}

func validTag(t string) bool {
	return t != "" && len(t) <= MaxTagLength && strings.TrimSpace(t) == t && !strings.ContainsAny(t, "\r\n\x00")
}

// hasCycle reports a directed cycle, by depth-first search.
func (g *WorkflowGraph) hasCycle() bool {
	const visiting, done = 1, 2
	state := map[string]int{}
	var visit func(id string) bool
	visit = func(id string) bool {
		switch state[id] {
		case visiting:
			return true
		case done:
			return false
		}
		state[id] = visiting
		for _, e := range g.out(id) {
			if visit(e.Target) {
				return true
			}
		}
		state[id] = done
		return false
	}
	for _, n := range g.Nodes {
		if visit(n.ID) {
			return true
		}
	}
	return false
}

// ---------------------------------------------------------------------------
// Expressions: `field == "value" && field != "value"`.
// ---------------------------------------------------------------------------

type term struct {
	field, value string
	negate       bool
}

var exprFields = []string{"platform", "groupId", "tag", "alertKind", "severity"}

var termPattern = regexp.MustCompile(`^\s*([A-Za-z]+)\s*(==|!=)\s*(?:"([^"]*)"|([^\s"]+))\s*$`)

func parseExpression(s string) ([]term, error) {
	if strings.TrimSpace(s) == "" {
		return nil, fmt.Errorf("Enter an expression, such as platform == \"windows\".")
	}
	var terms []term
	for _, part := range strings.Split(s, "&&") {
		m := termPattern.FindStringSubmatch(part)
		if m == nil {
			return nil, fmt.Errorf("The expression must be terms such as platform == \"windows\" joined with &&.")
		}
		if !slices.Contains(exprFields, m[1]) {
			return nil, fmt.Errorf("The expression can test %s.", strings.Join(exprFields, ", "))
		}
		v := m[3]
		if v == "" {
			v = m[4]
		}
		terms = append(terms, term{field: m[1], value: v, negate: m[2] == "!="})
	}
	return terms, nil
}

// ---------------------------------------------------------------------------
// Cron: five fields (minute hour day-of-month month day-of-week), UTC.
// ---------------------------------------------------------------------------

type cronSpec struct {
	min, hour, dom, month, dow map[int]bool
}

func parseCron(s string) (*cronSpec, error) {
	f := strings.Fields(s)
	if len(f) != 5 {
		return nil, fmt.Errorf("use five fields: minute hour day month weekday")
	}
	bounds := [5][2]int{{0, 59}, {0, 23}, {1, 31}, {1, 12}, {0, 6}}
	var sets [5]map[int]bool
	for i, field := range f {
		set, err := cronField(field, bounds[i][0], bounds[i][1])
		if err != nil {
			return nil, err
		}
		sets[i] = set
	}
	return &cronSpec{sets[0], sets[1], sets[2], sets[3], sets[4]}, nil
}

func cronField(field string, lo, hi int) (map[int]bool, error) {
	set := map[int]bool{}
	for _, part := range strings.Split(field, ",") {
		step := 1
		if base, st, ok := strings.Cut(part, "/"); ok {
			n, err := strconv.Atoi(st)
			if err != nil || n < 1 {
				return nil, fmt.Errorf("bad step %q", part)
			}
			step, part = n, base
		}
		from, to := lo, hi
		if part != "*" {
			a, b, isRange := strings.Cut(part, "-")
			x, err := strconv.Atoi(a)
			if err != nil {
				return nil, fmt.Errorf("bad value %q", part)
			}
			from, to = x, x
			if isRange {
				if to, err = strconv.Atoi(b); err != nil {
					return nil, fmt.Errorf("bad range %q", part)
				}
			} else if step > 1 {
				to = hi
			}
		}
		if from < lo || to > hi || from > to {
			return nil, fmt.Errorf("%q is outside %d-%d", part, lo, hi)
		}
		for v := from; v <= to; v += step {
			set[v] = true
		}
	}
	return set, nil
}

// matches reports whether t (in UTC, to the minute) is a time the schedule
// names.
func (c *cronSpec) matches(t time.Time) bool {
	t = t.UTC()
	return c.min[t.Minute()] && c.hour[t.Hour()] && c.dom[t.Day()] && c.month[int(t.Month())] && c.dow[int(t.Weekday())]
}
