package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "73c64a20aec4df8c46459bf9b91708b045ceb4f8124d012a03c43e7cfb673700",
	"job_cancel":       "6efe9c0c8f3a3fafe99d6a53d48917e79da6d88b52e7a225d9e4914661575939",
	"leftovers_delete": "a9c3f9d0ec93a24fe9fd9973eef99c130884fb2ea33dcd37d3c37afd853abcdc",
	"leftovers_list":   "7072831a4290be63dd0894117c241d0b35f40e993507818bc2d7aeba06ae0880",
	"op_close":         "3ec22eca55b431ed965eea5661076bbd0d5f0b4a454f4bc0d01f9959182ca592",
	"op_pair_end":      "49fa221910bae626d18c517488128fb7e2d48ded9bb618095a68a8f1b4b28632",
	"op_resume":        "2d3af8b2ea8d06448699e95075b2415ec5ea93e870a625dc5126a93abd8b0b95",
	"op_rollback":      "4ee9765f2be2e9ace7e560ce3f9c61d70476ec93c82e3fd31f4c7bd498980099",
	"op_status":        "cddf0f08dda636e8a758a962676476a6b1d1adab76bc1c056803a28728379cc1",
	"runner_repair":    "43dc7fe7e6b0efeee705314a2e66abdc9095c4d458468b2aebd31373aa0ecf38",
}
