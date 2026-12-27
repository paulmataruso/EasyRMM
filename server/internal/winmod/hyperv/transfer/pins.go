package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export":  "779db1a384a2048fbcf7d2fcd457b0dca2f953f17c8557da5b3ddfb109ec67e7",
	"import_check":       "269d084f31af104f1027ad0caec8d8eb427c0e0ee3ded0da41fe948f8fa18841",
	"import_share_check": "e4357c8237ce44be4c5f854b178caa09648c322de21c90f110623045068ad675",
	"iso_attach":         "848a87d77ef091ea5d4b5fb7abe2b9d649e66757e53880ba517e31a6c16d65cf",
	"iso_delete":         "9ccdc9a863d782ef1ae42856eee359fb4fb276730f5b1cb4dca8edda0ae87dd9",
	"iso_eject":          "3f4c2c092dc6d31b8822411ba4c3dbc161c40fcee6c9ec80748976f6164995fb",
	"iso_fetch":          "905ce415fdc6d7417c06089ec2d7d3c2df8d6a31bde6f6f68ce830fd5b153e44",
	"iso_list":           "3824873a1dd96ac248b7586fa5a0be7ccacb3281dd6ed16f8def9d3f4966a6d9",
	"vhd_move":           "415ad1d7a1a743e17cb106a2bd3fb4c067edb9cb1d5cb1fa0091649bd08fb844",
	"vm_export":          "a8d8b0818c6447ef5b54997aab47f29a614dda630d573769c8654a2cc7b17fd2",
	"vm_export_share":    "3429eef998d0b2efbec1d084b5d275d6c56c5073d1c9b7dbdc72ba3968c31729",
	"vm_import":          "e8d5a46b1b6275706759f1595a91fb187ac9685473adf0bafab76a1f8f2f31c1",
	"vm_move_storage":    "ed8ffe5de05ee29184191ebafa89da0b872937f61d93e76c46110146ff86e799",
}
