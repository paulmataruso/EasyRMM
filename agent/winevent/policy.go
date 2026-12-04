package winevent

// policyNames maps the registry values Group Policy writes for a log to the
// names the console shows, in a fixed order. has says whether a value is set.
func policyNames(has func(value string) bool) []string {
	var out []string
	for _, m := range [...]struct{ value, name string }{
		{"MaxSize", "maxSize"},
		{"Retention", "retention"},
		{"AutoBackupLogFiles", "autoBackup"},
	} {
		if has(m.value) {
			out = append(out, m.name)
		}
	}
	return out
}
