// Package storage is ADR-0099's virtual disks work package (WP-ST): the disk files and a VM's drives. P0 made this skeleton so the
// package is registered and its coverage floor exists; the builder fills it.
package storage

import "github.com/paulmataruso/easyrmm/server/internal/winmod"

// Actions are the package's catalog entries.
func Actions() []winmod.Action { return nil }
