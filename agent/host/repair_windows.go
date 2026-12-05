package host

// UsrLocalBin does not exist on Windows.
const UsrLocalBin = ""

// RepairSharedFolder does nothing on Windows.
func RepairSharedFolder(string, string) (bool, error) { return false, nil }
