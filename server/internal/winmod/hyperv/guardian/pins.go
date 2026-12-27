package guardian

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"guardian_export_public": "b69438c3c9dc16c5448ac800961425142c1de647efe6fdffc018341006b5d307",
	"guardian_import":        "591b54d2ddfa1a54f31f270655dcd45c5b09385a8dd0d0dfe1af10f8c4ab9f7e",
	"guardian_receive":       "8a3058eb921513f9bd8b75ca7e99bfdeddf5085c7f23a84462d5fe0280130705",
	"guardian_remove":        "ea86878b23eae2ab0599e94c92c0df2e592e55197b2780ebdfe393ab2691990b",
	"guardian_send":          "02a79cc4ed26046a4a9606ebac51b182218007658d14ceee6a0014f5617038f4",
	"host_guardians":         "fec57d7ed8391125c223fecf3332c6f6c873b71d8cf8dbeb5babfdf49efe4be0",
	"vm_tpm_grant_host":      "f0d59e52385377ccf9dc6ade8138c280790e210862fe971fa609028d569c8ef5",
	"vm_tpm_status":          "549ee6fa6aa4274f8d4ce1057317ad3155171836b4ad5dee53c8558ec04c49e7",
}
