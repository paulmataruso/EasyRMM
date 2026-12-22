// Command escrowseal is the sealing half of an agent's escrow, for the
// keystore's browser test (web/e2e-keystore): it reads an escrow key and the
// record's context as JSON on standard input, makes a random password of a
// BitLocker recovery password's shape, seals it as the agent does
// (internal/escrowcrypto) and prints the record. The password never leaves
// this process, so no test log, trace or report can hold it. It is not shipped.
package main

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"math/big"
	"os"

	"github.com/paulmataruso/easyrmm/internal/escrowcrypto"
)

type request struct {
	PublicKey string `json:"publicKey"`
	Org       string `json:"org"`
	Device    string `json:"device"`
	Volume    string `json:"volume"`
	Protector string `json:"protector"`
	OrgKey    string `json:"orgKey"`
}

type record struct {
	Enc         string `json:"enc"`
	Ciphertext  string `json:"ciphertext"`
	Fingerprint string `json:"fingerprint"`
}

func main() {
	if err := run(os.Stdin, os.Stdout); err != nil {
		fmt.Fprintln(os.Stderr, "escrowseal:", err)
		os.Exit(1)
	}
}

func run(in io.Reader, out io.Writer) error {
	var req request
	if err := json.NewDecoder(in).Decode(&req); err != nil {
		return err
	}
	pub, err := base64.StdEncoding.DecodeString(req.PublicKey)
	if err != nil {
		return err
	}
	password, err := randomPassword()
	if err != nil {
		return err
	}
	defer clear(password)
	enc, ct, err := escrowcrypto.Seal(pub, escrowcrypto.Context{
		Org: req.Org, Device: req.Device, Volume: req.Volume, Protector: req.Protector, OrgKey: req.OrgKey,
	}, password)
	if err != nil {
		return err
	}
	fp := escrowcrypto.Fingerprint(req.Protector, password)
	return json.NewEncoder(out).Encode(record{
		Enc:         base64.StdEncoding.EncodeToString(enc),
		Ciphertext:  base64.StdEncoding.EncodeToString(ct),
		Fingerprint: hex.EncodeToString(fp[:]),
	})
}

// randomPassword is eight groups of six digits.
func randomPassword() ([]byte, error) {
	var out []byte
	for i := range 8 {
		n, err := rand.Int(rand.Reader, big.NewInt(1_000_000))
		if err != nil {
			return nil, err
		}
		if i > 0 {
			out = append(out, '-')
		}
		out = fmt.Appendf(out, "%06d", n)
	}
	return out, nil
}
