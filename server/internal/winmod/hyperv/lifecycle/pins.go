package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "5c5c62336d00307da95bb084f438a57279daba6a29da4cd7ecd01e5e3fb0707c",
	"vm_pause":    "9095b91c49b8cb10181dbedefad295d8684fca3ff18b6827119b1721eeb4dafd",
	"vm_reset":    "e7fab620cc3a370ddebc9d165849ba628a03da3af709e71dad07dae14bb37501",
	"vm_restart":  "60e5c9da7dae860450c8099b8b9dac8d1c6a5ff280a6e84bf9232f4b9c340c99",
	"vm_resume":   "77b9d385332797a74d0d282afcc6ae6b29212e7c9c005f850255e4e4ba6b026b",
	"vm_save":     "fc31591559d32358726cd533446a6bb40f0395b2c9659944b9cd60cbd86443d2",
	"vm_shutdown": "4c19217112d92bd4509b3faa96c4f681dfd3a8326cb2afdd33b14bd17e867d63",
	"vm_start":    "5b55569945e3b37728b3917f4abc766ca99f410ecbd6822da8de093caf4594fb",
	"vm_turn_off": "4238e5aca0746e62d6bc1b8c19a9f52198d66751c025107908f587fa3112a80f",
}
