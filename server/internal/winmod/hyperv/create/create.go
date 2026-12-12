// Package create is ADR-0099's create virtual machine work package (WP-C): the VM wizard's one action. P0 made this skeleton so the
// package is registered and its coverage floor exists; the builder fills it.
package create

import "github.com/paulmataruso/easyrmm/server/internal/winmod"

// Actions are the package's catalog entries.
func Actions() []winmod.Action { return nil }
