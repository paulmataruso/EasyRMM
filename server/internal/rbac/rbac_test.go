package rbac

import (
	"errors"
	"slices"
	"testing"

	"github.com/google/uuid"
)

var (
	orgA   = uuid.MustParse("00000000-0000-0000-0000-00000000000a")
	orgB   = uuid.MustParse("00000000-0000-0000-0000-00000000000b")
	siteA1 = uuid.MustParse("00000000-0000-0000-0000-0000000000a1")
	siteA2 = uuid.MustParse("00000000-0000-0000-0000-0000000000a2")
	siteB1 = uuid.MustParse("00000000-0000-0000-0000-0000000000b1")
	user   = uuid.MustParse("00000000-0000-0000-0000-000000000001")
)

func mustPrincipal(t *testing.T, as ...Assignment) *Principal {
	t.Helper()
	p, err := NewPrincipal(user, as)
	if err != nil {
		t.Fatal(err)
	}
	return p
}

func TestEveryRolePermissionIsKnown(t *testing.T) {
	for role, def := range Roles {
		if def.Role != role {
			t.Errorf("role %q has mismatched key", role)
		}
		for _, perm := range def.Permissions {
			if !slices.Contains(AllPermissions, perm) && !slices.Contains(AddOnPermissions, perm) {
				t.Errorf("role %q grants unknown permission %q", role, perm)
			}
		}
	}
}

func TestRoleHierarchyIsMonotonic(t *testing.T) {
	order := []Role{RoleReadOnly, RoleTechnician, RoleSiteAdmin, RoleOrgAdmin, RoleSuperAdmin}
	for i := 1; i < len(order); i++ {
		lower, higher := Roles[order[i-1]], Roles[order[i]]
		if lower.Rank >= higher.Rank {
			t.Errorf("%s must rank below %s", lower.Role, higher.Role)
		}
		for _, perm := range lower.Permissions {
			if !slices.Contains(higher.Permissions, perm) {
				t.Errorf("%s has %q but %s does not", lower.Role, perm, higher.Role)
			}
		}
	}
}

func TestReadOnlyHasNoWritePermissions(t *testing.T) {
	for _, perm := range Roles[RoleReadOnly].Permissions {
		if !slices.Contains(viewPerms, perm) {
			t.Errorf("read-only role grants %q", perm)
		}
	}
}

// TestJobViewSensitive: Technicians and above read output and arguments;
// Read-Only sees jobs without them (ADR-0063).
func TestJobViewSensitive(t *testing.T) {
	for role, want := range map[Role]bool{
		RoleReadOnly: false, RoleTechnician: true, RoleSiteAdmin: true, RoleOrgAdmin: true, RoleSuperAdmin: true,
	} {
		perms := Roles[role].Permissions
		if slices.Contains(perms, PermJobViewSensitive) != want || !slices.Contains(perms, PermJobView) {
			t.Errorf("%s: job.view_sensitive %v", role, !want)
		}
	}
	if slices.Contains(viewPerms, PermJobViewSensitive) {
		t.Error("job.view_sensitive is a view permission")
	}
}

// TestDocumentationPermissions: every role reads customer documentation;
// Technicians and above change it (ADR-0066). A site-scoped grant reaches
// its site's rows, never the organization's own.
func TestDocumentationPermissions(t *testing.T) {
	for role, manage := range map[Role]bool{
		RoleReadOnly: false, RoleTechnician: true, RoleSiteAdmin: true, RoleOrgAdmin: true, RoleSuperAdmin: true,
	} {
		perms := Roles[role].Permissions
		if !slices.Contains(perms, PermDocView) || slices.Contains(perms, PermDocManage) != manage {
			t.Errorf("%s: doc.view %v, doc.manage %v", role, slices.Contains(perms, PermDocView), slices.Contains(perms, PermDocManage))
		}
	}
	if !slices.Contains(viewPerms, PermDocView) || slices.Contains(viewPerms, PermDocManage) {
		t.Error("doc.view must be a view permission and doc.manage not")
	}
	tech := mustPrincipal(t, Assignment{Role: RoleTechnician, OrganizationID: orgA, SiteID: siteA1})
	if !tech.Can(PermDocManage, Site(orgA, siteA1)) || tech.Can(PermDocManage, Site(orgA, siteA2)) {
		t.Error("a site technician manages their site's documentation only")
	}
	if tech.Can(PermDocView, Org(orgA)) || !tech.CanInOrg(PermDocView, orgA) {
		t.Error("a site technician reads no organization-level documentation, but holds doc.view in the organization")
	}
}

