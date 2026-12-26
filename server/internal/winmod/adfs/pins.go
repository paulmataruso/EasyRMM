package adfs

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"events": "036aa55df59899fea54de4b294173a29e7e74d9fd25472de8c58233984378860",
	"status": "eaec2774f94b8e757b430eaf78f89f3e138e5be1be80c31be48a3445c3b18fe9",
	"trusts": "8dce8821371acfab7dc91fbfa5156f41b98096326e75e91c3d50e13b131f0255",
}
