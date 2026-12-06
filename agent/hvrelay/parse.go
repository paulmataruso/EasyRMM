package hvrelay

import (
	"bytes"
	"encoding/json"
	"errors"
	"net/netip"
	"strings"
)

// The host script's answer, one JSON object. Everything in it is the host's own: Hyper-V's configuration, the host's addresses
// and its neighbour table. Nothing in it comes from a guest.
type rawSnapshot struct {
	VM *struct {
		ID       string `json:"id"`
		Name     string `json:"name"`
		State    string `json:"state"`
		Shielded bool   `json:"shielded"`
		Adapters []struct {
			MAC        string `json:"mac"`
			Switch     string `json:"switch"`
			SwitchType string `json:"switchType"`
		} `json:"adapters"`
	} `json:"vm"`
	Ifs []struct {
		Index  int      `json:"index"`
		Alias  string   `json:"alias"`
		Switch string   `json:"switch"`
		Addrs  []string `json:"addrs"`
	} `json:"ifs"`
	Neighbors []struct {
		Addr    string `json:"addr"`
		MAC     string `json:"mac"`
		IfIndex int    `json:"ifIndex"`
		State   int    `json:"state"`
	} `json:"neighbors"`
}

var errSnapshot = errors.New("the host's answer is not a snapshot")

// ParseSnapshot reads the host script's JSON. An address that does not parse drops its row (so it can never authorise
// anything); the shape itself is strict.
func ParseSnapshot(b []byte) (Snapshot, error) {
	var raw rawSnapshot
	dec := json.NewDecoder(bytes.NewReader(bytes.TrimPrefix(b, []byte("\xef\xbb\xbf"))))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&raw); err != nil || dec.More() {
		return Snapshot{}, errSnapshot
	}
	var s Snapshot
	if raw.VM != nil {
		vm := &VM{ID: raw.VM.ID, Name: raw.VM.Name, State: raw.VM.State, Shielded: raw.VM.Shielded}
		for _, a := range raw.VM.Adapters {
			vm.Adapters = append(vm.Adapters, Adapter{MAC: normMAC(a.MAC), Switch: a.Switch, SwitchType: strings.ToLower(a.SwitchType)})
		}
		s.VM = vm
	}
	for _, i := range raw.Ifs {
		h := HostIf{Index: i.Index, Alias: i.Alias, Switch: i.Switch}
		for _, a := range i.Addrs {
			if p, ok := parsePrefix(a); ok {
				h.Addrs = append(h.Addrs, p)
			}
		}
		s.Ifs = append(s.Ifs, h)
	}
	for _, n := range raw.Neighbors {
		a, err := netip.ParseAddr(n.Addr)
		if err != nil {
			continue
		}
		s.Neighbors = append(s.Neighbors, Neighbor{Addr: a.WithZone(""), MAC: normMAC(n.MAC), IfIndex: n.IfIndex, State: n.State})
	}
	return s, nil
}

// parsePrefix reads "address/length", with or without a zone on the address.
func parsePrefix(s string) (netip.Prefix, bool) {
	addr, bits, ok := strings.Cut(s, "/")
	if !ok {
		return netip.Prefix{}, false
	}
	a, err := netip.ParseAddr(addr)
	if err != nil {
		return netip.Prefix{}, false
	}
	p, err := netip.ParsePrefix(a.WithZone("").String() + "/" + bits)
	if err != nil {
		return netip.Prefix{}, false
	}
	return p, true
}