// TestLogViewPermission: Technicians and above read agent logs, Read-Only
// does not (ADR-0069); log.view is not a view permission.
func TestLogViewPermission(t *testing.T) {
	for role, want := range map[Role]bool{
		RoleReadOnly: false, RoleTechnician: true, RoleSiteAdmin: true, RoleOrgAdmin: true, RoleSuperAdmin: true,
	} {
		if got := slices.Contains(Roles[role].Permissions, PermLogView); got != want {
			t.Errorf("%s: log.view %v, want %v", role, got, want)
		}
	}
	if slices.Contains(viewPerms, PermLogView) {
		t.Error("log.view must not be a view permission")
	}
}

func TestAssignmentValidation(t *testing.T) {
	cases := []struct {
		a     Assignment
		valid bool
	}{
		{Assignment{Role: RoleSuperAdmin}, true},
		{Assignment{Role: RoleSuperAdmin, OrganizationID: orgA}, false},
		{Assignment{Role: RoleOrgAdmin, OrganizationID: orgA}, true},
		{Assignment{Role: RoleOrgAdmin}, false},
		{Assignment{Role: RoleOrgAdmin, OrganizationID: orgA, SiteID: siteA1}, false},
		{Assignment{Role: RoleTechnician, OrganizationID: orgA, SiteID: siteA1}, true},
		{Assignment{Role: RoleTechnician, SiteID: siteA1}, false},
		{Assignment{Role: RoleTechnician}, false},
		{Assignment{Role: "wizard", OrganizationID: orgA}, false},
	}
	for _, c := range cases {
		err := c.a.Validate()
		if (err == nil) != c.valid {
			t.Errorf("%+v: err=%v, want valid=%v", c.a, err, c.valid)
		}
		if err != nil && !errors.Is(err, ErrInvalidAssignment) {
			t.Errorf("error does not wrap ErrInvalidAssignment: %v", err)
		}
	}
	if _, err := NewPrincipal(user, []Assignment{{Role: RoleOrgAdmin}}); err == nil {
		t.Error("NewPrincipal accepted an invalid assignment")
	}
}

func TestSuperAdminCanDoEverything(t *testing.T) {
	p := mustPrincipal(t, Assignment{Role: RoleSuperAdmin})
	if !p.IsSuperAdmin() {
		t.Fatal("IsSuperAdmin false")
	}
	for _, perm := range AllPermissions {
		if !p.Can(perm, Site(orgB, siteB1)) || !p.CanGlobal(perm) {
			t.Errorf("super admin lacks %q", perm)
		}
	}
	if !p.Scope(PermDeviceView).All {
		t.Error("super admin scope should be All")
	}
}

func TestTenantIsolationBetweenOrganizations(t *testing.T) {
	p := mustPrincipal(t, Assignment{Role: RoleOrgAdmin, OrganizationID: orgA})
	if !p.Can(PermDeviceView, Site(orgA, siteA2)) {
		t.Error("org admin cannot see a site in their org")
	}
	if !p.Can(PermUserManage, Org(orgA)) {
		t.Error("org admin cannot manage users in their org")
	}
	for _, perm := range AllPermissions {
		if p.Can(perm, Org(orgB)) || p.Can(perm, Site(orgB, siteB1)) {
			t.Errorf("org admin of A holds %q in org B", perm)
		}
	}
	// A forged resource that pairs org B's site with org A must not pass.
	if p.Can(PermDeviceView, Site(orgB, siteA1)) {
		t.Error("mismatched org/site pair granted access")
	}
}

