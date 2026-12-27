package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export":  "3a5fcca224ca1dc0ff0f9c6fe39944f7b397c665d4a3a7cd4e3e472dff37fbf6",
	"import_check":       "4e4e6334a08d58e4c3c90e88e706112783bbaece9e7a971516c656ba15494d91",
	"import_share_check": "8d83d8ef0e7529a5124c22dcbb0ba9f021f40100077a54e6f4b71d769cea8775",
	"iso_attach":         "22c063a0e29b58de3db6eb007210b0ad9aca894cccb2bebdfa2e6fff80b6d126",
	"iso_delete":         "dbbac5fd52bc8c1b5c20c9339127046226e633dcccea19476e4197a933d30e28",
	"iso_eject":          "6149c330f039faa39da470df3272d3c71a33ea5f8a956b5cee858b9081380643",
	"iso_fetch":          "96575cd14437f54950f0f88102fff1116a66b6169d71135c636b8bcb536dce5f",
	"iso_list":           "5802bfbe53a060d95c8a8149a32ee2bef0e2e8e85fc2d0f666bfcb125a9172aa",
	"vhd_move":           "9654405c31796418fcadaeb76de8b04f31f396a90e61d962fea19af323b0e1e2",
	"vm_export":          "b27ede8633bb9d486c710e521542ce51bd70b5bfb39421d95bb330e88ed20f37",
	"vm_export_share":    "2efc10f550ad300125ac864d9dd058a4b93ee261ad23f1693cedaa68b1f845df",
	"vm_import":          "456ba09e194b5fc1c5f3dc8239072165864ae86838617500f98d24fc78503baa",
	"vm_move_storage":    "a2ce7568e236db4d43bd532a9cf4ff30e1a131bb0af1a85602ddabc9d3f0064d",
}
