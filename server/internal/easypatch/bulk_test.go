package easypatch

import (
	"testing"

	"github.com/google/uuid"
)

func TestBulkUpdatesCheck(t *testing.T) {
	id := uuid.New()
	for name, in := range map[string]BulkUpdatesInput{
		"bad action": {Action: "delete", UpdateIDs: []uuid.UUID{id}},
		"none":       {Action: BulkHold},
	} {
		if in.check() == nil {
			t.Errorf("%s: want an error", name)
		}
	}
	in := BulkUpdatesInput{Action: BulkRemove, UpdateIDs: []uuid.UUID{id, id}}
	if err := in.check(); err != nil || len(in.UpdateIDs) != 1 {
		t.Errorf("valid: err %v ids %v", err, in.UpdateIDs)
	}
}

func TestBulkTagCheck(t *testing.T) {
	d, a := uuid.New(), uuid.New()
	for name, in := range map[string]BulkTagInput{
		"no devices": {AddTags: []uuid.UUID{a}},
		"no tags":    {DeviceIDs: []uuid.UUID{d}},
		"both":       {DeviceIDs: []uuid.UUID{d}, AddTags: []uuid.UUID{a}, RemoveTags: []uuid.UUID{a}},
	} {
		if in.check() == nil {
			t.Errorf("%s: want an error", name)
		}
	}
	in := BulkTagInput{DeviceIDs: []uuid.UUID{d}, RemoveTags: []uuid.UUID{a}}
	if err := in.check(); err != nil {
		t.Errorf("valid: %v", err)
	}
}
