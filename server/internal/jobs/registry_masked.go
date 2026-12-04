package jobs

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/registryrules"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The masked store in use (ADR-0067, Masked values): the data of a masked
// value that must reach the server is kept in registry_masked_values, apart
// from every input, result, backup and view, which hold a reference. It is
// read by three functions only (migration 00141): the delivery of an undo,
// a reveal, and the removal of a change's data.

// maxMaskedBytes is what a row of the store holds.
const maxMaskedBytes = 512 << 10

// errMaskedGone is masked data a reference names that is no longer kept.
var errMaskedGone = errors.New("masked data is no longer kept")

// moveMasked moves the data of masked values out of a result into the store,
// before the result is kept: a masked value's backup (a change) and a revealed
// value (a reveal). Each is left with a reference. Data that cannot be stored
// is dropped: the value is then not kept, and an undo says so.
func (s *Service) moveMasked(ctx context.Context, tx pgx.Tx, run uuid.UUID, inp agentproto.RegistryInput, res *agentproto.RegistryResult) error {
	if inp.Op != agentproto.RegOpChange && inp.Op != agentproto.RegOpReveal {
		return nil
	}
	var org, site, device, job uuid.UUID
	if err := tx.QueryRow(ctx, `SELECT r.organization_id, r.site_id, r.device_id, r.job_id FROM job_runs r WHERE r.id = $1`, run).
		Scan(&org, &site, &device, &job); err != nil {
		return err
	}
	store := func(path []string, name string, typ uint32, b64 string) (string, error) {
		data, err := base64.StdEncoding.DecodeString(b64)
		if err != nil || len(data) > maxMaskedBytes {
			return "", nil //nolint:nilerr // data that cannot be kept is not kept
		}
		var id uuid.UUID
		if err := tx.QueryRow(ctx, `INSERT INTO registry_masked_values (organization_id, site_id, device_id, job_id, run_id, hive, view, path, value_name, value_type, data)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11) RETURNING id`,
			org, site, device, job, run, inp.Hive, inp.View, path, name, int(typ), data).Scan(&id); err != nil {
			return "", err
		}
		return id.String(), nil
	}
	if inp.Op == agentproto.RegOpReveal {
		for i := range res.Values {
			v := &res.Values[i]
			if v.Base64 == "" || v.RawName != "" || !v.Masked || !registryrules.IsMasked(v.Name, v.Type) {
				v.Base64 = "" // only what the server's rules mask is kept apart
				continue
			}
			ref, err := store(inp.Path, v.Name, v.Type, v.Base64)
			if err != nil {
				return err
			}
			v.Ref, v.Base64 = ref, ""
		}
		return nil
	}
	for i := range res.Backups {
		b := &res.Backups[i]
		if b.I < 0 || b.I >= len(inp.Items) {
			continue
		}
		it := inp.Items[b.I]
		if b.Name != nil && b.Existed && b.Data != "" && (b.Masked || registryrules.IsMasked(*b.Name, b.Type)) && registryrules.IsMasked(*b.Name, b.Type) {
			ref, err := store(it.Path, *b.Name, b.Type, b.Data)
			if err != nil {
				return err
			}
			b.Masked, b.Ref, b.Data = true, ref, ""
		}
		for k := range b.Tree {
			tk := &b.Tree[k]
			for v := range tk.Values {
				tv := &tk.Values[v]
				if tv.Data == "" || !registryrules.IsMasked(tv.Name, tv.Type) {
					continue
				}
				path := append(append([]string{}, it.Path...), tk.Path...)
				ref, err := store(path, tv.Name, tv.Type, tv.Data)
				if err != nil {
					return err
				}
				tv.Masked, tv.Ref, tv.Data = true, ref, ""
			}
		}
	}
	return nil
}

// maskedPut is one secret on its way into the masked store, with the reference
// its item will hold.
type maskedPut struct {
	ID   string   `json:"id"`
	Hive string   `json:"hive"`
	View string   `json:"view"`
	Path []string `json:"path"`
	Name string   `json:"name"`
	Type uint32   `json:"type"`
	Data string   `json:"data"`
}

