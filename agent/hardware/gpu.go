package hardware

import "github.com/paulmataruso/easyrmm/internal/agentproto"

// GPU temperature on Windows comes from the display driver through
// D3DKMTQueryAdapterInfo(KMTQAITYPE_ADAPTERPERFDATA), a documented call
// (D3DKMT_ADAPTER_PERFDATA, in tenths of a degree Celsius, Windows 10 1803
// and later), where the driver fills it. A driver that does not fills 0 or
// refuses; that is no reading, never 0 °C.

// gpuSensor makes a sensor of a GPU's perf data temperature in tenths of a
// degree. ok is false where the driver gave none or a value no GPU has.
func gpuSensor(name string, deci uint32) (agentproto.Sensor, bool) {
	if deci == 0 || deci > 1500 {
		return agentproto.Sensor{}, false
	}
	return agentproto.Sensor{
		Kind: agentproto.SensorTemperature, Chip: "gpu", Name: name,
		Value: agentproto.Read(int64((deci + 5) / 10)),
	}, true
}

// windowsSensors is the Windows sensor report: the GPUs' temperatures that
// the display drivers gave, and, said in the detail, that processor
// temperatures and fans are not read (they need a kernel driver, or an
// interface Microsoft does not document). With no GPU reading it is
// unavailable (no_driver), as before.
func windowsSensors(gpus []agentproto.Sensor) *agentproto.SensorReport {
	const why = "Processor temperatures and fan speeds need a kernel driver, which EasyRMM does not install."
	if len(gpus) == 0 {
		return &agentproto.SensorReport{Section: agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNoDriver, Detail: why + " No display driver gave a GPU temperature."}}
	}
	if len(gpus) > agentproto.MaxSensors {
		gpus = gpus[:agentproto.MaxSensors]
	}
	return &agentproto.SensorReport{Section: agentproto.Section{State: agentproto.FactRead, Detail: why}, Sensors: gpus}
}
