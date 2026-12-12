package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "d350b5c112f8d8449879ef988f44687f6255fb04c799e7ae49abf4e9a5cb9be0",
	"checkpoint_create": "09d259aa3976d6123d1617a1756c648313e19d8a093243d89c63f232f30075aa",
	"checkpoint_delete": "5ab774ec557544a78783f5fd1009d85ad1a18123175636c80db926afab5b0582",
	"checkpoint_list":   "103508f724a54019c01dcd290d5f2059278a8e0ad588d350ba1323fdae5ffd4e",
	"checkpoint_rename": "fcb68305126966ecdd1553af40c3f8c87275186fc7e0494c94eb83a06916b906",
}