// detachMasked returns the change as it is stored: every value the person
// sets under a masked name holds a reference, not the data, and the secrets
// to keep apart. The input it is given is not changed.
func detachMasked(in agentproto.RegistryInput) (agentproto.RegistryInput, []maskedPut) {
	var out []maskedPut
	items := make([]agentproto.RegItem, len(in.Items))
	copy(items, in.Items)
	for i := range items {
		it := &items[i]
		if it.Action != agentproto.ActSetValue || it.Name == nil || it.Data == "" || it.DataRef != "" || !registryrules.IsMasked(*it.Name, it.Type) {
			continue
		}
		id := uuid.NewString()
		out = append(out, maskedPut{ID: id, Hive: in.Hive, View: in.View, Path: it.Path, Name: *it.Name, Type: it.Type, Data: it.Data})
		it.Data, it.DataRef = "", id
	}
	in.Items = items
	return in, out
}

// putMasked keeps the secrets of a change just created, in its transaction.
func putMasked(ctx context.Context, tx pgx.Tx, job uuid.UUID, rows []maskedPut) error {
	b, err := json.Marshal(rows)
	if err != nil {
		return err
	}
	var n int
	if err := tx.QueryRow(ctx, `SELECT easyrmm_registry_masked_put($1, $2)`, job, b).Scan(&n); err != nil {
		return err
	}
	if n != len(rows) {
		return errors.New("jobs: masked data was not all kept")
	}
	return nil
}

// hasMaskedRefs says whether a change's items hold a reference to masked data.
func hasMaskedRefs(in agentproto.RegistryInput) bool { return in.Unresolved() }

// expandMasked puts the data a change's references name into its input, for
// the signed payload of one delivery. An input without references is returned
// as it is. Data that is no longer kept is errMaskedGone.
func expandMasked(ctx context.Context, tx pgx.Tx, input []byte) ([]byte, error) {
	if !bytes.Contains(input, []byte(`"dataRef"`)) && !bytes.Contains(input, []byte(`"ref"`)) {
		return input, nil
	}
	var in agentproto.RegistryInput
	if json.Unmarshal(input, &in) != nil || !in.Unresolved() {
		return input, nil //nolint:nilerr // input that does not parse is left as it is
	}
	var ids []uuid.UUID
	parse := func(ref string) (uuid.UUID, error) {
		id, err := uuid.Parse(ref)
		if err != nil {
			return id, errMaskedGone
		}
		ids = append(ids, id)
		return id, nil
	}
	for _, it := range in.Items {
		if it.DataRef != "" {
			if _, err := parse(it.DataRef); err != nil {
				return nil, err
			}
		}
		for _, k := range it.Tree {
			for _, v := range k.Values {
				if v.Ref != "" {
					if _, err := parse(v.Ref); err != nil {
						return nil, err
					}
				}
			}
		}
	}
	rows, err := tx.Query(ctx, `SELECT id, data FROM easyrmm_registry_masked_data($1)`, ids)
	if err != nil {
		return nil, err
	}
	data := map[string]string{}
	for rows.Next() {
		var id uuid.UUID
		var b []byte
		if err := rows.Scan(&id, &b); err != nil {
			rows.Close()
			return nil, err
		}
		data[id.String()] = base64.StdEncoding.EncodeToString(b)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, err
	}
	for i := range in.Items {
		it := &in.Items[i]
		if it.DataRef != "" {
			d, ok := data[it.DataRef]
			if !ok {
				return nil, errMaskedGone
			}
			it.Data, it.DataRef = d, ""
		}
		for k := range it.Tree {
			for v := range it.Tree[k].Values {
				tv := &it.Tree[k].Values[v]
				if tv.Ref == "" {
					continue
				}
				d, ok := data[tv.Ref]
				if !ok {
					return nil, errMaskedGone
				}
				tv.Data, tv.Ref, tv.Masked = d, "", false
			}
		}
	}
	out, err := json.Marshal(in)
	if err != nil {
		return nil, err
	}
	if len(out) > agentproto.MaxInputBytes {
		return nil, errMaskedGone
	}
	return out, nil
}

