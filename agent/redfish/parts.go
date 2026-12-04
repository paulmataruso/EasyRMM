package redfish

import (
	"context"
	"encoding/json"
	"math"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Storage, memory and batteries (ADR-0098). The parsers are written against the
// DMTF mockups public-localstorage (storage, volumes, drives, memory) and
// public-rackmount1 (batteries), kept in testdata. A part whose state says
// there is nothing there (an empty memory slot) is skipped; a part with no
// health is reported with none, which the server never judges healthy.

// Bounds (ADR-0098, decision 6).
const (
	maxDrives  = 128
	maxVolumes = 64
	maxMemory  = 128
)

type ref struct {
	ID string `json:"@odata.id"`
}

func ptrPercent(f *float64) *int {
	if f == nil || math.IsNaN(*f) || *f < 0 || *f > 100 {
		return nil
	}
	v := int(*f)
	return &v
}

// StorageInfo is what a Storage resource says: its controllers, and where its
// drives and volumes are.
type StorageInfo struct {
	Controllers []agentproto.RedfishPart
	Drives      []string
	Volumes     string
}

// ParseStorage reads a Storage resource. A resource with no StorageControllers
// array is one controller itself.
func ParseStorage(b []byte) (StorageInfo, error) {
	var j struct {
		ID                 string `json:"Id"`
		Name               string `json:"Name"`
		Status             status `json:"Status"`
		StorageControllers []struct {
			MemberID string `json:"MemberId"`
			Name     string `json:"Name"`
			Model    string `json:"Model"`
			Status   status `json:"Status"`
		} `json:"StorageControllers"`
		Drives  []ref `json:"Drives"`
		Volumes ref   `json:"Volumes"`
	}
	if err := json.Unmarshal(b, &j); err != nil {
		return StorageInfo{}, err
	}
	out := StorageInfo{Volumes: j.Volumes.ID}
	for _, c := range j.StorageControllers {
		if c.Status.absent() {
			continue
		}
		id := j.ID + "/" + c.MemberID
		out.Controllers = append(out.Controllers, agentproto.RedfishPart{Kind: agentproto.PartController, ID: id, Name: name(c.Name, name(j.Name, "storage controller")),
			Health: health(c.Status), Model: c.Model})
	}
	if len(j.StorageControllers) == 0 && !j.Status.absent() {
		out.Controllers = append(out.Controllers, agentproto.RedfishPart{Kind: agentproto.PartController, ID: j.ID, Name: name(j.Name, "storage controller"), Health: health(j.Status)})
	}
	for _, d := range j.Drives {
		if d.ID != "" {
			out.Drives = append(out.Drives, d.ID)
		}
	}
	return out, nil
}

// ParseVolume reads a Volume resource; false for an absent one.
func ParseVolume(b []byte) (agentproto.RedfishPart, bool, error) {
	var j struct {
		ID            string `json:"Id"`
		Name          string `json:"Name"`
		Status        status `json:"Status"`
		RAIDType      string `json:"RAIDType"`
		CapacityBytes *int64 `json:"CapacityBytes"`
	}
	if err := json.Unmarshal(b, &j); err != nil {
		return agentproto.RedfishPart{}, false, err
	}
	if j.Status.absent() {
		return agentproto.RedfishPart{}, false, nil
	}
	p := agentproto.RedfishPart{Kind: agentproto.PartVolume, ID: j.ID, Name: name(j.Name, "volume"), Health: j.Status.Health, Detail: j.RAIDType}
	if j.CapacityBytes != nil && *j.CapacityBytes > 0 {
		p.CapacityBytes = *j.CapacityBytes
	}
	return p, true, nil
}

// ParseDrive reads a Drive resource; false for an absent one.
func ParseDrive(b []byte) (agentproto.RedfishPart, bool, error) {
	var j struct {
		ID               string   `json:"Id"`
		Name             string   `json:"Name"`
		Model            string   `json:"Model"`
		Status           status   `json:"Status"`
		CapacityBytes    *int64   `json:"CapacityBytes"`
		FailurePredicted bool     `json:"FailurePredicted"`
		LifeLeft         *float64 `json:"PredictedMediaLifeLeftPercent"`
	}
	if err := json.Unmarshal(b, &j); err != nil {
		return agentproto.RedfishPart{}, false, err
	}
	if j.Status.absent() {
		return agentproto.RedfishPart{}, false, nil
	}
	p := agentproto.RedfishPart{Kind: agentproto.PartDrive, ID: j.ID, Name: name(j.Name, "drive"), Health: j.Status.Health, Model: j.Model,
		FailurePredicted: j.FailurePredicted, LifeLeftPercent: ptrPercent(j.LifeLeft)}
	if j.CapacityBytes != nil && *j.CapacityBytes > 0 {
		p.CapacityBytes = *j.CapacityBytes
	}
	return p, true, nil
}

// ParseMemory reads a Memory resource (a module); false for an empty slot.
func ParseMemory(b []byte) (agentproto.RedfishPart, bool, error) {
	var j struct {
		ID              string `json:"Id"`
		Name            string `json:"Name"`
		Status          status `json:"Status"`
		CapacityMiB     *int64 `json:"CapacityMiB"`
		ErrorCorrection string `json:"ErrorCorrection"`
	}
	if err := json.Unmarshal(b, &j); err != nil {
		return agentproto.RedfishPart{}, false, err
	}
	if j.Status.absent() {
		return agentproto.RedfishPart{}, false, nil
	}
	p := agentproto.RedfishPart{Kind: agentproto.PartMemory, ID: j.ID, Name: name(j.Name, "memory module"), Health: j.Status.Health, Detail: j.ErrorCorrection}
	if j.CapacityMiB != nil && *j.CapacityMiB > 0 && *j.CapacityMiB < 1<<40 {
		p.CapacityBytes = *j.CapacityMiB << 20
	}
	return p, true, nil
}

// ParseBattery reads a Battery resource; false for an absent one.
func ParseBattery(b []byte) (agentproto.RedfishPart, bool, error) {
	var j struct {
		ID     string `json:"Id"`
		Name   string `json:"Name"`
		Model  string `json:"Model"`
		Status status `json:"Status"`
		Health *struct {
			Reading *float64 `json:"Reading"`
		} `json:"StateOfHealthPercent"`
	}
	if err := json.Unmarshal(b, &j); err != nil {
		return agentproto.RedfishPart{}, false, err
	}
	if j.Status.absent() {
		return agentproto.RedfishPart{}, false, nil
	}
	p := agentproto.RedfishPart{Kind: agentproto.PartBattery, ID: j.ID, Name: name(j.Name, "battery"), Health: j.Status.Health, Model: j.Model}
	if j.Health != nil {
		p.LifeLeftPercent = ptrPercent(j.Health.Reading)
	}
	return p, true, nil
}

// membersN lists a collection's members, at most n.
func (c *Client) membersN(ctx context.Context, path string, n int) []string {
	b, err := c.get(ctx, path)
	if err != nil {
		return nil
	}
	m, _ := Members(b)
	if len(m) > n {
		m = m[:n]
	}
	return m
}

// one reads a resource and parses it with p, adding the part if there is one.
func (c *Client) one(ctx context.Context, path string, p func([]byte) (agentproto.RedfishPart, bool, error), out *[]agentproto.RedfishPart) {
	if b, err := c.get(ctx, path); err == nil {
		if part, ok, err := p(b); err == nil && ok {
			*out = append(*out, part)
		}
	}
}

// storage reads a system's storage controllers, their volumes and drives.
func (c *Client) storage(ctx context.Context, system string) []agentproto.RedfishPart {
	sb, err := c.get(ctx, system)
	if err != nil {
		return nil
	}
	l := link(sb, "Storage")
	if l == "" {
		return nil
	}
	var out []agentproto.RedfishPart
	drives := 0
	for _, s := range c.membersN(ctx, l, maxMembers) {
		b, err := c.get(ctx, s)
		if err != nil {
			continue
		}
		info, err := ParseStorage(b)
		if err != nil {
			continue
		}
		out = append(out, info.Controllers...)
		if info.Volumes != "" {
			for _, v := range c.membersN(ctx, info.Volumes, maxVolumes) {
				c.one(ctx, v, ParseVolume, &out)
			}
		}
		for _, d := range info.Drives {
			if drives == maxDrives {
				break
			}
			drives++
			c.one(ctx, d, ParseDrive, &out)
		}
	}
	return out
}

// memory reads a system's memory modules.
func (c *Client) memory(ctx context.Context, system string) []agentproto.RedfishPart {
	sb, err := c.get(ctx, system)
	if err != nil {
		return nil
	}
	l := link(sb, "Memory")
	if l == "" {
		return nil
	}
	var out []agentproto.RedfishPart
	for _, m := range c.membersN(ctx, l, maxMemory) {
		c.one(ctx, m, ParseMemory, &out)
	}
	return out
}

// batteries reads a chassis' batteries (PowerSubsystem, 2020 and later).
func (c *Client) batteries(ctx context.Context, chassis string) []agentproto.RedfishPart {
	cb, err := c.get(ctx, chassis)
	if err != nil {
		return nil
	}
	l := link(cb, "PowerSubsystem")
	if l == "" {
		return nil
	}
	sb, err := c.get(ctx, l)
	if err != nil {
		return nil
	}
	bl := link(sb, "Batteries")
	if bl == "" {
		return nil
	}
	var out []agentproto.RedfishPart
	for _, m := range c.membersN(ctx, bl, maxMembers) {
		c.one(ctx, m, ParseBattery, &out)
	}
	return out
}
