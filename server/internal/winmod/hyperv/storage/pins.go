package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "48a58b57aa8ec4be16215fef53753eea2e57b3f150fcc3a96355b8441c41a37f",
	"vhd_convert":    "8100729479d2f1508f56c8fa8d60a6854e8959d5c026b788e969816c22280668",
	"vhd_copy":       "3be37d5a9f8aea3c94c4655320ef121e6a83cbf9aadc9f5e8028c72c76240764",
	"vhd_create":     "f9a393bea79a7e0122fbc4ee7fc412566ce646aaa9f61fd66bedc87f2c59e2ad",
	"vhd_delete":     "ad21a50e7a09a528c4e9ba491e3ca23bdb30716ab65f0759f588d4511838c7e2",
	"vhd_expand":     "d32df1b0e81d4ef612cb6bee0c26443a51c7f553ec4c9c959d5f9a355a12283e",
	"vhd_get":        "6dbaa53731330653f7001f9f3b980ce1120123c705133d7eec54b9cf8134c06d",
	"vhd_list":       "0fd9d19a8e00da65214e6d95991986d2f94271831420e34c258c989b42e422c7",
	"vhd_merge":      "25e52efc59d776e9ba9ce24ffff95a92d1797033483dcee23502a3e96d721afe",
	"vhd_shrink":     "25e76846c8d0f6d63b4303951189fc48f7b2336c2c4ffbfd02e458d284f51aba",
	"vm_disk_attach": "2ba40cbc86b36ce0c57b1a608b68d215939647fd93dc5a8ec9c235d45da785aa",
	"vm_disk_detach": "23ede8a7b34099a5438fa39cd996cc19c0798cc787c57160bf4e7c4a070c10d6",
	"vm_dvd_set":     "4d9c5317aad7684e29153ffdaa3c8a055f3744e17c5322a2063878644516a929",
}