// RevealedValue is a masked value shown to a person once: the value as a read
// shows it.
type RevealedValue struct {
	Path  []string            `json:"path"`
	Value agentproto.RegValue `json:"value"`
}

// RevealMasked shows one masked value kept in the store: the data of a value
// read from the computer for a reveal, or a masked value's backup. The caller
// needs registry.view and job.view_sensitive at the device's site and a
// session that stepped up; it is recorded as registry.reveal in the same
// transaction as the read. A value read for a reveal is shown only to the
// person who asked.
func (s *Service) RevealMasked(ctx context.Context, c access.Caller, id uuid.UUID) (*RevealedValue, error) {
	if s.stepUp == nil {
		return nil, apperr.Invalid("id", "Step-up is not available, so a masked value cannot be shown.")
	}
	if err := s.stepUp.VerifyStepUp(ctx); err != nil {
		return nil, err
	}
	read, sens := scopeOf(c, rbac.PermRegistryView), scopeOf(c, rbac.PermJobViewSensitive)
	st := s.audit.Stamp(c.Actor)
	var (
		result string
		typ    *int32
		data   []byte
		name   *string
		path   []string
	)
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT outcome, out_type, out_data, out_name, out_path
			FROM easyrmm_registry_reveal($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13::inet, $14)`,
			id, read.All, read.Orgs, read.Sites, sens.All, sens.Orgs, sens.Sites, true,
			st.At, st.ActorType, st.ActorID, st.ActorLabel, st.SourceIP, st.UserAgent).Scan(&result, &typ, &data, &name, &path)
	})
	if err != nil {
		return nil, err
	}
	switch result {
	case "ok":
	case "forbidden":
		return nil, apperr.Forbidden()
	case "removed":
		return nil, apperr.Conflict("result_removed", "This value's data is no longer kept.")
	default:
		return nil, apperr.NotFound()
	}
	v := agentproto.EncodeRegValue(deref(name), uint32(*typ), data, false, true, agentproto.RegValueReadBytes) //nolint:gosec // a registry type
	return &RevealedValue{Path: path, Value: v}, nil
}

// RegistryDataRemoved is what removing a change's data took away.
type RegistryDataRemoved struct {
	Results      int   `json:"results"`
	ResultBytes  int64 `json:"resultBytes"`
	InputBytes   int   `json:"inputBytes"`
	MaskedValues int   `json:"maskedValues"`
}

// RemoveRegistryChangeData removes a change's input, every run's result and
// its masked values at once; undo goes with them, and the change's rows stay
// (what changed and who changed it). It needs registry.edit, job.manage and
// job.view_sensitive at every run's site, and the caller must not be the
// person who made the change: whoever made a change cannot erase what it did.
func (s *Service) RemoveRegistryChangeData(ctx context.Context, c access.Caller, job uuid.UUID) (*RegistryDataRemoved, error) {
	edit, manage, sens := scopeOf(c, rbac.PermRegistryEdit), scopeOf(c, rbac.PermJobManage), scopeOf(c, rbac.PermJobViewSensitive)
	st := s.audit.Stamp(c.Actor)
	var (
		result string
		out    RegistryDataRemoved
	)
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT outcome, out_results, out_result_bytes, out_input_bytes, out_masked
			FROM easyrmm_registry_data_remove($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15::inet, $16)`,
			job, edit.All, edit.Orgs, edit.Sites, manage.All, manage.Orgs, manage.Sites, sens.All, sens.Orgs, sens.Sites,
			st.At, st.ActorType, st.ActorID, st.ActorLabel, st.SourceIP, st.UserAgent).
			Scan(&result, &out.Results, &out.ResultBytes, &out.InputBytes, &out.MaskedValues)
	})
	if err != nil {
		return nil, err
	}
	switch result {
	case "ok":
		return &out, nil
	case "author":
		return nil, apperr.Conflict("not_author", "Whoever made a change cannot remove its data: ask another administrator.")
	case "forbidden":
		return nil, apperr.Forbidden()
	case "run_open":
		return nil, apperr.Conflict("run_open", "The change is still running: wait for it to finish.")
	case "removed":
		return nil, apperr.Conflict("result_removed", "This change's data is already removed.")
	}
	return nil, apperr.NotFound()
}
