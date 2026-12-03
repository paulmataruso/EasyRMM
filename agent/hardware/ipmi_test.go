package hardware

import (
	"errors"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// fakeBMC is a controller with a sensor repository and sensor readings. It
// answers the commands the agent sends and records them, so that a test can
// check that nothing but reads was asked.
type fakeBMC struct {
	deviceID []byte
	records  [][]byte
	// readings by sensor number: the response's data after the completion
	// code.
	readings map[byte][]byte
	sent     []byte // netfn<<8 | cmd of each request
	// lostOnce makes the first Get SDR answer that the reservation was lost.
	lostOnce bool
	failSDR  bool
}

func (f *fakeBMC) close() {}

func (f *fakeBMC) do(netfn, cmd byte, data []byte) ([]byte, error) {
	f.sent = append(f.sent, netfn, cmd)
	switch {
	case netfn == netfnApp && cmd == cmdGetDeviceID:
		if f.deviceID == nil {
			return nil, &ipmiError{code: 0xc1}
		}
		return f.deviceID, nil
	case netfn == netfnStorage && cmd == cmdReserveSDR:
		return []byte{1, 0}, nil
	case netfn == netfnStorage && cmd == cmdGetSDR:
		if f.failSDR {
			return nil, &ipmiError{code: 0xcb}
		}
		if f.lostOnce {
			f.lostOnce = false
			return nil, &ipmiError{code: ccReservationLost}
		}
		id := int(data[2]) | int(data[3])<<8
		off, n := int(data[4]), int(data[5])
		if id >= len(f.records) {
			return nil, &ipmiError{code: 0xcb}
		}
		next := id + 1
		nextID := uint16(next)
		if next >= len(f.records) {
			nextID = 0xffff
		}
		rec := f.records[id]
		end := min(off+n, len(rec))
		return append([]byte{byte(nextID), byte(nextID >> 8)}, rec[off:end]...), nil
	case netfn == netfnSensor && cmd == cmdGetSensorRead:
		r, ok := f.readings[data[0]]
		if !ok {
			return nil, &ipmiError{code: 0xcb}
		}
		return r, nil
	}
	return nil, &ipmiError{code: 0xc1}
}

// fullRecord is a full sensor record (type 1) for a linear sensor with M=1,
// B=0, R=0 (so the reading is the raw byte), upper non-critical and
// critical thresholds, an 8-bit ASCII name.
func fullRecord(id uint16, number, typ, readingType, unit byte, uc, unc byte, name string) []byte {
	r := make([]byte, 48+len(name))
	r[0], r[1] = byte(id), byte(id>>8)
	r[2], r[3], r[4] = 0x51, sdrFull, byte(len(r)-5)
	r[7], r[12], r[13] = number, typ, readingType
	r[11] = 1 << 2 // thresholds readable
	r[20] = 0      // unsigned
	r[21] = unit
	r[24] = 1 // M
	r[37], r[38] = uc, unc
	r[47] = 0xc0 | byte(len(name))
	copy(r[48:], name)
	return r
}

// compactRecord is a compact sensor record (type 2).
func compactRecord(id uint16, number, typ, readingType byte, name string) []byte {
	r := make([]byte, 32+len(name))
	r[0], r[1] = byte(id), byte(id>>8)
	r[2], r[3], r[4] = 0x51, sdrCompact, byte(len(r)-5)
	r[7], r[12], r[13] = number, typ, readingType
	r[31] = 0xc0 | byte(len(name))
	copy(r[32:], name)
	return r
}

// deviceID is a Get Device ID answer: Dell (674), firmware 2.10, with an SDR
// repository.
var deviceID = []byte{0x20, 0x01, 0x02, 0x10, 0x02, 0x02 | 0x01, 0xa2, 0x02, 0x00, 0x01, 0x00, 0, 0, 0, 0, 0}

func newBMC() *fakeBMC {
	return &fakeBMC{
		deviceID: deviceID,
		records: [][]byte{
			fullRecord(0, 1, sensorTemperature, 0x01, 1, 90, 80, "Inlet Temp"),
			fullRecord(1, 2, sensorFan, 0x01, 18, 0, 0, "Fan1"),
			compactRecord(2, 3, sensorPowerSupply, 0x6f, "PS1 Status"),
			compactRecord(3, 4, sensorPowerSupply, 0x6f, "PS2 Status"),
			compactRecord(4, 5, sensorPowerSupply, 0x6f, "PS3 Status"),
			// A voltage sensor is not read.
			fullRecord(5, 6, 0x02, 0x01, 4, 0, 0, "3.3V"),
			// A temperature the controller cannot read now.
			fullRecord(6, 7, sensorTemperature, 0x01, 1, 90, 80, "Exhaust Temp"),
		},
		readings: map[byte][]byte{
			1: {37, 0, 0, 0},
			2: {120, 0, 0x02, 0}, // lower critical status bit: a fan fault
			3: {0, 0, 0x01, 0},   // present
			4: {0, 0, 0x01 | 0x08, 0},
			5: {0, 0, 0x01 | 0x04 | 0x40, 0},
			7: {0, 1 << 5, 0, 0}, // reading unavailable
		},
	}
}

func TestReadIPMI(t *testing.T) {
	f := newBMC()
	res, err := readIPMI(f, time.Now().Add(time.Minute))
	if err != nil {
		t.Fatal(err)
	}
	if c := res.controller; c == nil || c.State != agentproto.FactRead || !c.IPMI || c.Firmware != "2.10" || c.Vendor != "Dell" {
		t.Fatalf("controller %+v", c)
	}
	if len(res.sensors) != 3 {
		t.Fatalf("sensors %+v", res.sensors)
	}
	temp, fan, bad := res.sensors[0], res.sensors[1], res.sensors[2]
	if temp.Kind != agentproto.SensorTemperature || temp.Chip != "ipmi" || temp.Name != "Inlet Temp" ||
		*temp.Value.Value != 37 || *temp.High.Value != 80 || *temp.Critical.Value != 90 {
		t.Errorf("temperature %+v", temp)
	}
	if fan.Kind != agentproto.SensorFan || *fan.Value.Value != 120 || !fan.Fault {
		t.Errorf("fan %+v", fan)
	}
	if bad.Name != "Exhaust Temp" || bad.Value.State != agentproto.FactUnknown || bad.Value.Reason != agentproto.ReasonNotValid {
		t.Errorf("unreadable %+v", bad)
	}
	if len(res.supplies) != 3 {
		t.Fatalf("supplies %+v", res.supplies)
	}
	ok, lost, warn := res.supplies[0], res.supplies[1], res.supplies[2]
	if ok.Status != agentproto.SupplyOK || ok.Source != agentproto.SourceIPMI || ok.Name != "PS1 Status" {
		t.Errorf("ok %+v", ok)
	}
	if lost.Status != agentproto.SupplyCritical || !lost.Unplugged || lost.Detail != "input lost" {
		t.Errorf("lost %+v", lost)
	}
	if warn.Status != agentproto.SupplyNonCrit || warn.Detail != "predictive failure, configuration error" {
		t.Errorf("warning %+v", warn)
	}
	// Only reads: Device ID, SDR reservation and records, sensor readings.
	for i := 0; i < len(f.sent); i += 2 {
		switch n, c := f.sent[i], f.sent[i+1]; {
		case n == netfnApp && c == cmdGetDeviceID, n == netfnStorage && (c == cmdReserveSDR || c == cmdGetSDR), n == netfnSensor && c == cmdGetSensorRead:
		default:
			t.Errorf("sent netfn %#x command %#x", n, c)
		}
	}
}

func TestReadIPMIReservationLostIsRenewed(t *testing.T) {
	f := newBMC()
	f.lostOnce = true
	res, err := readIPMI(f, time.Now().Add(time.Minute))
	if err != nil || len(res.sensors) != 3 {
		t.Fatalf("%v %+v", err, res.sensors)
	}
}

func TestReadIPMIFailures(t *testing.T) {
	f := newBMC()
	f.deviceID = nil
	if res, err := readIPMI(f, time.Now().Add(time.Minute)); err == nil || res.controller != nil {
		t.Errorf("no device ID: %v %+v", err, res)
	}
	f = newBMC()
	f.deviceID = []byte{1, 2}
	if _, err := readIPMI(f, time.Now().Add(time.Minute)); err == nil {
		t.Error("a short device ID")
	}
	// The controller answers and its repository cannot be read: the controller
	// is known, the sensors are not.
	f = newBMC()
	f.failSDR = true
	res, err := readIPMI(f, time.Now().Add(time.Minute))
	if err == nil || res.controller == nil || len(res.sensors) != 0 {
		t.Errorf("repository: %v %+v", err, res)
	}
	// No repository of its own: no sensors, and no error.
	f = newBMC()
	f.deviceID = []byte{0x20, 0x01, 0x02, 0x10, 0x02, 0x00, 0xa2, 0x02, 0x00, 0x01, 0x00}
	if res, err = readIPMI(f, time.Now().Add(time.Minute)); err != nil || res.controller == nil || len(res.sensors) != 0 {
		t.Errorf("no repository: %v %+v", err, res)
	}
	// A deadline in the past stops the walk.
	if _, err = readIPMI(newBMC(), time.Now().Add(-time.Second)); err == nil {
		t.Error("a walk past its deadline")
	}
}

func TestIPMIConversion(t *testing.T) {
	// y = (M x + B 10^Bexp) 10^Rexp: M=2, B=-10 (10-bit two's complement),
	// Bexp=1, Rexp=-1 is (2x - 100) / 10.
	s := sdr{linear: true, m: 2, b: -10, bExp: 1, rExp: -1}
	if v, ok := s.convert(60); !ok || v != 2 {
		t.Errorf("unsigned %v %v", v, ok)
	}
	s.signed = 2
	if v, ok := s.convert(0xf6); !ok || v != -12 { // x = -10
		t.Errorf("two's complement %v %v", v, ok)
	}
	s.signed = 3
	if _, ok := s.convert(1); ok {
		t.Error("a sensor with no analog reading converted")
	}
	s = sdr{linear: false}
	if _, ok := s.convert(1); ok {
		t.Error("a non-linear sensor converted")
	}
	if signExtend(0x3ff, 10) != -1 || signExtend(0x1ff, 10) != 511 || signExtend(0xf, 4) != -1 {
		t.Error("signExtend")
	}
	// A record read from a controller, with M in its 10 bits.
	r := fullRecord(0, 1, sensorTemperature, 1, 1, 0, 0, "T")
	r[24], r[25] = 0xff, 0xc0 // M = -1
	rec, ok := parseSensorRecord(r)
	if !ok || rec.m != -1 || rec.name != "T" {
		t.Errorf("%+v %v", rec, ok)
	}
	for _, bad := range [][]byte{nil, {1, 2, 3}, make([]byte, 20), append([]byte{0, 0, 0, 9, 0, 0}, make([]byte, 60)...)} {
		if _, ok := parseSensorRecord(bad); ok {
			t.Errorf("parsed %v", bad)
		}
	}
	// A name that is not 8-bit ASCII, or runs past the record, is no name.
	if sdrName([]byte{0, 0x45, 'a'}, 1) != "" || sdrName([]byte{0xc5, 'a'}, 0) != "" || sdrName(nil, 4) != "" {
		t.Error("a bad name was read")
	}
}

func TestIPMIErrorText(t *testing.T) {
	var e error = &ipmiError{code: 0xc5}
	if e.Error() != "IPMI completion code 0xc5" {
		t.Error(e)
	}
	if errors.Is(e, errors.ErrUnsupported) {
		t.Error("an IPMI error is not ErrUnsupported")
	}
}
