package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":           "2865232eabf41254a8fb2206dd1bcebf8ca6a7959848bba44085462a3db85dd2",
	"host_enhanced_session": "b9d9374ebb8e141c6691b49f25ce3ed881647354e50271c119ac8d2495d0ee9d",
	"inventory":             "492048cb5d99c276f154a942416a1fbf9bb1b5835abdd6f4d193e4a3db9c3532",
	"status":                "bb9c093b803e0c8978924d19790623b660fa0075456920f6cb45bf2ed80d33c4",
	"tasks":                 "6c26db220eb76bfa88d19917cc273dc8943dab4a4db42c4779a6740fe9935504",
	"tools_install":         "479aba3a48c563ed18866eeeb8d726e9af20d6ff27174f88ed5088661ccd838c",
	"vm_get":                "d51fdeb9a96d48db68b2a6c0e3f403dbbc9edf661901473f2618caebc8242b0e",
	"vm_list":               "858d9ea872eb86b1aa507a79652d32e0d71ec66be924a35d6224959288c7c106",
}
