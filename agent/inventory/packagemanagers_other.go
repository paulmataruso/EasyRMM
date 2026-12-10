//go:build !windows

package inventory

import "github.com/paulmataruso/easyrmm/internal/agentproto"

// packageManagers is Windows' alone: winget and Chocolatey (ADR-0107).
func (c Collector) packageManagers() *agentproto.PackageManagers { return nil }
