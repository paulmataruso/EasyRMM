package hyperv

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/guardian"
)

// The lab's thumbprints (HV1 and HV2, W3-6a): public data.
const (
	hv1Sign, hv1Enc = "00D52EE525953A6BFC28830BF9CC8DB789C13F51", "997ECCD7DB61A935978B5797BA84C38EFF8F775A"
	hv2Sign, hv2Enc = "8A185E97DFCE9745935203776332944E5F69776A", "FE4D171E286E4A6503F9F06BD7B015A5607D91C1"
)

func fixture[T any](t *testing.T, name string) *T {
	t.Helper()
	b, err := os.ReadFile("../winmod/hyperv/guardian/testdata/" + name)
	if err != nil {
		t.Fatal(err)
	}
	var v T
	if err := json.Unmarshal(b, &v); err != nil {
		t.Fatal(err)
	}
	return &v
}

func hostWith(local bool, sign, enc string) *guardian.HostGuardians {
	return &guardian.HostGuardians{Available: true, Guardians: []guardian.HostGuardian{{
		Guardian: guardian.Guardian{Name: "UntrustedGuardian", SigningThumbprint: sign, EncryptionThumbprint: enc, SigningKeyHere: local, EncryptionKeyHere: local},
		Local:    local,
	}}}
}

func TestTPMVerdict(t *testing.T) {
	local := fixture[guardian.TPMStatus](t, "vm_tpm_status_local.json")     // the protector names HV1 only
	granted := fixture[guardian.TPMStatus](t, "vm_tpm_status_granted.json") // HV1 owns it, HV2 may open it
	hv2 := hostWith(true, hv2Sign, hv2Enc)
	noTPM := &guardian.TPMStatus{VMID: local.VMID, Generation: 2}
	yes, no := true, false
	guarded := func(url string) *guardian.HostGuardians {
		h := hostWith(false, "AA", "BB")
		h.HGS = &guardian.HGSClient{Mode: "host_guardian_service", Guarded: true, Attestation: "passed", KeyProtectionServerURL: url}
		return h
	}
	replicaOpens := &guardian.TPMStatus{VMID: local.VMID, NeedsProtector: true, Protector: guardian.Protector{Readable: true}, HostCanOpen: &yes}
	replicaShut := &guardian.TPMStatus{VMID: local.VMID, NeedsProtector: true, Protector: guardian.Protector{Readable: true}, HostCanOpen: &no}
	cases := map[string]struct {
		r    TPMReads
		want TPMVerdict
	}{
		"no TPM, no destination read":    {TPMReads{Source: noTPM}, TPMNone},
		"no source read":                 {TPMReads{Destination: hv2}, TPMUnknown},
		"no destination read":            {TPMReads{Source: granted}, TPMUnknown},
		"local only, to HV2":             {TPMReads{Source: local, Destination: hv2}, TPMCannotOpen},
		"granted, to HV2":                {TPMReads{Source: granted, Destination: hv2}, TPMOpens},
		"granted, HV2 without its key":   {TPMReads{Source: granted, Destination: hostWith(false, hv2Sign, hv2Enc)}, TPMCannotOpen},
		"owner's host as destination":    {TPMReads{Source: granted, Destination: hostWith(true, hv1Sign, hv1Enc)}, TPMOpens},
		"one thumbprint only matches":    {TPMReads{Source: granted, Destination: hostWith(true, hv2Sign, hv1Enc)}, TPMCannotOpen},
		"destination has no HGS client":  {TPMReads{Source: granted, Destination: &guardian.HostGuardians{}}, TPMCannotOpen},
		"destination list truncated":     {TPMReads{Source: local, Destination: &guardian.HostGuardians{Available: true, Truncated: true}}, TPMUnknown},
		"protector unreadable":           {TPMReads{Source: &guardian.TPMStatus{NeedsProtector: true}, Destination: hv2}, TPMUnknown},
		"the replica opens it":           {TPMReads{Source: local, DestinationVM: replicaOpens, Destination: hv2}, TPMOpens},
		"the replica does not, whatever": {TPMReads{Source: granted, DestinationVM: replicaShut, Destination: hv2}, TPMCannotOpen},
		"same HGS, both attested":        {TPMReads{Source: local, SourceHost: guarded("https://hgs.contoso.test/KeyProtection"), Destination: guarded("https://HGS.contoso.test/KeyProtection")}, TPMOpens},
		"different HGS":                  {TPMReads{Source: local, SourceHost: guarded("https://a.contoso.test/KeyProtection"), Destination: guarded("https://b.contoso.test/KeyProtection")}, TPMCannotOpen},
		"same HGS, source not attested": {TPMReads{Source: local, SourceHost: func() *guardian.HostGuardians {
			h := guarded("u")
			h.HGS.Attestation = "insecure_host_configuration"
			return h
		}(), Destination: guarded("u")}, TPMCannotOpen},
		"replica read without a protector": {TPMReads{Source: granted, DestinationVM: &guardian.TPMStatus{VMID: local.VMID}, Destination: hv2}, TPMOpens},
		// The unplanned failover (W3-7b): the source is down, so its read is missing; the replica's own read decides alone.
		"source down, replica without a protector": {TPMReads{DestinationVM: &guardian.TPMStatus{VMID: local.VMID}, Destination: hv2}, TPMNone},
		"source down, the replica opens it":        {TPMReads{DestinationVM: replicaOpens, Destination: hv2}, TPMOpens},
		"source down, the replica does not":        {TPMReads{DestinationVM: replicaShut, Destination: hv2}, TPMCannotOpen},
		"source down, replica protector unread":    {TPMReads{DestinationVM: &guardian.TPMStatus{VMID: local.VMID, NeedsProtector: true}, Destination: hv2}, TPMUnknown},
	}
	for name, c := range cases {
		if got := c.r.Verdict(); got != c.want {
			t.Errorf("%s: %s, want %s", name, got, c.want)
		}
	}
}