func TestOrgAdminCannotUseGlobalPermissions(t *testing.T) {
	p := mustPrincipal(t, Assignment{Role: RoleOrgAdmin, OrganizationID: orgA})
	for perm := range globalOnly {
		if p.Can(perm, Org(orgA)) || p.CanGlobal(perm) {
			t.Errorf("org admin holds global-only %q", perm)
		}
	}
	if p.Can(PermDeviceView, Resource{}) {
		t.Error("platform resource accessible without a global grant")
	}
}

func TestSiteScopedTechnician(t *testing.T) {
	p := mustPrincipal(t, Assignment{Role: RoleTechnician, OrganizationID: orgA, SiteID: siteA1})
	if !p.Can(PermRemoteDesktop, Site(orgA, siteA1)) {
		t.Error("technician cannot remote into their site")
	}
	if p.Can(PermRemoteDesktop, Site(orgA, siteA2)) {
		t.Error("technician reached a sibling site")
	}
	if p.Can(PermDeviceRetire, Site(orgA, siteA1)) {
		t.Error("technician can retire devices")
	}
	if p.Can(PermDeviceView, Org(orgA)) {
		t.Error("site technician has organization-wide device view")
	}
	if !p.Can(PermOrgView, Org(orgA)) {
		t.Error("site technician cannot read the parent organization record")
	}
	if p.Can(PermOrgView, Org(orgB)) {
		t.Error("site technician can read an unrelated organization")
	}
	s := p.Scope(PermDeviceView)
	if s.All || len(s.Orgs) != 0 || !slices.Equal(s.Sites, []uuid.UUID{siteA1}) {
		t.Errorf("unexpected scope %+v", s)
	}
	if got := p.OrgsWithSiteAccess(); !slices.Equal(got, []uuid.UUID{orgA}) {
		t.Errorf("OrgsWithSiteAccess = %v", got)
	}
}

func TestSiteAdminNeverManagesOrgOrUsers(t *testing.T) {
	p := mustPrincipal(t, Assignment{Role: RoleSiteAdmin, OrganizationID: orgA, SiteID: siteA1})
	if p.Can(PermOrgManage, Site(orgA, siteA1)) || p.Can(PermUserManage, Site(orgA, siteA1)) {
		t.Error("site-scoped role escaped to organization management")
	}
	if !p.Can(PermEnrollManage, Site(orgA, siteA1)) {
		t.Error("site admin cannot manage enrollment for their site")
	}
}

// Changing EasyPatch's standing rules is for organization administrators
// and above, and never comes from a site grant.
func TestPatchConfigure(t *testing.T) {
	cases := []struct {
		role Role
		want bool
	}{{RoleSuperAdmin, true}, {RoleOrgAdmin, true}, {RoleSiteAdmin, false}, {RoleTechnician, false}, {RoleReadOnly, false}}
	for _, c := range cases {
		if got := slices.Contains(Roles[c.role].Permissions, PermPatchConfigure); got != c.want {
			t.Errorf("%s holds patch.configure: %v", c.role, got)
		}
	}
	org := mustPrincipal(t, Assignment{Role: RoleOrgAdmin, OrganizationID: orgA})
	if !org.Can(PermPatchConfigure, Org(orgA)) || org.Can(PermPatchConfigure, Org(orgB)) {
		t.Error("organization administrator: patch.configure outside their organization, or not in it")
	}
	site := mustPrincipal(t, Assignment{Role: RoleSiteAdmin, OrganizationID: orgA})
	if site.Can(PermPatchConfigure, Org(orgA)) || site.CanAnywhere(PermPatchConfigure) {
		t.Error("site administrator at organization scope holds patch.configure")
	}
}

