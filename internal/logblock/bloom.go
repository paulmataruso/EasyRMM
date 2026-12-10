package logblock

import (
	"hash/fnv"
	"strings"
)

// A block's bloom filter (ADR-0060 amendment, compaction): the lower-cased
// three-byte windows of every string a text search looks in (message, code,
// field values, sensitive values). A needle of three bytes or more is in a
// block only if all of its windows are in the filter, so a search skips a
// block without opening it when one is missing. A filter never says "absent"
// for a block that holds the needle; it says "maybe" for some that do not
// (a few in a hundred at the sizes used), which are opened and found empty as
// before. Needles shorter than three bytes skip nothing.
const (
	// BloomHashes is how many bits each window sets; SQL's
	// easyrmm_bloom_has uses the same number.
	BloomHashes = 3
	bloomMin    = 64
	bloomMax    = 16 << 10
	bitsPer     = 8
)

// windows adds the 64-bit hashes of the three-byte windows of s, lower-cased,
// to set.
func windows(s string, set map[uint64]struct{}) {
	if len(s) < 3 {
		return
	}
	s = strings.ToLower(s)
	h := fnv.New64a()
	for i := 0; i+3 <= len(s); i++ {
		h.Reset()
		_, _ = h.Write([]byte(s[i : i+3]))
		set[h.Sum64()] = struct{}{}
	}
}

// split turns a window's hash into the two numbers every position is made of:
// position i is (a + i*b) mod bits. Both are below 2^31, so that the SQL
// function computes them in bigint without overflow; b is odd.
func split(x uint64) (a, b int64) {
	return int64(x & 0x7fffffff), int64((x>>32)&0x7fffffff) | 1
}

// BuildBloom makes the filter of a block's events. Bit n is bit n%8 of byte
// n/8, which is what PostgreSQL's get_bit(bytea, n) reads.
func BuildBloom(evs []Event) []byte {
	set := make(map[uint64]struct{}, 256)
	for i := range evs {
		e := &evs[i]
		windows(e.Message, set)
		windows(e.ID, set)
		for _, v := range e.Fields {
			windows(v, set)
		}
		for _, v := range e.Sensitive {
			windows(v, set)
		}
	}
	size := max(bloomMin, min(bloomMax, (len(set)*bitsPer+7)/8))
	bits := int64(size * 8)
	out := make([]byte, size)
	for x := range set {
		a, b := split(x)
		for i := range int64(BloomHashes) {
			p := (a + i*b) % bits
			out[p/8] |= 1 << (p % 8)
		}
	}
	return out
}

// Probe is what a search for a needle must find in a block's filter: the pair
// (a, b) of each window of the needle.
type Probe struct{ A, B []int64 }

// NeedleProbe makes the probe of a needle, or false for one too short to
// skip anything.
func NeedleProbe(needle string) (Probe, bool) {
	set := make(map[uint64]struct{}, len(needle))
	windows(needle, set)
	if len(set) == 0 {
		return Probe{}, false
	}
	var p Probe
	for x := range set {
		a, b := split(x)
		p.A, p.B = append(p.A, a), append(p.B, b)
	}
	return p, true
}

// MayContain says whether a block with this filter may hold the probe's
// needle. A block without a filter (nil) may hold anything.
func (p Probe) MayContain(bloom []byte) bool {
	if bloom == nil {
		return true
	}
	bits := int64(len(bloom) * 8)
	for k := range p.A {
		for i := range int64(BloomHashes) {
			pos := (p.A[k] + i*p.B[k]) % bits
			if bloom[pos/8]&(1<<(pos%8)) == 0 {
				return false
			}
		}
	}
	return true
}
