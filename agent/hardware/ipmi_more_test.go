package hardware

import (
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestIPMIOnesComplementAndShortReadings(t *testing.T) {
	s := sdr{linear: true, m: 1, signed: 1}
	if v, ok := s.convert(0x05); !ok || v != 5 {
		t.Errorf("positive %v %v", v, ok)
	}
	if v, ok := s.convert(0xfa); !ok || v != -5 { // one's complement of 5
		t.Errorf("negative %v %v", v, ok)
	}
	// A reading answer too short to hold the three bytes is no reading.
	f := newBMC()
	f.readings[9] = []byte{1}
	if _, _, ok := sensorReading(f, 9); ok {
		t.Error("a short reading was taken")
	}
	if _, _, ok := sensorReading(f, 99); ok {
		t.Error("a reading the controller refused was taken")
	}
	// A sensor with the wrong unit, or a compact one, is left out.
	if _, ok := ipmiSensor(f, sdr{full: true, reading: 1, typ: sensorFan, unit: 1, name: "x"}); ok {
		t.Error("a fan in degrees")
	}
	if _, ok := ipmiSensor(f, sdr{full: false, reading: 1, typ: sensorFan, unit: 18, name: "x"}); ok {
		t.Error("a compact fan")
	}
	if _, ok := ipmiSupply(f, sdr{reading: 0x6f}); ok {
		t.Error("a supply with no name")
	}
	if p, ok := ipmiSupply(f, sdr{reading: 0x6f, name: "PS", number: 77}); !ok || p.Status != agentproto.SupplyUnknown {
		t.Errorf("a supply that cannot be read: %+v %v", p, ok)
	}
}
