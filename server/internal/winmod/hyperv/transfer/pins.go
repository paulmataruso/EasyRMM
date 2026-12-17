package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export": "fab30fd49e68172e67b08057ca913f6facf52aed79dc5de6687e1dabc5331fad",
	"import_check":      "df3968a9efe35fd0995fc426fd2fe8d22f25d53c9bf1f10d8f0087b9849cee03",
	"iso_attach":        "19329616c8b54afd5ea9230c5f90672dbae57dfac9570bf0103b71c454bc4695",
	"iso_delete":        "d61b4edcdc0e430dc4141a0e45f036af3372da052eef3156ca6e38fb2b4839df",
	"iso_eject":         "63a27785124ba026d3bb1bbe763d96a138127a6f8bf9d59ddcdb507f5e46d2ba",
	"iso_fetch":         "495e988f3ca5662d18db5c3ab08676b1b78dde5ceda59575c163aa7b29d82b63",
	"iso_list":          "73c9f0c7498f223e8d01dae00d9375a5fecc972ef14c3c906c79f80d4fdab67b",
	"vm_export":         "cc975bda014ff6e335725a8b03d4faabca795189c9cd3115ffa13ab12498a0ec",
	"vm_import":         "cb8f33dd1372991afbcab9be1b0baba90ec7ec8b743b01b897820c31c22a1711",
	"vm_move_storage":   "ff0a7c16bb39fa767a60701f797b74fb09ab18d06bfe8a0c17b90c11772627da",
}
