package create

// Started is what vm_create answers: the operation the runner took, in the shape every operation-starting action answers (contract
// section 7.1). The virtual machine does not exist yet; Tasks follows the operation, and its record names the machine once it is made.
type Started struct {
	OpID           string  `json:"opId"`
	JobID          *string `json:"jobId"`
	State          string  `json:"state"`
	Revision       int     `json:"revision"`
	Epoch          int     `json:"epoch"`
	AlreadyStarted bool    `json:"alreadyStarted"`
}
