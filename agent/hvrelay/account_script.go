package hvrelay

import _ "embed"

// accountScript is the one script that makes, removes and sweeps the temporary console accounts (account.ps1). It is fixed text:
// nothing from a job is ever put into it, and every value reaches it on standard input.
//
//go:embed account.ps1
var accountScript string