func TestPatchForceRestart(t *testing.T) {
	for role, want := range map[Role]bool{RoleSuperAdmin: true, RoleOrgAdmin: true, RoleSiteAdmin: false, RoleTechnician: false, RoleReadOnly: false} {
		if got := slices.Contains(Roles[role].Permissions, PermPatchForceRestart); got != want {
			t.Errorf("%s holds patch.force_restart: %v", role, got)
		}
	}
	org := mustPrincipal(t, Assignment{Role: RoleOrgAdmin, OrganizationID: orgA})
	if !org.Can(PermPatchForceRestart, Org(orgA)) || org.Can(PermPatchForceRestart, Org(orgB)) {
		t.Error("organization administrator: patch.force_restart outside their organization, or not in it")
	}
}

func TestScopeMergesOrgAndSiteGrants(t *testing.T) {
	p := mustPrincipal(t,
		Assignment{Role: RoleTechnician, OrganizationID: orgA},
		Assignment{Role: RoleReadOnly, OrganizationID: orgA, SiteID: siteA1}, // redundant with org grant
		Assignment{Role: RoleReadOnly, OrganizationID: orgB, SiteID: siteB1},
	)
	s := p.Scope(PermDeviceView)
	if !slices.Equal(s.Orgs, []uuid.UUID{orgA}) || !slices.Equal(s.Sites, []uuid.UUID{siteB1}) {
		t.Errorf("unexpected scope %+v", s)
	}
	if p.Can(PermTerminal, Site(orgB, siteB1)) {
		t.Error("read-only site grant allowed terminal access")
	}
	if !p.Can(PermTerminal, Site(orgA, siteA1)) {
		t.Error("org technician grant lost on a site that also has a read-only grant")
	}
	if s := p.Scope(PermSettingsManage); !s.Empty() {
		t.Errorf("settings scope should be empty, got %+v", s)
	}
}

func TestNilPrincipalDeniesEverything(t *testing.T) {
	var p *Principal
	if p.Can(PermDeviceView, Site(orgA, siteA1)) || p.CanGlobal(PermDeviceView) || !p.Scope(PermDeviceView).Empty() || p.CanAssign(Assignment{Role: RoleReadOnly, OrganizationID: orgA}) {
		t.Fatal("nil principal granted something")
	}
}

func TestCanAssignPreventsEscalation(t *testing.T) {
	super := mustPrincipal(t, Assignment{Role: RoleSuperAdmin})
	orgAdmin := mustPrincipal(t, Assignment{Role: RoleOrgAdmin, OrganizationID: orgA})
	tech := mustPrincipal(t, Assignment{Role: RoleTechnician, OrganizationID: orgA})

	cases := []struct {
		name  string
		actor *Principal
		a     Assignment
		want  bool
	}{
		{"super grants super", super, Assignment{Role: RoleSuperAdmin}, true},
		{"org admin grants super", orgAdmin, Assignment{Role: RoleSuperAdmin}, false},
		{"org admin grants org admin in own org", orgAdmin, Assignment{Role: RoleOrgAdmin, OrganizationID: orgA}, true},
		{"org admin grants technician on own site", orgAdmin, Assignment{Role: RoleTechnician, OrganizationID: orgA, SiteID: siteA1}, true},
		{"org admin grants in other org", orgAdmin, Assignment{Role: RoleReadOnly, OrganizationID: orgB}, false},
		{"technician grants read-only", tech, Assignment{Role: RoleReadOnly, OrganizationID: orgA}, false},
		{"invalid assignment", super, Assignment{Role: RoleOrgAdmin}, false},
	}
	for _, c := range cases {
		if got := c.actor.CanAssign(c.a); got != c.want {
			t.Errorf("%s: CanAssign=%v want %v", c.name, got, c.want)
		}
	}
}

