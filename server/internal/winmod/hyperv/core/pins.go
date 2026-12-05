package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":   "5e93b40610fe5ca05ded643d2ba71ac349c3a8b4e99b2f7e1b2c849b48079236",
	"inventory":     "4127aca69e31ca765660c4082a90b2b1060b69d97c8a130d9d841217f91b578e",
	"status":        "e4c1dd7346520b02d9af121735719f2103b91784b12cf52049f9b013ecb2ebcc",
	"tasks":         "265573bdb79f807f05693f97b4ae4c8e2fe01931ddb011e396fb1ec3107667ff",
	"tools_install": "b0d781eaebe872cc8ab6dce28a6a464cbc4e21b40cce4923af30a53b2da5656f",
	"vm_get":        "b61638c12b94777fcb09adb5827b0d39b03527733ec61486df74cea8645db256",
	"vm_list":       "faf969c0571b757d9e5702ecc165a6401f13b626e6d6fdabc243878715bdba67",
}
