package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export":  "63f0d5f6b06f1ed89da91e35db64086f1594ae538355180ba083048ae3cec7ef",
	"import_check":       "4a16d1f9946dc4f4fde88114b3f000faeea339dbd332d647c24da69464e7b10d",
	"import_share_check": "2a44210f764d9aae52402283bbc26fd88380af1095880c7cd54ecbeaf5d87a2f",
	"iso_attach":         "a803741004624445074d450eb9d3483a2b634f44fb141323ba6ef44cb8e7d0aa",
	"iso_delete":         "3eacad6a7da8c5df9283820cb83e25237b5e401fae8efcd5a121a1c01432cd34",
	"iso_eject":          "6758013e36d718bd122191f0c395d1037ca078d3bb26d681725821f7132c2291",
	"iso_fetch":          "d3c4f0af2e238e688bba4e42ef37ae4cbbddf7964fee16925bd2b86bfa0bcd74",
	"iso_list":           "1616635b1b69f8fb53dae3f7758a5619a26fe62ac890ab389b4caae4a81feb80",
	"vhd_move":           "04eeb90b76c6c927914100c70d4bd9e8ec1524736b0f8cba314e70f4ba798f64",
	"vm_export":          "7382610be1bf7ffe50bf3e1ee2fd4ec651f8b3b017bd8fc735a803d177f2a607",
	"vm_export_share":    "e67dd95cdc78f839d3eb392ddcb2a3fbd062d8d848051688c8360c720efc4fe6",
	"vm_import":          "b5873e11dc48cf7129ed60e76ff9a0fc144536c916875cc4facc302382a4945f",
	"vm_move_storage":    "bf2912859418c23410ba2df52469f489b92e18451e5757983c8ba264738a3b8c",
}
