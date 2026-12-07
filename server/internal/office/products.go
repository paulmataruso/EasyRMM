// Package office is the contract for the one-click Microsoft Office install
// (ADR-0105): the product IDs, update channels, languages, ExcludeApp list,
// the operating-system support matrix, the removeOld mapping, the request
// rules and the options the console renders. It holds data and rules only: no
// network, no database. The job (WP-O1) and the device script (WP-O2) take
// every table from here, so a product or channel is added in one place.
//
// Facts were read on Microsoft Learn on 2026-12-07 and each table cites its
// page. Anything the pages did not state is called out as "not verified" in a
// comment instead of being guessed.
package office

import "slices"

// Family groups products that share a licence and an update channel family.
type Family string

const (
	// FamilyM365 is Microsoft 365 Apps, a subscription that signs in.
	FamilyM365 Family = "m365"
	// FamilyLTSC2024 is Office LTSC 2024, a volume licence.
	FamilyLTSC2024 Family = "ltsc2024"
	// FamilyLTSC2021 is Office LTSC 2021, a volume licence.
	FamilyLTSC2021 Family = "ltsc2021"
)

// Families lists every family in display order. Office 2019 is not offered:
// its support ended on 2025-10-14 (support.microsoft.com, "Office suites for
// enterprise, business, education, and government"). Retail Home, Personal
// and Professional need the end user's own purchase and are not offered for
// managed computers.
var Families = []Family{FamilyM365, FamilyLTSC2024, FamilyLTSC2021}

// Valid reports whether f is a known family.
func (f Family) Valid() bool { return slices.Contains(Families, f) }

// Licensing is how a product is activated.
type Licensing string

const (
	// LicensingSignin is a subscription: users sign in with their account.
	LicensingSignin Licensing = "signin"
	// LicensingVolume is a volume licence: the install carries a GVLK and
	// activates against KMS or Active Directory.
	LicensingVolume Licensing = "volume"
)

// Role says what a product is inside an install: the main suite, or an
// add-on (Visio or Project) that is installed beside it.
type Role string

// The roles.
const (
	RoleSuite   Role = "suite"
	RoleVisio   Role = "visio"
	RoleProject Role = "project"
)

// Addon reports whether the role is Visio or Project.
func (r Role) Addon() bool { return r == RoleVisio || r == RoleProject }

// Product is one Office Deployment Tool product ID.
type Product struct {
	// ID is the ODT Product ID, exactly as Microsoft writes it.
	ID string `json:"id"`
	// Name is what the console shows.
	Name      string    `json:"name"`
	Family    Family    `json:"family"`
	Role      Role      `json:"role"`
	Licensing Licensing `json:"licensing"`
	// Edition separates products of one role that exclude each other: Pro
	// Plus and Standard, Visio Pro and Standard, Project Pro and Standard.
	// Within a role only one product may be chosen, so Edition is for display.
	Edition string `json:"edition,omitempty"`
	// EEAID is the product ID to use for tenants in the EEA or Switzerland on
	// "no Teams" plans; empty when the product has none. Using the wrong ID
	// means Office cannot be activated.
	EEAID string `json:"eeaId,omitempty"`
}

