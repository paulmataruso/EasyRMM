package agentproto

import (
	"net/url"
	"strconv"
)

// The "From EasyRMM" Office source: the server keeps Microsoft's Click-to-Run
// files for one channel build, and the agent fetches them (a signed request,
// like every agent request) into a folder of its own before the Office
// Deployment Tool runs, which then installs from that folder. The files are
// public Microsoft content, so what protects them is the signed manifest in
// the job: the agent checks every file against its size and SHA-256 before it
// uses it, and the Office Deployment Tool checks the hashes inside Microsoft's
// manifests again.

// CapOfficePayload says the agent stages an Office payload named in an Office
// job's argument. The server makes such a job only for an agent that lists it.
const CapOfficePayload = "office.payload.v1"

// MaxOfficePayloadFile is the largest single file of a payload (the
// language-neutral stream is about 3 GB).
const MaxOfficePayloadFile = 8 << 30

// MaxOfficePayloadFiles is the most files one payload names.
const MaxOfficePayloadFiles = 64

// PathOfficePayload is where an agent downloads one file of a payload: the
// payload's id in the path, the file's name and the byte to start at (to resume
// after a break) in the query. The query is part of the signed target.
func PathOfficePayload(id, name string, offset int64) string {
	q := url.Values{"file": {name}, "offset": {strconv.FormatInt(offset, 10)}}
	return "/api/agent/v1/office/payload/" + id + "?" + q.Encode()
}

// OfficePayloadFile is one file of a payload in a job's signed argument.
type OfficePayloadFile struct {
	Name   string `json:"name"`
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
}

// OfficePayload is the payload an Office job names. ID is what the download
// path takes; the agent keeps the files in a folder named after it.
type OfficePayload struct {
	ID    string              `json:"id"`
	Build string              `json:"build"`
	Files []OfficePayloadFile `json:"files"`
}
