package grouppolicy

import (
	"encoding/json"
	"regexp"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/admx"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// The administrative-template actions (ADR-0083 section 3, slice 2): listing and fetching the controller's PolicyDefinitions
// folder in chunks, reading a GPO's Registry.pol, changing a setting as a list of registry operations, counting what a GPO
// reaches and Group Policy Modeling. The files and the pol are only read.

const (
	// FetchBudget is the base64 characters one fetch result carries (a result line is 64 KiB at most).
	FetchBudget = 44000
	// MaxTemplateBytes is the largest template file the module takes.
	MaxTemplateBytes = 4 << 20
	// MaxFetchPaths is how many files one fetch may name.
	MaxFetchPaths = 40
	// ManifestPage is how many files one listing page holds.
	ManifestPage = 150
	maxOpsText   = 12000
)

var (
	langRe     = regexp.MustCompile(`^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8}){0,2}$`)
	templateRe = regexp.MustCompile(`^([A-Za-z0-9_-]{2,16}/)?[A-Za-z0-9_. -]{1,100}\.(admx|adml)$`)

	pLang      = winmod.Param{Name: "lang", Type: winmod.Text, Required: true, Min: 2, Max: 16, Pattern: langRe}
	pManPage   = winmod.Param{Name: "pageSize", Type: winmod.Int, Min: 1, Max: ManifestPage}
	pPaths     = winmod.Param{Name: "paths", Type: winmod.Text, Required: true, Min: 5, Max: 4200, Check: checkTemplatePaths}
	pFetchOff  = winmod.Param{Name: "offset", Type: winmod.Int, Min: 0, Max: 8000000}
	pOps       = winmod.Param{Name: "ops", Type: winmod.Text, Required: true, Min: 2, Max: maxOpsText}
	pSetting   = winmod.Param{Name: "setting", Type: winmod.Text, Required: true, Min: 1, Max: 200}
	pModelComp = winmod.Param{Name: "computerSom", Type: winmod.DN}
	pModelUser = winmod.Param{Name: "userSom", Type: winmod.DN}
)

func checkTemplatePaths(s string) string {
	parts := strings.Split(s, "|")
	if len(parts) > MaxFetchPaths {
		return "At most 40 files at a time."
	}
	for _, p := range parts {
		if !templateRe.MatchString(p) {
			return "A template path is not valid."
		}
	}
	return ""
}

// ParseOps reads the operations of a policy change and checks each one against the scope: the key is under the scope's hive and
// within the registry bounds, a set operation has a value that suits its type, and nothing else is allowed.
func ParseOps(text, scope string) ([]admx.Op, error) {
	var ops []admx.Op
	dec := json.NewDecoder(strings.NewReader(text))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&ops); err != nil {
		return nil, apperr.Invalid("params.ops", "The operations are not in the expected form.")
	}
	if len(ops) == 0 || len(ops) > 200 {
		return nil, apperr.Invalid("params.ops", "A change has from 1 to 200 operations.")
	}
	want := `HKLM\`
	if scope == "user" {
		want = `HKCU\`
	}
	for i, o := range ops {
		bad := func(msg string) error { return apperr.Invalid("params.ops", "Operation "+itoa(i+1)+": "+msg) }
		if !regKeyRe.MatchString(o.Key) || checkRegKey(o.Key) != "" || !strings.HasPrefix(strings.ToUpper(o.Key), want) {
			return nil, bad("the key is not a " + strings.ToLower(scope) + " key.")
		}
		switch o.Op {
		case "set":
			if !regNameRe.MatchString(o.ValueName) {
				return nil, bad("a value name is needed.")
			}
			if err := ValidateRegValue(o.Type, o.Value); err != nil {
				return nil, bad("the value does not suit its type.")
			}
		case "remove":
			if !regNameRe.MatchString(o.ValueName) {
				return nil, bad("a value name is needed.")
			}
			if o.Type != "" || o.Value != "" {
				return nil, bad("a removal has no value.")
			}
		case "disable":
			if o.ValueName != "" && !regNameRe.MatchString(o.ValueName) {
				return nil, bad("the value name is not valid.")
			}
			if o.Type != "" || o.Value != "" {
				return nil, bad("a disabled value has no value.")
			}
		case "removeKey":
			if o.ValueName != "" || o.Type != "" || o.Value != "" {
				return nil, bad("removing a key names the key only.")
			}
			if strings.Count(o.Key, `\`) < 2 {
				return nil, bad("a key this high cannot be removed.")
			}
		default:
			return nil, bad("the operation is not one of set, disable, remove and removeKey.")
		}
	}
	return ops, nil
}

func itoa(n int) string { b, _ := json.Marshal(n); return string(b) }

func guardPolicyApply() func(map[string]any) error {
	base := guard("policy_apply")
	return func(p map[string]any) error {
		if err := base(p); err != nil {
			return err
		}
		scope, _ := p["scope"].(string)
		text, _ := p["ops"].(string)
		_, err := ParseOps(text, scope)
		return err
	}
}

func guardModeling(p map[string]any) error {
	_, hasComputer := p["computerSom"]
	_, hasUser := p["userSom"]
	if !hasComputer && !hasUser {
		return apperr.Invalid("params.computerSom", "Modeling needs a computer's container, a user's container or both.")
	}
	return nil
}

func admxActions() []winmod.Action {
	manifest := read("admx_manifest", "List the administrative template files", 120, pLang, pOffset, pManPage)
	manifest.Decode, manifest.CountField, manifest.Freshness = winmod.Typed[AdmxManifest](), "files", time.Minute

	fetch := read("admx_fetch", "Read administrative template files", 120, pPaths, pFetchOff)
	fetch.Decode, fetch.Freshness = decodeAdmxFetch, time.Minute

	pol := read("pol_read", "Read a GPO's registry policy file", 300, pID)
	pol.Decode, pol.Freshness = winmod.Typed[PolRead](), time.Minute

	affected := read("gpo_affected", "Count the computers and users a GPO reaches", 300, pID)
	affected.Decode = winmod.Typed[Affected]()

	modeling := read("modeling", "Group Policy Modeling", 300, pModelComp, pModelUser)
	modeling.Decode, modeling.Freshness, modeling.Check = winmod.Typed[Modeling](), time.Minute, guardModeling

	apply := write("policy_apply", "Change an administrative template setting", 180, rbac.PermGPOManage,
		change(pID, pRegScope, pOps, pSetting))
	apply.Check = guardPolicyApply()
	return []winmod.Action{manifest, fetch, pol, affected, modeling, apply}
}

func decodeAdmxFetch(data json.RawMessage) (json.RawMessage, error) {
	v, err := strict[AdmxFetched](data)
	if err != nil {
		return nil, err
	}
	for i := range v.Files {
		v.Files[i].Part = ""
	}
	return json.Marshal(v)
}
