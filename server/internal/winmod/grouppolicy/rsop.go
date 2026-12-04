package grouppolicy

import (
	"regexp"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// The resultant set of policy of a real computer (ADR-0083 section 6 and ADR-0076's AST rule). Group Policy's own RSoP cmdlet and
// gpresult can name another computer (-Computer, /s), and ADR-0076 forbids a request value reaching a parameter that names a machine. So
// no script names one: rsop_read runs gpresult.exe on the computer it is sent to, with a fixed command line, and the server sends it only
// to a device of the organization that the caller may use the module on. A computer's result is a job on that computer's own agent.
// It reads the computer scope, or, when a user is named (DOMAIN\name), that user's scope as the computer holds it: gpresult /scope user /user
// needs no session of the user, only that the user has signed in to the computer once (amendment 40, decided in review).

// rsopUser is DOMAIN\name: a NetBIOS domain name and an account name, with no slash, quote, space around the parts or leading
// punctuation, so the value is one safe argument to gpresult. The script checks the same pattern again.
var rsopUser = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,62}\\[A-Za-z0-9][A-Za-z0-9._ $-]{0,63}$`)

// RsopGPO is a GPO as gpresult lists it for the computer: its link, its order and why it did or did not apply.
type RsopGPO struct {
	Name             string `json:"name"`
	ID               string `json:"id"`
	Link             string `json:"link"`
	Applied          int    `json:"applied"`
	LinkOrder        int    `json:"linkOrder"`
	LinkEnabled      bool   `json:"linkEnabled"`
	Enforced         bool   `json:"enforced"`
	Valid            bool   `json:"valid"`
	FilterAllowed    bool   `json:"filterAllowed"`
	AccessDenied     bool   `json:"accessDenied"`
	VersionDirectory int    `json:"versionDirectory"`
	VersionSysvol    int    `json:"versionSysvol"`
}

// RsopSOM is a scope of management gpresult searched: the local policy, the site, the domain and each OU on the way down.
type RsopSOM struct {
	Path  string `json:"path"`
	Type  string `json:"type"`
	Order int    `json:"order"`
}

// RsopExtension is a client-side extension's last run.
type RsopExtension struct {
	Name   string `json:"name"`
	ID     string `json:"id"`
	End    string `json:"end"`
	Status string `json:"status"`
	Error  int    `json:"error"`
}

// RsopPolicy is an administrative-template setting that applied, with the GPO that won it.
type RsopPolicy struct {
	GPO        string `json:"gpo"`
	Precedence int    `json:"precedence"`
	Name       string `json:"name"`
	State      string `json:"state"`
	Category   string `json:"category"`
}

// Rsop is group_policy.rsop_read's result.
type Rsop struct {
	Scope            string          `json:"scope"`
	User             string          `json:"user"`
	Computer         string          `json:"computer"`
	Domain           string          `json:"domain"`
	Site             string          `json:"site"`
	SOM              string          `json:"som"`
	ReadTime         string          `json:"readTime"`
	SlowLink         bool            `json:"slowLink"`
	DomainJoined     bool            `json:"domainJoined"`
	GPOs             []RsopGPO       `json:"gpos"`
	Searched         []RsopSOM       `json:"searched"`
	Extensions       []RsopExtension `json:"extensions"`
	Policies         []RsopPolicy    `json:"policies"`
	PoliciesCut      bool            `json:"policiesCut"`
	RegistrySettings int             `json:"registrySettings"`
	SecurityGroups   int             `json:"securityGroups"`
}

func rsopActions() []winmod.Action {
	a := read("rsop_read", "Read the resultant set of policy of a computer or of a user on it", 120,
		winmod.Param{Name: "user", Type: winmod.Text, Max: 128, Pattern: rsopUser})
	a.Decode, a.Freshness = winmod.Typed[Rsop](), time.Minute
	return []winmod.Action{a}
}
