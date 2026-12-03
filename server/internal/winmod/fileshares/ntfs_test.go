package fileshares

import "testing"

func TestUnsafeNtfsPath(t *testing.T) {
	for p, want := range map[string]bool{
		`D:\`: true, `D:`: true, `C:\Windows`: true, `c:\windows\system32`: true, `C:\Program Files\App`: true,
		`C:\Program Files (x86)\App`: true, `C:\ProgramData\x`: true, `C:\Users`: true, `C:\Users\`: true,
		`D:\Shares\System Volume Information`: true, `D:\Shares\SYSVOL\x`: true, `D:\EasyRMM Agent`: true,
		`D:\data\easypatch`: true,
		`D:\Shares\Finance`: false, `C:\Users\Public`: false, `E:\Windows Backups`: false, `D:\Windowsold`: false,
		`D:\ProgramDataStore\x`: false,
	} {
		if got := UnsafeNtfsPath(p); got != want {
			t.Errorf("UnsafeNtfsPath(%q) = %v", p, got)
		}
	}
}

const ntfsBase = `"device":"SRV","path":"D:\\Shares\\Finance"`

func TestNtfsGuards(t *testing.T) {
	c := catalog(t)
	cases := []struct{ action, params, want string }{
		{"ntfs_ace_set", `{` + ntfsBase + `,"account":"CORP\\alice","right":"Modify","type":"Allow","appliesTo":"folder_subfolders_files"}`, ""},
		{"ntfs_ace_set", `{` + ntfsBase + `,"account":"Everyone","right":"Read","type":"Allow","appliesTo":"folder_only"}`, ""},
		{"ntfs_ace_set", `{` + ntfsBase + `,"account":"Everyone","right":"Modify","type":"Allow","appliesTo":"folder_only"}`, "weakens_access"},
		{"ntfs_ace_set", `{` + ntfsBase + `,"account":"Authenticated Users","right":"Write","type":"Allow","appliesTo":"folder_only"}`, "weakens_access"},
		{"ntfs_ace_set", `{` + ntfsBase + `,"account":"BUILTIN\\Administrators","right":"Read","type":"Deny","appliesTo":"folder_only"}`, "would_lock_out"},
		{"ntfs_ace_set", `{` + ntfsBase + `,"account":"Everyone","right":"Write","type":"Deny","appliesTo":"folder_only"}`, "would_lock_out"},
		{"ntfs_ace_set", `{` + ntfsBase + `,"account":"CORP\\mallory","right":"Write","type":"Deny","appliesTo":"folder_only"}`, ""},
		{"ntfs_ace_set", `{"device":"SRV","path":"C:\\Windows","account":"CORP\\alice","right":"Read","type":"Allow","appliesTo":"folder_only"}`, "protected_path"},
		{"ntfs_ace_set", `{"device":"SRV","path":"D:\\","account":"CORP\\alice","right":"Read","type":"Allow","appliesTo":"folder_only"}`, "protected_path"},
		{"ntfs_ace_remove", `{` + ntfsBase + `,"account":"CORP\\alice"}`, ""},
		{"ntfs_ace_remove", `{` + ntfsBase + `,"account":"Everyone"}`, ""},
		{"ntfs_ace_remove", `{` + ntfsBase + `,"account":"NT AUTHORITY\\SYSTEM"}`, "would_lock_out"},
		{"ntfs_ace_remove", `{` + ntfsBase + `,"account":"BUILTIN\\Administrators"}`, "would_lock_out"},
		{"ntfs_ace_remove", `{` + ntfsBase + `,"account":"S-1-5-32-544"}`, "would_lock_out"},
		{"ntfs_ace_remove", `{"device":"SRV","path":"D:\\Shares\\SYSVOL","account":"CORP\\alice"}`, "protected_path"},
		{"ntfs_acl_get", `{"path":"D:\\Shares\\Finance"}`, ""},
		{"ntfs_acl_get", `{"path":"C:\\Program Files\\x"}`, "protected_path"},
		{"ntfs_preview", `{"path":"D:\\Shares\\Finance"}`, ""},
		{"ntfs_preview", `{"path":"C:\\ProgramData"}`, "protected_path"},
		{"quota_set", `{` + ntfsBase + `,"sizeMB":1024,"soft":false}`, ""},
		{"quota_set", `{"device":"SRV","path":"C:\\Users","sizeMB":1024}`, "protected_path"},
		{"quota_set", `{` + ntfsBase + `,"template":"100 MB Limit"}`, ""},
		{"quota_set", `{` + ntfsBase + `,"template":"100 MB Limit","sizeMB":5}`, "validation_failed"},
		{"quota_set", `{` + ntfsBase + `}`, "validation_failed"},
		{"quota_set", `{` + ntfsBase + `,"template":"a;b"}`, "validation_failed"},
		{"quota_template_list", `{}`, ""},
		{"quota_remove", `{` + ntfsBase + `}`, ""},
		{"quota_remove", `{"device":"SRV","path":"C:\\Windows\\x"}`, "protected_path"},
	}
	for _, tc := range cases {
		if got := refused(t, c, tc.action, tc.params); got != tc.want {
			t.Errorf("%s %s: refused %q, want %q", tc.action, tc.params, got, tc.want)
		}
	}
}

// An NTFS edit carries no SDDL, owner or inheritance switch, and takes nothing
// but typed values: a value outside the lists is refused before any job exists.
func TestNtfsParamsAreTyped(t *testing.T) {
	c := catalog(t)
	for _, p := range []string{
		`{` + ntfsBase + `,"account":"CORP\\alice","right":"Modify","type":"Allow"}`,
		`{` + ntfsBase + `,"account":"CORP\\alice","right":"TakeOwnership","type":"Allow","appliesTo":"folder_only"}`,
		`{` + ntfsBase + `,"account":"CORP\\alice","right":"Read","type":"Allow","appliesTo":"folder_only","sddl":"D:(A;;FA;;;WD)"}`,
		`{` + ntfsBase + `,"account":"a;b","right":"Read","type":"Allow","appliesTo":"folder_only"}`,
		`{"device":"SRV","path":"..\\x","account":"CORP\\alice","right":"Read","type":"Allow","appliesTo":"folder_only"}`,
	} {
		if got := refused(t, c, "ntfs_ace_set", p); got == "" {
			t.Errorf("accepted %s", p)
		}
	}
}

func TestNtfsAndQuotaResultsDecode(t *testing.T) {
	c := catalog(t)
	for action, line := range map[string]string{
		"ntfs_acl_get":    `{"ok":true,"version":1,"data":{"path":"D:\\Shares\\Finance","share":"Finance","owner":"BUILTIN\\Administrators","inheritanceBlocked":false,"entries":[{"account":"NT AUTHORITY\\SYSTEM","sid":"S-1-5-18","right":"FullControl","type":"Allow","inherited":true,"inheritance":"ContainerInherit, ObjectInherit","propagation":"None"},{"account":"CORP\\ghost","sid":null,"right":"Modify, Synchronize","type":"Allow","inherited":false,"inheritance":"None","propagation":"None"}]},"error":null}`,
		"ntfs_preview":    `{"ok":true,"version":1,"data":{"path":"D:\\Shares\\Finance","items":100000,"atLeast":true},"error":null}`,
		"ntfs_ace_set":    `{"ok":true,"version":1,"data":{"done":true,"previousSddl":"O:BAD:PAI(A;OICI;FA;;;SY)"},"error":null}`,
		"ntfs_ace_remove": `{"ok":false,"version":1,"data":null,"error":{"code":"would_lock_out","message":"x"}}`,
		"quota_list":      `{"ok":true,"version":1,"data":{"quotas":[{"path":"D:\\Shares\\Finance","sizeBytes":1073741824,"usageBytes":536870912,"percentUsed":50,"soft":false,"disabled":false,"template":""}]},"error":null}`,
		"quota_set":       `{"ok":false,"version":1,"data":null,"error":{"code":"module_missing","message":"x"}}`,
	} {
		a, ok := c.Lookup("file_shares." + action)
		if !ok {
			t.Fatalf("no action %s", action)
		}
		if _, err := a.ParseResult("EASYRMM-WINMOD-RESULT-V1 " + line); err != nil {
			t.Errorf("%s: %v", action, err)
		}
	}
}
