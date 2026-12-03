package secedit

import (
	"fmt"
	"regexp"
	"strconv"
	"strings"
)

// AuditSub is an advanced audit policy subcategory.
type AuditSub struct {
	Category string `json:"category"`
	Name     string `json:"name"`
	GUID     string `json:"guid"`
}

// AuditRow is one line of audit.csv: a subcategory and what is audited (0 none, 1 success, 2 failure, 3 both).
type AuditRow struct {
	Machine   string
	Target    string
	Name      string
	GUID      string
	Inclusion string
	Exclusion string
	Value     int
	raw       string
}

// AuditCSV is a GPO's advanced audit policy file.
type AuditCSV struct {
	Enc  Encoding
	Rows []AuditRow
}

const auditHeader = "Machine Name,Policy Target,Subcategory,Subcategory GUID,Inclusion Setting,Exclusion Setting,Setting Value"

var guidRe = regexp.MustCompile(`^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$`)

// AuditLabel is the words audit.csv writes for a setting value.
func AuditLabel(v int) string {
	switch v {
	case 1:
		return "Success"
	case 2:
		return "Failure"
	case 3:
		return "Success and Failure"
	}
	return "No Auditing"
}

// NewAudit is an empty audit.csv.
func NewAudit() *AuditCSV { return &AuditCSV{Enc: UTF8} }

// ParseAudit reads audit.csv. Rows that are not understood are kept as they were.
func ParseAudit(b []byte) (*AuditCSV, error) {
	text, enc, err := Decode(b)
	if err != nil {
		return nil, err
	}
	a := &AuditCSV{Enc: enc}
	for i, line := range splitLines(text) {
		if i == 0 && strings.HasPrefix(strings.ToLower(line), "machine name,") {
			continue
		}
		if strings.TrimSpace(line) == "" {
			continue
		}
		f := strings.Split(line, ",")
		r := AuditRow{raw: line}
		if len(f) == 7 {
			v, err := strconv.Atoi(strings.TrimSpace(f[6]))
			if err == nil {
				r.Machine, r.Target, r.Name, r.GUID = f[0], f[1], f[2], strings.Trim(strings.TrimSpace(f[3]), "{}")
				r.Inclusion, r.Exclusion, r.Value = f[4], f[5], v
				r.raw = ""
			}
		}
		a.Rows = append(a.Rows, r)
	}
	return a, nil
}

func (r AuditRow) line() string {
	if r.raw != "" {
		return r.raw
	}
	return strings.Join([]string{r.Machine, r.Target, r.Name, "{" + strings.ToUpper(r.GUID) + "}", r.Inclusion, r.Exclusion, strconv.Itoa(r.Value)}, ",")
}

// Bytes writes the file with Windows line endings.
func (a *AuditCSV) Bytes() []byte {
	var sb strings.Builder
	sb.WriteString(auditHeader + "\r\n")
	for _, r := range a.Rows {
		sb.WriteString(r.line() + "\r\n")
	}
	return Encode(sb.String(), a.Enc)
}

// Value returns the setting of a subcategory (by GUID, without braces) and whether the file has a row for it.
func (a *AuditCSV) Value(guid string) (int, bool) {
	for _, r := range a.Rows {
		if r.raw == "" && strings.EqualFold(r.GUID, guid) {
			return r.Value, true
		}
	}
	return 0, false
}

func subByGUID(guid string) (AuditSub, bool) {
	for _, s := range AuditSubcategories {
		if strings.EqualFold(s.GUID, guid) {
			return s, true
		}
	}
	return AuditSub{}, false
}

// Set sets what a subcategory audits (0 to 3). The subcategory must be one Windows has.
func (a *AuditCSV) Set(guid string, value int) error {
	if !guidRe.MatchString(guid) {
		return fmt.Errorf("that is not a subcategory identifier")
	}
	sub, ok := subByGUID(guid)
	if !ok {
		return fmt.Errorf("no audit subcategory %s exists in Windows", guid)
	}
	if value < 0 || value > 3 {
		return fmt.Errorf("an audit setting is 0 (none), 1 (success), 2 (failure) or 3 (both)")
	}
	row := AuditRow{Target: "System", Name: "Audit " + sub.Name, GUID: strings.ToUpper(sub.GUID), Inclusion: AuditLabel(value), Value: value}
	for i, r := range a.Rows {
		if r.raw == "" && strings.EqualFold(r.GUID, guid) {
			row.Machine, row.Target = r.Machine, r.Target
			a.Rows[i] = row
			return nil
		}
	}
	a.Rows = append(a.Rows, row)
	return nil
}

// Remove takes a subcategory out of the file (Not Configured).
func (a *AuditCSV) Remove(guid string) {
	out := a.Rows[:0]
	for _, r := range a.Rows {
		if r.raw == "" && strings.EqualFold(r.GUID, guid) {
			continue
		}
		out = append(out, r)
	}
	a.Rows = out
}
