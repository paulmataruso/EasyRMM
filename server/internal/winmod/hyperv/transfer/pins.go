package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export":  "d63e4bdcc798385465e46ce84c0c7c50e81f1b8884450f5d1d953f4b9166af90",
	"import_check":       "7377aa5cb57ce70321f8ef6baa0148854743658ca081fd87920043f5605aab9d",
	"import_share_check": "8bcdf62f83614529f2f7c3e2f5404c7bac2761f1467d9ecf972fbc8bb6aec807",
	"iso_attach":         "454e314fc09c7ae8dc4166d084617b91c0bac5d0ff41ba4d89a1a686a5ce0ed2",
	"iso_delete":         "91de0342043572a830100c3f65c77e69bfa3d5d515632b2ce4074ec329be71c7",
	"iso_eject":          "cc05a1a08c96a09d30725786f8edf6f756bd8de5202dd5d99b204d5cbc003cd9",
	"iso_fetch":          "3ceac8337a30ddefb828fc7428c475a6087540f3ec4e09bf67b2aeb860356080",
	"iso_list":           "4adb0635a205c234c907662172e0d94862039bf11b4db06add50d2aaa5d56963",
	"vhd_move":           "f168ab40ea55a75471eaca077b93b9614496eced9d5de66ba3678e7aabf8d73a",
	"vm_export":          "f79d15bca867c4d39db61c1cbd48052db0638bafc7285a395fc35987ce294ed5",
	"vm_export_share":    "f1e9e38c3a542250be8013ddaf311465df5df40cf532ec1ffb777d4fdc3b2105",
	"vm_import":          "148a542e22c68d57f974bd005c970f343b803abf8a70b63c0116a6946ed78842",
	"vm_move_storage":    "ff81b69a98ab88cfe547407d54c1cc0e2e35bf28e2b1d189df24b1b6aad2beb8",
}
