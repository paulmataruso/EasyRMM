package easypatch

import "testing"

func TestProductCodesAreOnlyTheEasyPatchAgents(t *testing.T) {
	const code = "{3F2504E0-4F89-41D3-9A0C-0305E82C3301}"
	got := productCodes([]uninstallEntry{
		{Key: code, DisplayName: " easypatch agent "},
		{Key: "{3F2504E0-4F89-41D3-9A0C-0305E82C3302}", DisplayName: "EasyRMM Agent"},
		{Key: "EasyPatch Agent", DisplayName: "EasyPatch Agent"}, // not a product code
		{Key: "{not-a-guid}", DisplayName: "EasyPatch Agent"},
		{Key: "{3F2504E0-4F89-41D3-9A0C-0305E82C3303}", DisplayName: "EasyPatch Agent Extras"},
	})
	if len(got) != 1 || got[0] != code {
		t.Errorf("%v", got)
	}
}

func TestPackageOwnerReadsDpkgAndRpm(t *testing.T) {
	for _, tc := range []struct{ tool, out, want string }{
		{"dpkg", "easypatch-agent: /opt/easypatch/easypatch-agent\n", "easypatch-agent"},
		{"dpkg", "easypatch-agent:amd64: /opt/easypatch/easypatch-agent\n", "easypatch-agent"},
		{"dpkg", "dpkg-query: no path found matching pattern /opt/easypatch/easypatch-agent\n", ""},
		{"dpkg", "x y; rm -rf /: /opt\n", ""},
		{"dpkg", "", ""},
		{"rpm", "easypatch-agent", "easypatch-agent"},
		{"rpm", "file /opt/x is not owned by any package", ""},
		{"rpm", "a b", ""},
	} {
		if got := packageOwner(tc.tool, tc.out); got != tc.want {
			t.Errorf("%s %q: %q, want %q", tc.tool, tc.out, got, tc.want)
		}
	}
}
