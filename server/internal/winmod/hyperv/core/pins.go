package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":           "3e269ac6811fe027cc7c31c606c8110aec84f4cd76feadd16cf31ee88d2ce726",
	"host_enhanced_session": "5cbb0594475aa9666492af7de3150e15a8bba2457d81e9c2842122d831898afb",
	"inventory":             "6e579867fc2423a0d31971daf725e945951749bd1891183720bbc2123fba40b0",
	"status":                "a5d9744623035fa2f93ffd5693d58aa6d996f6faf3d428319be9333d126cdadf",
	"tasks":                 "0789827e219c2b712ff414798498c24877b7a51aa01caafeaca33be19febded8",
	"tools_install":         "fd98143394e981714cf78cdac7faa2346236a2f0792ab64164b53fa4bf12027c",
	"vm_get":                "262cc178d7d1aaf135b8a7dc19f0da51fd6c0d1ab11f126dc00e01b970c2c338",
	"vm_list":               "fdbf3a94d83fb59578259e14311d15096a5a921215bcf1bcba2ccfd9696688a8",
}
