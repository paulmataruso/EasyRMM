package migrate

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_migrate":         "5bfe25f3bce7781d175fa5f33f8e12e29ffe34e50f9992ebc0aea9805a2e67da",
	"vm_migrate_check":   "32cfbbdc350cdf601c6e6cb0f3816f9051f5a2f46a86f3268f2045c249794404",
	"vm_migrate_receive": "ff1bf08f4393d03faa250685a19584f938bda47e3827f1f7fefcf51901335ff9",
}