func TestPermissionsListing(t *testing.T) {
	p := mustPrincipal(t, Assignment{Role: RoleReadOnly, OrganizationID: orgA, SiteID: siteA1})
	got := p.Permissions()
	if slices.Contains(got, PermTerminal) || !slices.Contains(got, PermDeviceView) {
		t.Errorf("unexpected permissions %v", got)
	}
	if !slices.IsSorted(got) {
		t.Error("permissions not sorted")
	}
	if g := p.GlobalPermissions(); len(g) != 0 {
		t.Errorf("a site assignment grants platform-wide %v", g)
	}
	super := mustPrincipal(t, Assignment{Role: RoleSuperAdmin})
	if g := super.GlobalPermissions(); !slices.Contains(g, PermEnrollManage) || !slices.IsSorted(g) {
		t.Errorf("super administrator's platform-wide permissions %v", g)
	}
}

func TestCanAnywhereAndInOrg(t *testing.T) {
	site := mustPrincipal(t, Assignment{Role: RoleTechnician, OrganizationID: orgA, SiteID: siteA1})
	if !site.CanAnywhere(PermScriptView) || !site.CanInOrg(PermScriptView, orgA) {
		t.Error("a site technician cannot read their organization's scripts")
	}
	if site.CanInOrg(PermScriptView, orgB) || site.CanInOrg(PermScriptView, uuid.Nil) {
		t.Error("a site technician reads another organization's or the platform's objects")
	}
	if site.CanAnywhere(PermScriptManage) || site.CanInOrg(PermScriptManage, orgA) {
		t.Error("a technician manages scripts")
	}
	org := mustPrincipal(t, Assignment{Role: RoleSiteAdmin, OrganizationID: orgB})
	if !org.CanInOrg(PermScriptManage, orgB) || org.CanInOrg(PermScriptManage, orgA) {
		t.Error("organization grant not limited to its organization")
	}
	super := mustPrincipal(t, Assignment{Role: RoleSuperAdmin})
	if !super.CanAnywhere(PermScriptManage) || !super.CanInOrg(PermScriptManage, orgA) || !super.CanInOrg(PermScriptManage, uuid.Nil) {
		t.Error("super administrator refused")
	}
	var none *Principal
	if none.CanAnywhere(PermScriptView) || none.CanInOrg(PermScriptView, orgA) || none.CanInOrg(PermScriptView, uuid.Nil) {
		t.Error("nil principal granted something")
	}
}

func TestPlacement(t *testing.T) {
	super := Assignment{Role: RoleSuperAdmin}
	adminA := Assignment{Role: RoleOrgAdmin, OrganizationID: orgA}
	techA1 := Assignment{Role: RoleTechnician, OrganizationID: orgA, SiteID: siteA1}
	techA2 := Assignment{Role: RoleTechnician, OrganizationID: orgA, SiteID: siteA2}
	techB1 := Assignment{Role: RoleTechnician, OrganizationID: orgB, SiteID: siteB1}
	for _, c := range []struct {
		name      string
		as        []Assignment
		org, site uuid.UUID
	}{
		{"none", nil, uuid.Nil, uuid.Nil},
		{"the platform", []Assignment{super}, uuid.Nil, uuid.Nil},
		{"an organization", []Assignment{adminA}, orgA, uuid.Nil},
		{"a site", []Assignment{techA1}, orgA, siteA1},
		{"two sites of one organization", []Assignment{techA1, techA2}, orgA, uuid.Nil},
		{"the organization and a site of it", []Assignment{adminA, techA1}, orgA, uuid.Nil},
		{"two organizations", []Assignment{adminA, techB1}, uuid.Nil, uuid.Nil},
		{"the platform, then an organization", []Assignment{super, adminA}, uuid.Nil, uuid.Nil},
		{"an organization, then the platform", []Assignment{adminA, super}, uuid.Nil, uuid.Nil},
	} {
		org, site := Placement(c.as)
		if org != c.org || site != c.site {
			t.Errorf("%s: %v %v, want %v %v", c.name, org, site, c.org, c.site)
		}
		// The order does not matter.
		if len(c.as) > 1 {
			if org, _ := Placement([]Assignment{c.as[1], c.as[0]}); org != c.org {
				t.Errorf("%s, the other way round: %v", c.name, org)
			}
		}
	}
}