func TestGuardianName(t *testing.T) {
	op := uuid.MustParse("800da6b7-184c-4ad7-9350-1ef340b22b51")
	for host, want := range map[string]string{
		"HV2":                   "EasyRMM HV2 800da6b7",
		"hv2.contoso.test":      "EasyRMM hv2-contoso-test 800da6b7",
		"..":                    "EasyRMM host 800da6b7",
		"a b*c?[d]":             "EasyRMM a-b-c--d 800da6b7",
		strings.Repeat("x", 80): "EasyRMM " + strings.Repeat("x", 40) + " 800da6b7",
	} {
		if got := guardianName(host, op); got != want {
			t.Errorf("%q: %q, want %q", host, got, want)
		}
	}
}

func TestPublicGuardianMustBeTheHostsLocalOne(t *testing.T) {
	text := []byte(`<?xml version="1.0"?><Metadata xmlns="http://schemas.microsoft.com/kps/2014/07"/>`)
	sum := sha256.Sum256(text)
	good := func() *guardian.PublicGuardian {
		return &guardian.PublicGuardian{Name: "UntrustedGuardian", SigningThumbprint: hv2Sign, EncryptionThumbprint: hv2Enc,
			Metadata: base64.StdEncoding.EncodeToString(text), Length: len(text), SHA256: hex.EncodeToString(sum[:])}
	}
	if err := checkPublicGuardian(good(), hostWith(true, hv2Sign, hv2Enc)); err != nil {
		t.Fatalf("the host's own guardian was refused: %v", err)
	}
	bad := map[string]func(*guardian.PublicGuardian) (*guardian.PublicGuardian, *guardian.HostGuardians){
		"not local there": func(p *guardian.PublicGuardian) (*guardian.PublicGuardian, *guardian.HostGuardians) {
			return p, hostWith(false, hv2Sign, hv2Enc)
		},
		"other guardian": func(p *guardian.PublicGuardian) (*guardian.PublicGuardian, *guardian.HostGuardians) {
			return p, hostWith(true, hv1Sign, hv1Enc)
		},
		"length differs": func(p *guardian.PublicGuardian) (*guardian.PublicGuardian, *guardian.HostGuardians) {
			p.Length++
			return p, hostWith(true, hv2Sign, hv2Enc)
		},
		"hash differs": func(p *guardian.PublicGuardian) (*guardian.PublicGuardian, *guardian.HostGuardians) {
			p.SHA256 = strings.Repeat("0", 64)
			return p, hostWith(true, hv2Sign, hv2Enc)
		},
		"not base64": func(p *guardian.PublicGuardian) (*guardian.PublicGuardian, *guardian.HostGuardians) {
			p.Metadata = "%%"
			return p, hostWith(true, hv2Sign, hv2Enc)
		},
		"too long": func(p *guardian.PublicGuardian) (*guardian.PublicGuardian, *guardian.HostGuardians) {
			p.Metadata = strings.Repeat("A", maxGuardianText+4)
			return p, hostWith(true, hv2Sign, hv2Enc)
		},
		"empty": func(p *guardian.PublicGuardian) (*guardian.PublicGuardian, *guardian.HostGuardians) {
			p.Metadata = ""
			return p, hostWith(true, hv2Sign, hv2Enc)
		},
	}
	for name, f := range bad {
		p, h := f(good())
		err := checkPublicGuardian(p, h)
		var ae *apperr.Error
		if err == nil || !errors.As(err, &ae) || ae.Code != CodeGuardianMismatch {
			t.Errorf("%s: %v", name, err)
		}
	}
}

// Replica's three moves of a VM's copy take the destination check; a cancel and a plain reversal do not.
func TestReplicaTPMCheck(t *testing.T) {
	a, b := uuid.New(), uuid.New()
	cases := []struct {
		action string
		cancel bool
		params map[string]any
		want   *TPMCheck
	}{
		{replicaEnable, false, nil, &TPMCheck{Source: a, Destination: b, VMID: "v", Code: CodeReplicaTPMUnprotected}},
		{replicaPlanned, false, nil, &TPMCheck{Source: a, Destination: b, VMID: "v", Code: CodeTPMDestinationCannotOpen}},
		{replicaPlanned, true, nil, nil},
		{replicaReverse, false, map[string]any{"switchOver": true}, &TPMCheck{Source: b, Destination: a, VMID: "v", Code: CodeTPMDestinationCannotOpen}},
		{replicaReverse, false, map[string]any{"switchOver": false}, nil},
		{replicaRemove, false, nil, nil},
	}
	for _, c := range cases {
		got, ok := replicaTPMCheck(c.action, c.cancel, c.params, a, b, "v")
		if (c.want == nil) == ok || (ok && got != *c.want) {
			t.Errorf("%s cancel %v %v: %+v %v", c.action, c.cancel, c.params, got, ok)
		}
	}
}
