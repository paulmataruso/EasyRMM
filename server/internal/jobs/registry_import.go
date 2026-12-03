package jobs

import (
	"context"
	"encoding/base64"
	"errors"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/registryrules"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// previewRows is how many operations a preview lists.
const previewRows = 200

// RegistryImportInput is a .reg file to import: its bytes, base64.
type RegistryImportInput struct {
	DeviceID    uuid.UUID `json:"-"`
	File        string    `json:"file"`
	View        string    `json:"view"`
	ConfirmName string    `json:"confirmName"`
}

// RegistryImportPreview says what a file would do, without touching the
// device: the operations, and which keys are protected.
type RegistryImportPreview struct {
	Hive          string      `json:"hive"`
	View          string      `json:"view"`
	Bytes         int         `json:"bytes"`
	Operations    int         `json:"operations"`
	KeysEnsured   int         `json:"keysEnsured"`
	KeysDeleted   int         `json:"keysDeleted"`
	ValuesSet     int         `json:"valuesSet"`
	ValuesDeleted int         `json:"valuesDeleted"`
	Rows          []ImportRow `json:"rows"`
	More          int         `json:"more"`
	// Protected lists why the keys the file touches need step-up, once each.
	Protected []string `json:"protected"`
	// DiffRunID is the read that compares every operation with the computer
	// (added, changed, deleted, unchanged); the console reads its result.
	// Empty when the comparison cannot be made, with DiffNote saying why.
	DiffRunID *uuid.UUID `json:"diffRunId,omitempty"`
	DiffNote  string     `json:"diffNote,omitempty"`
}

// previewItems are the operations of a file as a preview compares them: where
// and what, and for a set the SHA-256 of the data, never the data.
func previewItems(plan *ImportPlan) ([]agentproto.RegPreviewItem, error) {
	out := make([]agentproto.RegPreviewItem, 0, len(plan.Items))
	for _, it := range plan.Items {
		p := agentproto.RegPreviewItem{Action: it.Action, Path: it.Path, Name: it.Name}
		if it.Action == agentproto.ActSetValue {
			data, err := it.ItemData()
			if err != nil {
				return nil, err
			}
			p.Type, p.SHA256 = it.Type, agentproto.DataSHA256(data)
		}
		out = append(out, p)
	}
	return out, nil
}

// importAudit is what the record of an import holds: counts by operation, the
// first 20 paths and the file's size, never data.
type importAudit struct {
	plan  *ImportPlan
	bytes int
}

func (a importAudit) details(device string, in agentproto.RegistryInput, steppedUp bool) map[string]any {
	paths := make([]string, 0, 20)
	for _, r := range a.plan.Rows {
		if len(paths) == 20 {
			break
		}
		paths = append(paths, cutRunes(strings.Join(r.Path, `\`), registryrules.MaxPathChars))
	}
	return map[string]any{"device": device, "hive": in.Hive, "view": in.View, "operation": "import", "fileBytes": a.bytes, "operations": len(a.plan.Items),
		"keysEnsured": a.plan.KeysEnsured, "keysDeleted": a.plan.KeysDeleted, "valuesSet": a.plan.ValuesSet, "valuesDeleted": a.plan.ValuesDeleted,
		"paths": paths, "steppedUp": steppedUp}
}

// importInput decodes and parses the file, and builds the change input.
func importInput(in RegistryImportInput) (*ImportPlan, agentproto.RegistryInput, int, error) {
	if len(in.File) > MaxImportBytes*4/3+8 {
		return nil, agentproto.RegistryInput{}, 0, apperr.Invalid("file", "The file is larger than 256 KiB.")
	}
	raw, err := base64.StdEncoding.DecodeString(in.File)
	if err != nil {
		return nil, agentproto.RegistryInput{}, 0, apperr.Invalid("file", "The file is not valid base64.")
	}
	plan, err := ParseRegFile(raw)
	if err != nil {
		return nil, agentproto.RegistryInput{}, 0, err
	}
	view := in.View
	if view == "" {
		view = string(registryrules.View64)
	}
	input := agentproto.RegistryInput{V: agentproto.RegistryWriteVersion, Op: agentproto.RegOpChange, Hive: plan.Hive, View: view, Path: []string{},
		Items: plan.Items, Rules: registryrules.Version, StopOnError: true}
	if err := input.Check(); err != nil {
		return nil, input, 0, apperr.Invalid("file", strings.TrimPrefix(err.Error(), "agentproto: the registry input is not valid: "))
	}
	return plan, input, len(raw), nil
}

// PreviewRegistryImport parses a file and says what it would do. It needs
// registry.edit at the device's site and touches nothing.
func (s *Service) PreviewRegistryImport(ctx context.Context, c access.Caller, in RegistryImportInput) (*RegistryImportPreview, error) {
	var org, site uuid.UUID
	if err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT organization_id, site_id FROM devices WHERE id = $1`, in.DeviceID).Scan(&org, &site)
	}); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, apperr.NotFound()
		}
		return nil, err
	}
	if !c.Can(rbac.PermRegistryEdit, rbac.Site(org, site)) {
		return nil, apperr.Forbidden()
	}
	plan, input, size, err := importInput(in)
	if err != nil {
		return nil, err
	}
	if r := input.Refused(); r != nil {
		return nil, apperr.Invalid("file", "The file names a key EasyRMM refuses: "+r.Rule+". The registry editor never changes it.")
	}
	p := &RegistryImportPreview{Hive: plan.Hive, View: input.View, Bytes: size, Operations: len(plan.Items), KeysEnsured: plan.KeysEnsured, KeysDeleted: plan.KeysDeleted,
		ValuesSet: plan.ValuesSet, ValuesDeleted: plan.ValuesDeleted, Rows: plan.Rows, Protected: []string{}}
	if len(p.Rows) > previewRows {
		p.More, p.Rows = len(p.Rows)-previewRows, p.Rows[:previewRows]
	}
	seen := map[string]bool{}
	for _, w := range protectedWhy(input) {
		if w != "" && !seen[w] {
			seen[w] = true
			p.Protected = append(p.Protected, w)
		}
	}
	items, err := previewItems(plan)
	if err != nil {
		return nil, err
	}
	diff := agentproto.RegistryInput{V: agentproto.RegistryWriteVersion, Op: agentproto.RegOpPreview, Hive: plan.Hive, View: input.View, Path: []string{},
		Preview: items, Rules: registryrules.Version}
	if err := diff.Check(); err != nil {
		return nil, apperr.Invalid("file", strings.TrimPrefix(err.Error(), "agentproto: the registry input is not valid: "))
	}
	// The comparison is a read of the computer by the person who previews: if
	// it cannot be made (the agent is too old, the computer is offline) the
	// preview still lists the operations and says so.
	run, err := s.createQuery(ctx, c, in.DeviceID, diff)
	var ae *apperr.Error
	switch {
	case err == nil:
		p.DiffRunID = &run.RunID
	case errors.As(err, &ae) && ae.Kind != apperr.KindForbidden && ae.Kind != apperr.KindNotFound:
		p.DiffNote = ae.Message
		for _, m := range ae.Fields {
			p.DiffNote = m
		}
	default:
		return nil, err
	}
	return p, nil
}

// CreateRegistryImport imports a file as one change: every operation in
// order, each backed up first, stopping at the first that is not made. What
// was made is put back by undoing the change. One record, registry.import.
func (s *Service) CreateRegistryImport(ctx context.Context, c access.Caller, in RegistryImportInput) (*RegistryChangeRun, error) {
	plan, input, size, err := importInput(in)
	if err != nil {
		return nil, err
	}
	return s.createChange(ctx, c, in.DeviceID, input, in.ConfirmName, &importAudit{plan: plan, bytes: size}, nil)
}