// The Windows module permissions per built-in role (ADR-0073, section 3).
func TestWindowsModulePermissions(t *testing.T) {
	all := []Permission{
		PermDefenderView, PermDefenderManage, PermADView, PermADManage, PermADResetPassword, PermADViewSensitive, PermADHelpdesk,
		PermDefenderViewSensitive, PermDefenderWeaken,
		PermCAView, PermCAManage, PermDNSView, PermDNSManage, PermDHCPView, PermDHCPManage,
		PermSharesView, PermSharesManage, PermPrintView, PermPrintManage, PermBackupView, PermBackupManage,
		PermPrintViewSensitive, PermPrintDestroy,
		PermADFSView, PermNPSView, PermADLDSView, PermADRMSView,
	}
	want := map[Role][]Permission{
		RoleReadOnly: {},
		RoleTechnician: {
			PermDefenderView, PermADView, PermDHCPView, PermPrintView, PermBackupView,
			PermDefenderManage, PermBackupManage, PermPrintManage, PermADHelpdesk,
		},
	}
	want[RoleSiteAdmin] = append(slices.Clone(want[RoleTechnician]),
		PermDNSManage, PermDHCPManage, PermSharesManage, PermCAView, PermDNSView, PermSharesView, PermADViewSensitive,
		PermPrintViewSensitive, PermPrintDestroy,
		PermADFSView, PermNPSView, PermADLDSView, PermADRMSView,
		PermDefenderViewSensitive, PermDefenderWeaken)
	want[RoleOrgAdmin] = append(slices.Clone(want[RoleSiteAdmin]), PermCAManage, PermADManage, PermADResetPassword)
	want[RoleSuperAdmin] = all
	for role, held := range want {
		for _, p := range all {
			if got := slices.Contains(Roles[role].Permissions, p); got != slices.Contains(held, p) {
				t.Errorf("%s holds %s = %v, want %v", role, p, got, !got)
			}
		}
	}
	for _, p := range all {
		if !slices.Contains(AllPermissions, p) {
			t.Errorf("%s is missing from AllPermissions", p)
		}
	}
}

// Hyper-V permissions per built-in role (ADR-0099 section 1).
func TestHyperVPermissions(t *testing.T) {
	site := []Permission{PermHyperVView, PermHyperVOperate, PermHyperVManage, PermHyperVDestroy, PermHyperVConsole}
	// hyperv.trust (ADR-0115 section 9) decides which hosts may open which VMs' keys: organization administrators and up, never a site's.
	all := append(slices.Clone(site), PermHyperVTrust)
	want := map[Role][]Permission{
		RoleReadOnly:   {},
		RoleTechnician: {PermHyperVView, PermHyperVOperate},
		RoleSiteAdmin:  site,
		RoleOrgAdmin:   all,
		RoleSuperAdmin: all,
	}
	for role, held := range want {
		for _, p := range all {
			if got := slices.Contains(Roles[role].Permissions, p); got != slices.Contains(held, p) {
				t.Errorf("%s holds %s = %v, want %v", role, p, got, !got)
			}
		}
	}
	for _, p := range all {
		if !slices.Contains(AllPermissions, p) {
			t.Errorf("%s is missing from AllPermissions", p)
		}
	}
}

