package redfish

import "testing"

func TestPartsParsers(t *testing.T) {
	if _, ok, err := ParseMemory([]byte(`{"Id":"DIMM9","Status":{"State":"Absent"}}`)); err != nil || ok {
		t.Errorf("an empty slot: %v %v", ok, err)
	}
	m, ok, _ := ParseMemory([]byte(`{"Id":"DIMM2","Name":"DIMM 2","CapacityMiB":16384,"Status":{"State":"Enabled","Health":"Critical"}}`))
	if !ok || m.Health != "Critical" || m.CapacityBytes != 16384<<20 {
		t.Errorf("memory %+v", m)
	}
	d, ok, _ := ParseDrive([]byte(`{"Id":"d1","Model":"X","FailurePredicted":true,"PredictedMediaLifeLeftPercent":7,"Status":{"Health":"Warning"}}`))
	if !ok || !d.FailurePredicted || d.LifeLeftPercent == nil || *d.LifeLeftPercent != 7 || d.Name != "drive" {
		t.Errorf("drive %+v", d)
	}
	// A life left outside 0 to 100 is not a number to show.
	if d, _, _ := ParseDrive([]byte(`{"Id":"d2","PredictedMediaLifeLeftPercent":900}`)); d.LifeLeftPercent != nil {
		t.Errorf("life left %v", *d.LifeLeftPercent)
	}
	// A Storage with no StorageControllers array is a controller itself; no health stays empty.
	s, err := ParseStorage([]byte(`{"Id":"S1","Name":"Local","Drives":[{"@odata.id":"/redfish/v1/Chassis/1/Drives/a"},{}],"Volumes":{"@odata.id":"/redfish/v1/Systems/1/Storage/S1/Volumes"}}`))
	if err != nil || len(s.Controllers) != 1 || s.Controllers[0].Health != "" || len(s.Drives) != 1 || s.Volumes == "" {
		t.Errorf("storage %+v %v", s, err)
	}
	if v, ok, _ := ParseVolume([]byte(`{"Id":"v","Status":{"State":"Absent"}}`)); ok {
		t.Errorf("an absent volume %+v", v)
	}
	if _, _, err := ParseBattery([]byte(`not json`)); err == nil {
		t.Error("bad JSON was accepted")
	}
}
