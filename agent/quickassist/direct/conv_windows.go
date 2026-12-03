//go:build windows

package direct

import (
	"math"
	"unsafe"
)

// Checked conversions for the Windows API boundary: every value that goes in
// or out of a call is brought into the range of its target type here, so no
// conversion can silently wrap.

// u32 is a size or a count for a structure field that is 32 bits wide.
func u32(v int64) uint32 {
	if v < 0 {
		return 0
	}
	if v > math.MaxUint32 {
		return math.MaxUint32
	}
	return uint32(v)
}

// i32 is a coordinate for a structure field that is 32 bits wide.
func i32(v int) int32 {
	if v < math.MinInt32 {
		return math.MinInt32
	}
	if v > math.MaxInt32 {
		return math.MaxInt32
	}
	return int32(v)
}

// lowWord32 is the 32 bits a Windows call returns in a register (an HRESULT
// or a signed result); the upper half of a 64-bit register carries nothing.
func lowWord32(r uintptr) uint32 {
	return uint32(uint64(r) & math.MaxUint32)
}

// signed32 reads those 32 bits as a signed number.
func signed32(r uintptr) int32 {
	v := int64(lowWord32(r))
	if v >= 1<<31 {
		v -= 1 << 32
	}
	return i32(int(v))
}

// ptr is the address a Windows call returned in a register, as a pointer; it
// is for memory the system owns, such as a locked global block.
func ptr(p uintptr) unsafe.Pointer { return *(*unsafe.Pointer)(unsafe.Pointer(&p)) }

// utf16Unit is a character that fits one UTF-16 unit.
func utf16Unit(r rune) (uint16, bool) {
	if r < 0 || r > 0xffff {
		return 0, false
	}
	return uint16(r), true
}

// wheelData is a wheel step as the DWORD field SendInput takes: a signed
// amount in two's complement.
func wheelData(delta int) uint32 {
	d := int64(i32(delta))
	if d < 0 {
		d += 1 << 32
	}
	return u32(d)
}
