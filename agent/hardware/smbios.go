package hardware

import (
	"encoding/binary"
	"fmt"
	"strings"

	"github.com/paulmataruso/easyrmm/agent/inventory"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// SMBIOS: the memory modules, the ECC setting of the memory array and the
// motherboard (ADR-0065, slice 2). The table is read as bytes (Linux:
// /sys/firmware/dmi/tables/DMI; Windows: GetSystemFirmwareTable "RSMB") and
// parsed here, in plain Go on every platform. The layout is DMTF DSP0134
// (SMBIOS 3.x): a structure is a 4-byte header (type, length, handle), a
// formatted area of length bytes, then its strings, each ended by a zero
// byte, the list by a second one.

// SMBIOS structure types read here.
const (
	smbiosBoard       = 2
	smbiosMemoryArray = 16
	smbiosMemoryDev   = 17
	smbiosEnd         = 127
)

// smbStruct is one structure of the table.
type smbStruct struct {
	typ  byte
	data []byte // the formatted area, header included
	strs []string
}

// str returns the string the byte at offset i numbers; "" when it is 0,
// absent or out of the table.
func (s smbStruct) str(i int) string {
	if i >= len(s.data) {
		return ""
	}
	n := int(s.data[i])
	if n == 0 || n > len(s.strs) {
		return ""
	}
	return s.strs[n-1]
}

func (s smbStruct) u8(i int) int {
	if i >= len(s.data) {
		return 0
	}
	return int(s.data[i])
}

func (s smbStruct) u16(i int) int {
	if i+2 > len(s.data) {
		return 0
	}
	return int(binary.LittleEndian.Uint16(s.data[i:]))
}

func (s smbStruct) u32(i int) uint32 {
	if i+4 > len(s.data) {
		return 0
	}
	return binary.LittleEndian.Uint32(s.data[i:])
}

// smbStructs splits a table into its structures. A table that is cut short
// or whose structure runs past the end gives the structures before it.
func smbStructs(table []byte) []smbStruct {
	var out []smbStruct
	for len(table) >= 4 {
		typ, n := table[0], int(table[1])
		if n < 4 || n > len(table) {
			break
		}
		rest := table[n:]
		var strs []string
		end := -1
		if len(rest) >= 2 && rest[0] == 0 && rest[1] == 0 {
			end = 2
		} else {
			for i := 0; i < len(rest); {
				j := i
				for j < len(rest) && rest[j] != 0 {
					j++
				}
				if j >= len(rest) {
					break
				}
				strs = append(strs, string(rest[i:j]))
				i = j + 1
				if i < len(rest) && rest[i] == 0 {
					end = i + 1
					break
				}
			}
		}
		if end < 0 {
			break
		}
		out = append(out, smbStruct{typ: typ, data: table[:n], strs: strs})
		table = rest[end:]
		if typ == smbiosEnd {
			break
		}
	}
	return out
}

// memoryTypes names SMBIOS type 17's memory type byte (offset 0x12).
var memoryTypes = map[int]string{
	0x12: "DDR", 0x13: "DDR2", 0x14: "DDR2 FB-DIMM", 0x18: "DDR3", 0x1a: "DDR4", 0x1b: "LPDDR", 0x1c: "LPDDR2",
	0x1d: "LPDDR3", 0x1e: "LPDDR4", 0x1f: "Logical non-volatile device", 0x20: "HBM", 0x21: "HBM2", 0x22: "DDR5",
	0x23: "LPDDR5", 0x24: "HBM3",
}

// formFactors names type 17's form factor byte (offset 0x0E).
var formFactors = map[int]string{
	0x03: "SIMM", 0x04: "SIP", 0x05: "Chip", 0x06: "DIP", 0x07: "ZIP", 0x08: "Proprietary card", 0x09: "DIMM",
	0x0a: "TSOP", 0x0b: "Row of chips", 0x0c: "RIMM", 0x0d: "SODIMM", 0x0e: "SRIMM", 0x0f: "FB-DIMM", 0x10: "Die",
}

// eccTypes names type 16's memory error correction byte (offset 6).
var eccTypes = map[int]string{
	0x03: "none", 0x04: "parity", 0x05: "single-bit ECC", 0x06: "multi-bit ECC", 0x07: "CRC",
}

// cleanSMB makes an SMBIOS string fit to show: printable, trimmed, bounded,
// and empty for the placeholders makers leave.
func cleanSMB(s string) string {
	s = strings.TrimSpace(inventory.Printable([]byte(s)))
	switch strings.ToLower(s) {
	case "none", "unknown", "not specified", "to be filled by o.e.m.", "default string", "n/a", "null", "undefined":
		return ""
	}
	if len(s) > 64 {
		s = s[:64]
	}
	return s
}

// parseSMBIOS reads the memory and board sections from an SMBIOS table.
func parseSMBIOS(table []byte) (*agentproto.MemoryInfo, *agentproto.BoardInfo) {
	structs := smbStructs(table)
	if len(structs) == 0 {
		return nil, nil
	}
	mem := &agentproto.MemoryInfo{Section: agentproto.Section{State: agentproto.FactRead}}
	var board *agentproto.BoardInfo
	for _, s := range structs {
		switch s.typ {
		case smbiosBoard:
			if board == nil {
				board = &agentproto.BoardInfo{
					Section:      agentproto.Section{State: agentproto.FactRead},
					Manufacturer: cleanSMB(s.str(4)), Product: cleanSMB(s.str(5)), Version: cleanSMB(s.str(6)),
				}
			}
		case smbiosMemoryArray:
			// Physical memory arrays that are the system's memory (use 3), not
			// a cache or flash.
			if s.u8(5) == 3 && mem.ECC == "" {
				mem.ECC = eccTypes[s.u8(6)]
			}
		case smbiosMemoryDev:
			mem.Slots++
			size := memorySizeMB(s)
			if size == 0 {
				mem.EmptySlots++
				continue
			}
			if len(mem.Modules) == agentproto.MaxModules {
				continue
			}
			m := agentproto.MemoryModule{
				Slot: cleanSMB(s.str(0x10)), SizeMB: max(size, 0),
				Type: memoryTypes[s.u8(0x12)], FormFactor: formFactors[s.u8(0x0e)],
				Manufacturer: cleanSMB(s.str(0x17)), PartNumber: cleanSMB(s.str(0x1a)),
				SpeedMTs: memorySpeed(s, 0x15, 0x54), ConfiguredSpeedMTs: memorySpeed(s, 0x20, 0x58),
			}
			if m.Slot == "" {
				m.Slot = fmt.Sprintf("slot %d", mem.Slots)
			}
			mem.Modules = append(mem.Modules, m)
		}
	}
	return mem, board
}

// memorySizeMB is a type 17 structure's size in megabytes: 0 for an empty
// slot, -1 when the size is not known, else the size. Bit 15 of the 16-bit
// size says kilobytes; 0x7FFF says the size is in the extended field at 0x1C.
func memorySizeMB(s smbStruct) int64 {
	n := s.u16(0x0c)
	switch {
	case n == 0:
		return 0
	case n == 0xffff:
		return -1
	case n == 0x7fff:
		return int64(s.u32(0x1c) & 0x7fffffff)
	case n&0x8000 != 0:
		return (int64(n&0x7fff) + 1023) / 1024
	}
	return int64(n)
}

// memorySpeed is a speed in MT/s from its 16-bit field, or from the 32-bit
// extended field when the short one is 0xFFFF; 0 when not known.
func memorySpeed(s smbStruct, short, ext int) int {
	n := s.u16(short)
	if n == 0xffff {
		n = int(s.u32(ext))
	}
	return n
}