// Product IDs. Source: "Product IDs supported by the Office Deployment Tool
// for Click-to-Run",
// https://learn.microsoft.com/en-us/troubleshoot/microsoft-365/microsoft-365-apps/office-suite-issues/product-ids-supported-office-deployment-click-to-run
// (canonical copy at learn.microsoft.com/en-us/previous-versions/troubleshoot/microsoft-365/microsoft-365-apps/office-suite-problems/product-ids-supported-office-deployment-click-to-run;
// updated 2026-06-25; fetched and read in full on 2026-12-07). That page
// lists, for subscription products: O365ProPlusRetail, O365BusinessRetail,
// VisioProRetail, ProjectProRetail, AccessRuntimeRetail, LanguagePack, and for
// the EEA "no Teams" plans O365ProPlusEEANoTeamsRetail and
// O365BusinessEEANoTeamsRetail; and for volume Office LTSC 2021 and 2024:
// ProPlus{2021,2024}Volume, Standard{2021,2024}Volume,
// ProjectPro{2021,2024}Volume, ProjectStd{2021,2024}Volume,
// VisioPro{2021,2024}Volume and VisioStd{2021,2024}Volume.
// "Deploy Office LTSC 2024" (https://learn.microsoft.com/en-us/office/ltsc/2024/deploy,
// updated 2026-12-02) lists the same six 2024 IDs.
// The page's other IDs (single apps, retail Home/Professional, SPLA,
// Skype for Business, AccessRuntime, LanguagePack) are deliberately not
// offered here.
var products = []Product{
	{ID: "O365ProPlusRetail", Name: "Microsoft 365 Apps for enterprise", Family: FamilyM365, Role: RoleSuite, Licensing: LicensingSignin, Edition: "enterprise", EEAID: "O365ProPlusEEANoTeamsRetail"},
	{ID: "O365BusinessRetail", Name: "Microsoft 365 Apps for business", Family: FamilyM365, Role: RoleSuite, Licensing: LicensingSignin, Edition: "business", EEAID: "O365BusinessEEANoTeamsRetail"},
	{ID: "VisioProRetail", Name: "Visio (subscription)", Family: FamilyM365, Role: RoleVisio, Licensing: LicensingSignin, Edition: "pro"},
	{ID: "ProjectProRetail", Name: "Project (subscription)", Family: FamilyM365, Role: RoleProject, Licensing: LicensingSignin, Edition: "pro"},

	{ID: "ProPlus2024Volume", Name: "Office LTSC Professional Plus 2024", Family: FamilyLTSC2024, Role: RoleSuite, Licensing: LicensingVolume, Edition: "pro"},
	{ID: "Standard2024Volume", Name: "Office LTSC Standard 2024", Family: FamilyLTSC2024, Role: RoleSuite, Licensing: LicensingVolume, Edition: "std"},
	{ID: "VisioPro2024Volume", Name: "Visio LTSC Professional 2024", Family: FamilyLTSC2024, Role: RoleVisio, Licensing: LicensingVolume, Edition: "pro"},
	{ID: "VisioStd2024Volume", Name: "Visio LTSC Standard 2024", Family: FamilyLTSC2024, Role: RoleVisio, Licensing: LicensingVolume, Edition: "std"},
	{ID: "ProjectPro2024Volume", Name: "Project Professional 2024", Family: FamilyLTSC2024, Role: RoleProject, Licensing: LicensingVolume, Edition: "pro"},
	{ID: "ProjectStd2024Volume", Name: "Project Standard 2024", Family: FamilyLTSC2024, Role: RoleProject, Licensing: LicensingVolume, Edition: "std"},

	{ID: "ProPlus2021Volume", Name: "Office LTSC Professional Plus 2021", Family: FamilyLTSC2021, Role: RoleSuite, Licensing: LicensingVolume, Edition: "pro"},
	{ID: "Standard2021Volume", Name: "Office LTSC Standard 2021", Family: FamilyLTSC2021, Role: RoleSuite, Licensing: LicensingVolume, Edition: "std"},
	{ID: "VisioPro2021Volume", Name: "Visio LTSC Professional 2021", Family: FamilyLTSC2021, Role: RoleVisio, Licensing: LicensingVolume, Edition: "pro"},
	{ID: "VisioStd2021Volume", Name: "Visio LTSC Standard 2021", Family: FamilyLTSC2021, Role: RoleVisio, Licensing: LicensingVolume, Edition: "std"},
	{ID: "ProjectPro2021Volume", Name: "Project Professional 2021", Family: FamilyLTSC2021, Role: RoleProject, Licensing: LicensingVolume, Edition: "pro"},
	{ID: "ProjectStd2021Volume", Name: "Project Standard 2021", Family: FamilyLTSC2021, Role: RoleProject, Licensing: LicensingVolume, Edition: "std"},
}

// Products returns a copy of the product table in display order.
func Products() []Product { return slices.Clone(products) }

// ProductByID finds a product by its (non-EEA) ID.
func ProductByID(id string) (Product, bool) {
	for _, p := range products {
		if p.ID == id {
			return p, true
		}
	}
	return Product{}, false
}

// IsEEAID reports whether id is one of the EEA "no Teams" forms. Requests may
// not name these directly: they carry eea=true and the server swaps the ID,
// so there is one route and the two can never disagree.
func IsEEAID(id string) bool {
	for _, p := range products {
		if p.EEAID != "" && p.EEAID == id {
			return true
		}
	}
	return false
}

// ODTProductID is the ID written into configuration.xml for p, honouring the
// EEA form.
func ODTProductID(p Product, eea bool) string {
	if eea && p.EEAID != "" {
		return p.EEAID
	}
	return p.ID
}
