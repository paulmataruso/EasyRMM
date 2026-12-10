//go:build !windows

package main

import "github.com/paulmataruso/easyrmm/agent/logcollect"

// grantAppLogs is Windows only: on Linux the agent passes the files.
func (e *env) grantAppLogs(logcollect.Apps) {}