func TestScopedPermissions(t *testing.T) {
	p := mustPrincipal(t,
		Assignment{Role: RoleTechnician, OrganizationID: orgA},
		Assignment{Role: RoleReadOnly, OrganizationID: orgB, SiteID: siteB1})
	got := p.ScopedPermissions()
	dev := got[PermDeviceView]
	if !slices.Contains(dev.Orgs, orgA) || !slices.Contains(dev.Sites, siteB1) || dev.All {
		t.Errorf("device.view scope = %+v", dev)
	}
	if _, ok := got[PermTerminal]; !ok {
		t.Error("terminal scope missing")
	}
	if s := got[PermTerminal]; slices.Contains(s.Sites, siteB1) {
		t.Errorf("read-only site grants terminal: %+v", s)
	}
	super := mustPrincipal(t, Assignment{Role: RoleSuperAdmin})
	if g := super.ScopedPermissions(); len(g) != 0 {
		t.Errorf("platform-wide permissions listed as scoped: %v", g)
	}
}

// The recovery-key permissions are held by the add-on roles alone: no
// built-in role, the super administrator included, implies them.
func TestRecoveryKeyPermissionsAreAddOnOnly(t *testing.T) {
	for role, def := range Roles {
		for _, perm := range AddOnPermissions {
			has := slices.Contains(def.Permissions, perm)
			want := (role == RoleKeyReader && perm == PermRecoveryKeyRead) || (role == RoleKeyApprover && perm == PermRecoveryKeyApprove)
			if has != want {
				t.Errorf("%s holds %s = %v, want %v", role, perm, has, want)
			}
		}
	}
	su := mustPrincipal(t, Assignment{Role: RoleSuperAdmin})
	if su.CanGlobal(PermRecoveryKeyRead) || su.Can(PermRecoveryKeyApprove, Org(orgA)) {
		t.Error("a super administrator holds a recovery-key permission without the add-on")
	}
	p := mustPrincipal(t, Assignment{Role: RoleTechnician, OrganizationID: orgA}, Assignment{Role: RoleKeyReader, SiteID: siteA1, OrganizationID: orgA})
	if !p.Can(PermRecoveryKeyRead, Site(orgA, siteA1)) || p.Can(PermRecoveryKeyRead, Site(orgA, siteA2)) || p.Can(PermRecoveryKeyApprove, Site(orgA, siteA1)) {
		t.Error("the add-on is not scoped like a device permission")
	}
}

// The event viewer (ADR-0068): Technicians and above query one computer's
// logs; the Security log and sensitive fields are for organization
// administrators and above, from organization-wide grants only.
func TestEventlogPermissions(t *testing.T) {
	for _, c := range []struct {
		role       Role
		view, sens bool
	}{{RoleSuperAdmin, true, true}, {RoleOrgAdmin, true, true}, {RoleSiteAdmin, true, false}, {RoleTechnician, true, false}, {RoleReadOnly, false, false}} {
		if got := slices.Contains(Roles[c.role].Permissions, PermEventlogView); got != c.view {
			t.Errorf("%s holds eventlog.view: %v", c.role, got)
		}
		if got := slices.Contains(Roles[c.role].Permissions, PermLogViewSensitive); got != c.sens {
			t.Errorf("%s holds log.view_sensitive: %v", c.role, got)
		}
	}
	org := mustPrincipal(t, Assignment{Role: RoleOrgAdmin, OrganizationID: orgA})
	if !org.Can(PermLogViewSensitive, Org(orgA)) || !org.Can(PermLogViewSensitive, Site(orgA, siteA1)) || org.Can(PermLogViewSensitive, Org(orgB)) {
		t.Error("an organization administrator holds log.view_sensitive in their organization only")
	}
	// A site grant never gives it, whatever the role says.
	if !orgWideOnly[PermLogViewSensitive] {
		t.Error("log.view_sensitive is not organization-wide only")
	}
	site := mustPrincipal(t, Assignment{Role: RoleSiteAdmin, OrganizationID: orgA, SiteID: siteA1})
	if site.Can(PermLogViewSensitive, Site(orgA, siteA1)) || site.CanAnywhere(PermLogViewSensitive) {
		t.Error("a site-scoped grant gave log.view_sensitive")
	}
	if !site.Can(PermEventlogView, Site(orgA, siteA1)) {
		t.Error("a site-scoped administrator reads the logs of their site")
	}
}

