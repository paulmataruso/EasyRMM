package hardware

import (
	"errors"
	"fmt"
	"math"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// In-band IPMI (ADR-0065, slice 8): the computer's own management
// controller (BMC), asked through the operating system's IPMI driver
// (Linux's ipmi_devintf, /dev/ipmi0), with no password and no network.
// Only reads are sent: Get Device ID, the sensor data record repository and
// Get Sensor Reading. The layouts are the IPMI v2.0 specification's
// (section 33.9 for the Device ID, 37 for the SDR formats, 35.14 for the
// reading). The transport is an interface so that the protocol is tested
// without a controller; the Linux device is ipmi_linux.go.

// ipmiConn sends one request to the controller and returns the response's
// data without its completion code; a non-zero completion code is an
// *ipmiError.
type ipmiConn interface {
	do(netfn, cmd byte, data []byte) ([]byte, error)
	close()
}

// ipmiError is a completion code other than 0.
type ipmiError struct{ code byte }

func (e *ipmiError) Error() string { return fmt.Sprintf("IPMI completion code 0x%02x", e.code) }

// Network functions (requests) and commands used.
const (
	netfnApp     = 0x06
	netfnSensor  = 0x04
	netfnStorage = 0x0a

	cmdGetDeviceID    = 0x01
	cmdGetSensorRead  = 0x2d
	cmdReserveSDR     = 0x22
	cmdGetSDR         = 0x23
	ccReservationLost = 0xc5

	sdrFull    = 0x01
	sdrCompact = 0x02

	sensorTemperature = 0x01
	sensorFan         = 0x04
	sensorPowerSupply = 0x08

	maxSDRRecords = 2048
	sdrChunk      = 16
)

// ipmiVendors names the IANA enterprise numbers of the controllers' makers
// EasyRMM knows by heart.
var ipmiVendors = map[uint32]string{2: "IBM", 11: "Hewlett-Packard", 343: "Intel", 674: "Dell", 10876: "Supermicro", 19046: "Lenovo"}

// ipmiResult is what the controller gave.
type ipmiResult struct {
	controller *agentproto.ControllerReport
	sensors    []agentproto.Sensor
	supplies   []agentproto.PowerSupply
}

// readIPMI asks the controller who it is, then walks its sensor repository.
// deadline bounds the walk.
func readIPMI(c ipmiConn, deadline time.Time) (ipmiResult, error) {
	var res ipmiResult
	id, err := c.do(netfnApp, cmdGetDeviceID, nil)
	if err != nil {
		return res, err
	}
	if len(id) < 11 {
		return res, errors.New("IPMI: the Device ID answer is too short")
	}
	ctl := &agentproto.ControllerReport{Section: agentproto.Section{State: agentproto.FactRead}, IPMI: true,
		Firmware: fmt.Sprintf("%d.%02x", id[2]&0x7f, id[3])}
	ctl.Vendor = ipmiVendors[uint32(id[6])|uint32(id[7])<<8|uint32(id[8])<<16]
	res.controller = ctl
	// Bit 1 of the additional device support byte: it holds a sensor data
	// record repository of its own. Without it, no sensors are read here.
	if id[5]&(1<<1) == 0 {
		return res, nil
	}
	records, err := readSDRs(c, deadline)
	if err != nil {
		return res, fmt.Errorf("reading the sensor records: %w", err)
	}
	for _, rec := range records {
		if len(res.sensors)+len(res.supplies) >= agentproto.MaxSensors+agentproto.MaxSupplies {
			break
		}
		s, ok := parseSensorRecord(rec)
		if !ok {
			continue
		}
		switch s.typ {
		case sensorTemperature, sensorFan:
			if sn, ok := ipmiSensor(c, s); ok {
				res.sensors = append(res.sensors, sn)
			}
		case sensorPowerSupply:
			if len(res.supplies) < agentproto.MaxSupplies {
				if p, ok := ipmiSupply(c, s); ok {
					res.supplies = append(res.supplies, p)
				}
			}
		}
	}
	return res, nil
}

// readSDRs reads every record of the controller's sensor data record
// repository: each is read in chunks under a reservation, which is made
// again where the controller says it was lost.
func readSDRs(c ipmiConn, deadline time.Time) ([][]byte, error) {
	var out [][]byte
	reserve := func() (byte, byte, error) {
		r, err := c.do(netfnStorage, cmdReserveSDR, nil)
		if err != nil {
			return 0, 0, err
		}
		if len(r) < 2 {
			return 0, 0, errors.New("short reservation")
		}
		return r[0], r[1], nil
	}
	lo, hi, err := reserve()
	if err != nil {
		return nil, err
	}
	id := uint16(0)
	for n := 0; n < maxSDRRecords && id != 0xffff; n++ {
		if time.Now().After(deadline) {
			return out, errors.New("it took too long")
		}
		var rec []byte
		var next uint16
		want := 5 // the header first, which says the record's length
		for len(rec) < want {
			count := byte(sdrChunk)
			if len(rec) == 0 {
				count = 5
			} else if left := want - len(rec); left < sdrChunk {
				count = byte(left) //nolint:gosec // left is under sdrChunk, 16
			}
			var resp []byte
			for try := 0; ; try++ {
				resp, err = c.do(netfnStorage, cmdGetSDR, []byte{lo, hi, byte(id), byte(id >> 8), byte(len(rec)), count}) //nolint:gosec // the id's two bytes, and a record shorter than 256
				var ie *ipmiError
				if errors.As(err, &ie) && ie.code == ccReservationLost && try < 2 {
					if lo, hi, err = reserve(); err != nil {
						return out, err
					}
					continue
				}
				break
			}
			if err != nil {
				return out, err
			}
			if len(resp) < 3 {
				return out, errors.New("short record")
			}
			next = uint16(resp[0]) | uint16(resp[1])<<8
			rec = append(rec, resp[2:]...)
			if len(rec) >= 5 {
				want = 5 + int(rec[4])
			}
		}
		out = append(out, rec[:want])
		id = next
	}
	return out, nil
}

// sdr is the part of a full or compact sensor record that is used.
type sdr struct {
	full   bool
	number byte
	typ    byte
	// reading is the event/reading type code: 1 for a threshold sensor.
	reading byte
	name    string
	// The conversion of a full record's raw reading (linear sensors).
	signed         int // 0 unsigned, 1 one's complement, 2 two's complement
	m, b           int
	bExp, rExp     int
	linear         bool
	unit           byte
	uc, unc        byte // upper critical and non-critical thresholds: raw
	threshReadable bool // the record says thresholds can be read
}

// signExtend turns the low bits of v, width bits wide, into a signed number.
func signExtend(v, bits int) int {
	if v&(1<<(bits-1)) != 0 {
		return v - 1<<bits
	}
	return v
}

// parseSensorRecord reads a full (1) or compact (2) sensor record. Record
// layout, byte offsets from the start of the record including its 5-byte
// header: 7 sensor number, 12 sensor type, 13 event/reading type; full: 20
// units 1, 21 units 2 (base unit), 23 linearization, 24 to 29 the
// conversion, 37 and 38 the upper critical and non-critical thresholds, 47 name length, 48 name;
// compact: 31 name length, 32 name.
func parseSensorRecord(rec []byte) (sdr, bool) {
	if len(rec) < 6 {
		return sdr{}, false
	}
	var s sdr
	switch rec[3] {
	case sdrFull:
		if len(rec) < 48 {
			return sdr{}, false
		}
		s.full = true
		s.signed = int(rec[20] >> 6)
		s.unit = rec[21]
		s.linear = rec[23]&0x7f == 0
		s.m = signExtend(int(rec[24])|int(rec[25]>>6)<<8, 10)
		s.b = signExtend(int(rec[26])|int(rec[27]>>6)<<8, 10)
		s.rExp = signExtend(int(rec[29]>>4), 4)
		s.bExp = signExtend(int(rec[29]&0x0f), 4)
		s.uc, s.unc = rec[37], rec[38]
		s.threshReadable = rec[11]>>2&3 != 0 // sensor capabilities: thresholds readable, settable or fixed
		s.name = sdrName(rec, 47)
	case sdrCompact:
		if len(rec) < 32 {
			return sdr{}, false
		}
		s.name = sdrName(rec, 31)
	default:
		return sdr{}, false
	}
	s.number, s.typ, s.reading = rec[7], rec[12], rec[13]
	return s, true
}

// sdrName reads the ID string whose type/length byte is at off: 8-bit ASCII
// (type 3), the only form EasyRMM keeps.
func sdrName(rec []byte, off int) string {
	if off >= len(rec) {
		return ""
	}
	n := int(rec[off] & 0x1f)
	if rec[off]>>6 != 3 || off+1+n > len(rec) {
		return ""
	}
	return cleanSMB(string(rec[off+1 : off+1+n]))
}

// convert applies a full record's conversion to a raw value: y = (M x + B
// 10^Bexp) 10^Rexp. Only linear sensors are converted.
func (s sdr) convert(raw byte) (float64, bool) {
	if !s.linear {
		return 0, false
	}
	x := float64(raw)
	switch s.signed {
	case 1: // one's complement
		if raw&0x80 != 0 {
			x = -float64(^raw)
		}
	case 2: // two's complement
		x = float64(int8(raw)) //nolint:gosec // two's complement is what the byte is
	case 3: // no analog reading
		return 0, false
	}
	return (float64(s.m)*x + float64(s.b)*math.Pow10(s.bExp)) * math.Pow10(s.rExp), true
}

// sensorReading asks for a sensor's reading: the raw value, the flags and
// the two state bytes. ok is false where the sensor has no reading now
// (scanning off, or the reading unavailable).
func sensorReading(c ipmiConn, number byte) (raw byte, state [2]byte, ok bool) {
	r, err := c.do(netfnSensor, cmdGetSensorRead, []byte{number})
	if err != nil || len(r) < 3 {
		return 0, state, false
	}
	// Flags: bit 7 events disabled, 6 scanning disabled, 5 reading unavailable.
	if r[1]&(1<<6) != 0 || r[1]&(1<<5) != 0 {
		return 0, state, false
	}
	state[0] = r[2]
	if len(r) > 3 {
		state[1] = r[3]
	}
	return r[0], state, true
}

// ipmiSensor reads a temperature or fan sensor of a full record. Its
// thresholds are the controller's own.
func ipmiSensor(c ipmiConn, s sdr) (agentproto.Sensor, bool) {
	if !s.full || s.reading != 0x01 {
		return agentproto.Sensor{}, false // a compact or discrete sensor has no number to show
	}
	kind, unit := agentproto.SensorTemperature, byte(1) // degrees C
	if s.typ == sensorFan {
		kind, unit = agentproto.SensorFan, 18 // RPM
	}
	if s.unit != unit || s.name == "" {
		return agentproto.Sensor{}, false
	}
	raw, state, ok := sensorReading(c, s.number)
	sn := agentproto.Sensor{Kind: kind, Chip: "ipmi", Name: s.name}
	v, conv := s.convert(raw)
	if !ok || !conv {
		sn.Value = agentproto.NotRead(agentproto.FactUnknown, agentproto.ReasonNotValid)
		return sn, true
	}
	sn.Value = agentproto.Read(int64(math.Round(v)))
	if kind == agentproto.SensorTemperature {
		if hv, ok := s.convert(s.unc); ok && s.threshReadable {
			sn.High = agentproto.Read(int64(math.Round(hv)))
		}
		if cv, ok := s.convert(s.uc); ok && s.threshReadable {
			sn.Critical = agentproto.Read(int64(math.Round(cv)))
		}
	}
	// Threshold status bits: 0 to 2 lower non-critical, critical,
	// non-recoverable. A fan below its critical limit is a fault.
	if kind == agentproto.SensorFan && state[0]&0x06 != 0 {
		sn.Fault = true
	}
	return sn, true
}

// ipmiSupply reads a power supply sensor (type 0x08), whose reading is a set
// of state bits: 0 presence detected, 1 failure detected, 2 predictive
// failure, 3 input lost, 4 input lost or out of range, 5 input out of range
// but present, 6 configuration error.
func ipmiSupply(c ipmiConn, s sdr) (agentproto.PowerSupply, bool) {
	if s.name == "" || s.reading != 0x6f {
		return agentproto.PowerSupply{}, false
	}
	_, st, ok := sensorReading(c, s.number)
	p := agentproto.PowerSupply{Name: s.name, Source: agentproto.SourceIPMI, Status: agentproto.SupplyUnknown}
	if !ok {
		return p, true
	}
	bits := uint16(st[0]) | uint16(st[1])<<8
	var what []string
	flag := func(bit uint, text string) bool {
		if bits&(1<<bit) != 0 {
			what = append(what, text)
			return true
		}
		return false
	}
	failed := flag(1, "failure detected")
	lost := flag(3, "input lost")
	lost = flag(4, "input lost or out of range") || lost
	pred := flag(2, "predictive failure")
	pred = flag(5, "input out of range") || pred
	pred = flag(6, "configuration error") || pred
	switch {
	case failed || lost:
		p.Status = agentproto.SupplyCritical
	case pred:
		p.Status = agentproto.SupplyNonCrit
	case bits&1 != 0:
		p.Status = agentproto.SupplyOK
	default:
		p.Status = agentproto.SupplyNotPresent
	}
	for i, w := range what {
		if i > 0 {
			p.Detail += ", "
		}
		p.Detail += w
	}
	if lost {
		p.Unplugged = true
	}
	return p, true
}
