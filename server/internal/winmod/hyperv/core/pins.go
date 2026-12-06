package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":   "562dff64ffc814fc4bdebcfaa490b3eadda153831035bdce5f45687c2484bd16",
	"inventory":     "5792a84c53e652f276a714234bca07b255419252bacac6b1aa931c227c5f5c60",
	"status":        "58d298b1a5dda769026544b92832c0fd04c96fefb43f6b0a79aed98f643a82f6",
	"tasks":         "38466fc7b89879703627f66e70b45a153e4553a97a64d9da57fb4aa44f55103d",
	"tools_install": "658edc8f671f90af9af3fdb1206bb3b88c2a98dcdfbc5eac5ed358a9b34da671",
	"vm_get":        "bfa559a5795c271ec8361f83bcb4e0938739dac4ad53dfaf3fc42791979f1eed",
	"vm_list":       "04bc6bffe4264c82852c6fc3b5ef8f9f944af5418a37c155bd8c35f90a739a1b",
}
