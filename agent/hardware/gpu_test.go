package hardware

import (
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestGPUSensor(t *testing.T) {
	s, ok := gpuSensor("NVIDIA RTX", 654)
	if !ok || s.Kind != agentproto.SensorTemperature || s.Chip != "gpu" || s.Name != "NVIDIA RTX" || *s.Value.Value != 65 {
		t.Errorf("%+v %v", s, ok)
	}
	// A driver that fills nothing gives 0, and a value no GPU has is garbage:
	// neither is a reading, never 0 °C.
	for _, v := range []uint32{0, 1501, 4294967295} {
		if _, ok := gpuSensor("x", v); ok {
			t.Errorf("%d read", v)
		}
	}
}

func TestWindowsSensors(t *testing.T) {
	none := windowsSensors(nil)
	if none.State != agentproto.FactUnavailable || none.Reason != agentproto.ReasonNoDriver || len(none.Sensors) != 0 {
		t.Errorf("no GPU: %+v", none)
	}
	gpu, _ := gpuSensor("GPU 0", 700)
	got := windowsSensors([]agentproto.Sensor{gpu})
	if got.State != agentproto.FactRead || len(got.Sensors) != 1 || got.Detail == "" {
		t.Errorf("a GPU: %+v", got)
	}
	if n := len(windowsSensors(make([]agentproto.Sensor, agentproto.MaxSensors+4)).Sensors); n != agentproto.MaxSensors {
		t.Errorf("%d sensors", n)
	}
}