// Managing logs (ADR-0068, slices 4 and 6): settings and clears at Site
// Administrators and above; the Security log's only from organization-wide
// grants of Organization Administrators and above.
func TestEventlogManagePermissions(t *testing.T) {
	for _, c := range []struct {
		role         Role
		manage, secu bool
	}{{RoleSuperAdmin, true, true}, {RoleOrgAdmin, true, true}, {RoleSiteAdmin, true, false}, {RoleTechnician, false, false}, {RoleReadOnly, false, false}} {
		if got := slices.Contains(Roles[c.role].Permissions, PermEventlogManage); got != c.manage {
			t.Errorf("%s holds eventlog.manage: %v", c.role, got)
		}
		if got := slices.Contains(Roles[c.role].Permissions, PermEventlogClearSecurity); got != c.secu {
			t.Errorf("%s holds eventlog.clear_security: %v", c.role, got)
		}
	}
	if !orgWideOnly[PermEventlogClearSecurity] || orgWideOnly[PermEventlogManage] {
		t.Error("only the Security log's permission is organization-wide")
	}
	site := mustPrincipal(t, Assignment{Role: RoleSiteAdmin, OrganizationID: orgA, SiteID: siteA1})
	if !site.Can(PermEventlogManage, Site(orgA, siteA1)) || site.Can(PermEventlogManage, Site(orgA, siteA2)) || site.CanAnywhere(PermEventlogClearSecurity) {
		t.Error("a site administrator manages the logs of their site and never the Security log's")
	}
	org := mustPrincipal(t, Assignment{Role: RoleOrgAdmin, OrganizationID: orgA})
	if !org.Can(PermEventlogClearSecurity, Site(orgA, siteA1)) || org.Can(PermEventlogClearSecurity, Org(orgB)) {
		t.Error("an organization administrator clears the Security log in their organization only")
	}
}

// Drive self-tests (ADR-0065, slice 7) write to a drive: Site Administrators
// and above, at their sites; never a Technician or a viewer.
func TestDiskSelfTestPermission(t *testing.T) {
	for _, c := range []struct {
		role Role
		want bool
	}{{RoleSuperAdmin, true}, {RoleOrgAdmin, true}, {RoleSiteAdmin, true}, {RoleTechnician, false}, {RoleReadOnly, false}} {
		if got := slices.Contains(Roles[c.role].Permissions, PermDiskSelfTest); got != c.want {
			t.Errorf("%s holds disk.selftest: %v", c.role, got)
		}
	}
	site := mustPrincipal(t, Assignment{Role: RoleSiteAdmin, OrganizationID: orgA, SiteID: siteA1})
	if !site.Can(PermDiskSelfTest, Site(orgA, siteA1)) || site.Can(PermDiskSelfTest, Site(orgA, siteA2)) {
		t.Error("a site administrator runs self-tests at their own site only")
	}
}

// WinUtil items change a Windows computer's settings (ADR-0109): Site Administrators and above, at their sites.
func TestWinUtilRunPermission(t *testing.T) {
	for _, c := range []struct {
		role Role
		want bool
	}{{RoleSuperAdmin, true}, {RoleOrgAdmin, true}, {RoleSiteAdmin, true}, {RoleTechnician, false}, {RoleReadOnly, false}} {
		if got := slices.Contains(Roles[c.role].Permissions, PermWinUtilRun); got != c.want {
			t.Errorf("%s holds winutil.run: %v", c.role, got)
		}
	}
	site := mustPrincipal(t, Assignment{Role: RoleSiteAdmin, OrganizationID: orgA, SiteID: siteA1})
	if !site.Can(PermWinUtilRun, Site(orgA, siteA1)) || site.Can(PermWinUtilRun, Site(orgA, siteA2)) {
		t.Error("a site administrator runs WinUtil items at their own site only")
	}
}
