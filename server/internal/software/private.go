package software

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"strings"
	"unicode"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
)

// Private packages (ADR-0092, ADR-0119): installers an operator uploads to the server,
// kept on disk under the packages directory and offered in the catalog as
// the "private" source.

// MaxPackageSize is the largest private package, in bytes.
const MaxPackageSize = agentproto.MaxPrivatePackage

// ErrPackageTooLarge is returned when an upload passes MaxPackageSize.
var ErrPackageTooLarge = errors.New("the package is larger than 500 MB")

// PackageMeta describes an upload. The installer type comes from the file's
// name, and is checked against the file's first bytes.
type PackageMeta struct {
	// Filename is the uploaded file's name, of which only the extension
	// (.msi, .msix, .exe, .deb or .rpm) is used.
	Filename string `json:"filename"`
	Name     string `json:"name"`
	// Identifier is the installed program's name, as the device's inventory
	// lists it; policies use it to tell whether the package is installed.
	Identifier string `json:"identifier"`
	Version    string `json:"version"`
	Notes      string `json:"notes"`
	// SHA256, when given, is what the uploader says the file's hash is; an
	// upload that does not match is refused.
	SHA256 string `json:"sha256"`
	// OfficeODT flags an .exe as the organization's Office Deployment Tool:
	// an Office job uses it when a computer cannot get Microsoft's download
	// (WP-O6). The computer checks its Authenticode signature before running
	// it. One per organization.
	OfficeODT bool `json:"officeOdt"`
	// InstallArgs, UninstallRun, DetectKind and DetectValue are the install
	// settings of ADR-0119. An .msix takes its program name and detection
	// rule from its manifest, whatever is given here.
	InstallArgs  string `json:"installArgs"`
	UninstallRun string `json:"uninstallRun"`
	DetectKind   string `json:"detectKind"`
	DetectValue  string `json:"detectValue"`
}

// installSettings are a private package's settings beyond its file.
type installSettings struct {
	args, uninstall, detectKind, detectValue string
}

var (
	windowsPath = regexp.MustCompile(`^[A-Za-z]:\\[^\x00-\x1f]+$`)
	hklmKey     = regexp.MustCompile(`^HKLM\\[^\x00-\x1f]+$`)
)

// check trims the settings and reports what does not fit the installer type.
func (set *installSettings) check(f apperr.Fields, kind, identifier string) {
	set.args, set.uninstall = strings.TrimSpace(set.args), strings.TrimSpace(set.uninstall)
	set.detectKind, set.detectValue = strings.TrimSpace(set.detectKind), strings.TrimSpace(set.detectValue)
	plain := func(s string) bool {
		return len(s) <= agentproto.MaxInstallText && strings.IndexFunc(s, unicode.IsControl) < 0
	}
	f.Check(set.args == "" || kind == agentproto.PackageMSI || kind == agentproto.PackageEXE, "installArgs", "Only .msi and .exe installers take arguments.")
	f.Check(plain(set.args), "installArgs", "Keep the arguments on one line, under 1000 characters.")
	if set.uninstall != "" {
		_, ok := agentproto.CommandProgram(set.uninstall)
		f.Check(kind == agentproto.PackageEXE, "uninstallRun", "Only an .exe package has an uninstall command; the others are removed by the installer's own means.")
		f.Check(ok, "uninstallRun", `Enter the full path of the program to run, in quotes if it holds spaces, such as "C:\Program Files\App\uninstall.exe" /S.`)
	}
	if kind == agentproto.PackageMSIX {
		set.detectKind, set.detectValue = agentproto.DetectMSIX, identifier
		return
	}
	switch set.detectKind {
	case "", agentproto.DetectProgram:
		set.detectKind, set.detectValue = "", ""
	case agentproto.DetectFile:
		absolute := strings.HasPrefix(set.detectValue, "/")
		if jobs.PrivatePlatform(kind) == "windows" {
			absolute = windowsPath.MatchString(set.detectValue)
		}
		f.Check(absolute && len(set.detectValue) <= 500, "detectValue", "Enter the full path of a file the installed program has.")
	case agentproto.DetectRegistry:
		f.Check(jobs.PrivatePlatform(kind) == "windows", "detectKind", "Only Windows computers have a registry.")
		f.Check(hklmKey.MatchString(set.detectValue) && len(set.detectValue) <= 500, "detectValue", `Enter a key under HKLM, such as HKLM\SOFTWARE\Acme\App.`)
	default:
		f.Add("detectKind", "Choose program name, file or registry key.")
	}
}

var secretValue = regexp.MustCompile(`(?i)([A-Z0-9_.-]*(?:KEY|PASS|PWD|TOKEN|SECRET|SERIAL|LICEN[CS]E)[A-Z0-9_.-]*\s*[=:]\s*)("[^"]*"|\S+)`)

// MaskSecrets hides the values of arguments that look like credentials or
// licence keys, for the audit log.
func MaskSecrets(args string) string { return secretValue.ReplaceAllString(args, "${1}****") }

// MaxODTSize is the largest uploaded Office Deployment Tool: a job hands it to
// a computer as an input, which the agent bounds at 64 MiB. Microsoft's is
// about 4 MB.
const MaxODTSize = agentproto.MaxFileUploadBytes

// signatures are the first bytes of each installer type.
var signatures = map[string][]byte{
	agentproto.PackageMSI: {0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1},
	agentproto.PackageEXE: []byte("MZ"),
	// An .msix is a zip; its manifest is checked too.
	agentproto.PackageMSIX: []byte("PK\x03\x04"),
	agentproto.PackageDEB:  []byte("!<arch>\n"),
	agentproto.PackageRPM:  {0xED, 0xAB, 0xEE, 0xDB},
}

// InstallerType returns the installer type a file name's extension names,
// empty when it is not one of msi, exe, deb or rpm.
func InstallerType(filename string) string {
	ext := strings.ToLower(strings.TrimPrefix(filepath.Ext(filename), "."))
	if _, ok := signatures[ext]; ok {
		return ext
	}
	return ""
}

// HasSignature reports whether head, a file's first bytes, begins as an
// installer of the type does.
func HasSignature(installerType string, head []byte) bool {
	sig, ok := signatures[installerType]
	return ok && bytes.HasPrefix(head, sig)
}

// check returns the installer type, or what is wrong with the metadata.
func (m *PackageMeta) check() (string, error) {
	f := apperr.Fields{}
	m.Name, m.Identifier = strings.TrimSpace(m.Name), strings.TrimSpace(m.Identifier)
	m.Version, m.Notes = strings.TrimSpace(m.Version), strings.TrimSpace(m.Notes)
	m.SHA256 = strings.ToLower(strings.TrimSpace(m.SHA256))
	kind := InstallerType(m.Filename)
	f.Check(kind != "", "file", "Upload an .msi, .msix, .exe, .deb or .rpm file.")
	f.Check(m.Name != "" && len(m.Name) <= 200, "name", "Enter a name of up to 200 characters.")
	// An .msix is named by its manifest.
	if kind != agentproto.PackageMSIX {
		f.Check(jobs.ValidPrivateName(m.Identifier), "identifier", "Enter the program's name: letters, digits and . _ - + : ( ) and spaces.")
	}
	f.Check(m.Version == "" || jobs.ValidVersion(m.Version), "version", "Enter a version without spaces, such as 1.2.3.")
	f.Check(len(m.Notes) <= 4000, "notes", "Keep the notes under 4000 characters.")
	f.Check(m.SHA256 == "" || len(m.SHA256) == 64 && isHex(m.SHA256), "sha256", "Enter the SHA-256 as 64 hexadecimal digits.")
	f.Check(!m.OfficeODT || kind == agentproto.PackageEXE, "officeOdt", "The Office Deployment Tool is an .exe file.")
	return kind, f.Err()
}

func isHex(s string) bool {
	_, err := hex.DecodeString(s)
	return err == nil
}

// storeStream copies src to dst, hashing it, and refuses an upload whose
// first bytes are not those of kind, or that passes limit bytes. It does not
// hold the file in memory.
func storeStream(dst io.Writer, src io.Reader, kind string, limit int64) (size int64, sum string, err error) {
	head := make([]byte, 8)
	n, err := io.ReadFull(src, head)
	if err != nil && !errors.Is(err, io.ErrUnexpectedEOF) && !errors.Is(err, io.EOF) {
		return 0, "", err
	}
	head = head[:n]
	if !HasSignature(kind, head) {
		return 0, "", apperr.Invalid("file", "The file is not a valid ."+kind+" installer.")
	}
	h := sha256.New()
	w := io.MultiWriter(dst, h)
	if _, err := w.Write(head); err != nil {
		return 0, "", err
	}
	copied, err := io.Copy(w, io.LimitReader(src, limit-int64(n)+1))
	if err != nil {
		return 0, "", err
	}
	size = int64(n) + copied
	if size > limit {
		return 0, "", ErrPackageTooLarge
	}
	return size, hex.EncodeToString(h.Sum(nil)), nil
}

// lockFile serializes what adds and removes the stored file rel.
func lockFile(ctx context.Context, tx pgx.Tx, rel string) error {
	_, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, "software-package:"+rel)
	return err
}

// removeUnreferenced removes a stored file no catalog row names any more.
// Installers are stored by their hash, so several organizations' entries can
// share one. A failure leaves the file, which wastes space and nothing else.
func (s *Service) removeUnreferenced(ctx context.Context, rel string) {
	path, err := s.resolve(rel)
	if err != nil {
		return
	}
	err = s.db.InTx(context.WithoutCancel(ctx), database.System, func(tx pgx.Tx) error {
		if err := lockFile(ctx, tx, rel); err != nil {
			return err
		}
		var used bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM software_catalog WHERE file_path = $1)`, rel).Scan(&used); err != nil || used {
			return err
		}
		if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		// The folder, when this was all it held.
		_ = os.Remove(filepath.Dir(path))
		return nil
	})
	if err != nil {
		slog.Warn("software: could not remove an unused package file", "file", rel, "error", err)
	}
}

// UsePackages sets the directory private packages are kept in. Without it
// uploads and downloads are unavailable.
func (s *Service) UsePackages(dir string) { s.packages = dir }

func (s *Service) packageDir() (string, error) {
	if s.packages == "" {
		return "", apperr.Unavailable("packages_unavailable", "Private packages are not available on this server.")
	}
	return s.packages, nil
}

// resolve returns the absolute path of a stored file, never one outside the
// packages directory.
func (s *Service) resolve(rel string) (string, error) {
	dir, err := s.packageDir()
	if err != nil {
		return "", err
	}
	if rel == "" || filepath.IsAbs(rel) || !filepath.IsLocal(rel) {
		return "", fmt.Errorf("software: unsafe package path %q", rel)
	}
	return filepath.Join(dir, rel), nil
}

// UploadPackage stores an installer streamed from file and adds it to the
// organization's catalog as a private entry (ADR-0092). It needs
// software.manage on the organization and is audited. The file is hashed as
// it is written, checked against its installer type's signature, held to
// MaxPackageSize and kept once per hash (ADR-0119).
func (s *Service) UploadPackage(ctx context.Context, c access.Caller, org uuid.UUID, file io.Reader, meta PackageMeta) (*Entry, error) {
	if err := requireManage(c, org); err != nil {
		return nil, err
	}
	dir, err := s.packageDir()
	if err != nil {
		return nil, err
	}
	kind, err := meta.check()
	if err != nil {
		return nil, err
	}
	incoming := filepath.Join(dir, "incoming")
	if err := os.MkdirAll(incoming, 0o700); err != nil {
		return nil, err
	}
	out, err := os.CreateTemp(incoming, "upload-*")
	if err != nil {
		return nil, err
	}
	// The temporary file is gone once it has been moved to its place.
	defer func() {
		_ = out.Close()
		_ = os.Remove(out.Name())
	}()
	limit := int64(MaxPackageSize)
	if meta.OfficeODT {
		limit = MaxODTSize
	}
	size, sum, err := storeStream(out, file, kind, limit)
	if errors.Is(err, ErrPackageTooLarge) && meta.OfficeODT {
		err = apperr.Invalid("file", "The Office Deployment Tool is larger than 64 MB; Microsoft's is about 4 MB.")
	}
	if err == nil {
		err = out.Sync()
	}
	if err != nil {
		return nil, err
	}
	if size == 0 {
		return nil, apperr.Invalid("file", "The file is empty.")
	}
	if meta.SHA256 != "" && meta.SHA256 != sum {
		return nil, apperr.Invalid("sha256", "The file's SHA-256 is "+sum+", not the one you entered.")
	}
	if kind == agentproto.PackageMSIX {
		name, version, err := msixIdentity(out, size)
		if err != nil || !jobs.ValidPrivateName(name) {
			return nil, apperr.Invalid("file", "The file is not a valid .msix package: it has no readable manifest.")
		}
		meta.Identifier = name
		if meta.Version == "" && jobs.ValidVersion(version) {
			meta.Version = version
		}
	}
	set := installSettings{meta.InstallArgs, meta.UninstallRun, meta.DetectKind, meta.DetectValue}
	f := apperr.Fields{}
	set.check(f, kind, meta.Identifier)
	if err := f.Err(); err != nil {
		return nil, err
	}
	signerState, signerName := signerOf(kind, out, size)

	id := uuid.New()
	rel := path.Join("blobs", sum[:2], sum)
	dest, err := s.resolve(rel)
	if err != nil {
		return nil, err
	}
	var entry *Entry
	stored := false
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if err := lockFile(ctx, tx, rel); err != nil {
			return err
		}
		// The same bytes are already there, or these move into place.
		if st, err := os.Stat(dest); err != nil || st.Size() != size {
			if err := os.MkdirAll(filepath.Dir(dest), 0o700); err != nil {
				return err
			}
			if err := os.Rename(out.Name(), dest); err != nil {
				return err
			}
			stored = true
		}
		_, err := tx.Exec(ctx, `INSERT INTO software_catalog (id, organization_id, name, identifier, source, version_constraint, notes,
			enabled, file_path, file_size, sha256, installer_type, created_by, office_odt, install_args, uninstall_run, detect_kind,
			detect_value, signer_state, signer_name)
			VALUES ($1, $2, $3, $4, 'private', $5, $6, true, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18)`,
			id, org, meta.Name, meta.Identifier, meta.Version, meta.Notes, rel, size, sum, kind, c.Actor.ID, meta.OfficeODT,
			set.args, set.uninstall, set.detectKind, set.detectValue, signerState, signerName)
		if err != nil {
			if meta.OfficeODT && database.IsUniqueViolation(err) && strings.Contains(err.Error(), "software_catalog_one_odt") {
				return apperr.Conflict("odt_exists", "This organization already has an Office Deployment Tool uploaded. Delete it first.")
			}
			if database.IsForeignKeyViolation(err) {
				return apperr.Invalid("organizationId", "That organization does not exist.")
			}
			return duplicate(err)
		}
		if entry, err = scanEntry(tx.QueryRow(ctx, `SELECT `+entryColumns+` FROM software_catalog c WHERE c.id = $1`, id)); err != nil {
			return err
		}
		return s.auditEntry(ctx, tx, c, "software.package.upload", entry)
	})
	if err != nil {
		if stored {
			s.removeUnreferenced(ctx, rel)
		}
		return nil, err
	}
	return entry, nil
}

// DeletePackage removes a private package and, when no other entry has the
// same file, the file. It is refused while something deploys the package. It
// needs software.manage and is audited.
func (s *Service) DeletePackage(ctx context.Context, c access.Caller, id uuid.UUID) error {
	return s.remove(ctx, c, id, true)
}

// Package is an opened private package.
type Package struct {
	*os.File
	Entry *Entry
}

// open opens e's file and checks it is the size the catalog recorded.
func (s *Service) open(e *Entry) (*Package, error) {
	path, err := s.resolve(e.filePath)
	if err != nil {
		return nil, err
	}
	f, err := os.Open(path) //nolint:gosec // resolve keeps it under the packages directory
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, apperr.NotFound()
		}
		return nil, err
	}
	if st, err := f.Stat(); err != nil || st.Size() != e.FileSize {
		_ = f.Close()
		return nil, apperr.Conflict("package_file_changed", "The package's file is not the one that was uploaded.")
	}
	return &Package{File: f, Entry: e}, nil
}

// DownloadPackage opens a private package for a person: the console's
// download. It needs software.manage on the package's organization.
func (s *Service) DownloadPackage(ctx context.Context, c access.Caller, id uuid.UUID) (*Package, error) {
	e, err := s.GetEntry(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if e.Source != SourcePrivate {
		return nil, apperr.NotFound()
	}
	return s.open(e)
}

// ServePackage opens a private package for an authenticated agent (ADR-0092).
// The device must belong to the package's organization, the entry must be
// enabled and the device must have an unfinished run installing it
// (ADR-0119); anything else is not found, so an agent cannot tell another
// organization's packages from missing ones.
func (s *Service) ServePackage(ctx context.Context, deviceID, packageID uuid.UUID) (*Package, error) {
	var e *Entry
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var err error
		e, err = scanEntry(tx.QueryRow(ctx, `SELECT `+entryColumns+` FROM software_catalog c
			JOIN devices d ON d.organization_id = c.organization_id
			WHERE c.id = $1 AND d.id = $2 AND c.source = 'private' AND c.enabled AND EXISTS (
				SELECT 1 FROM job_runs r JOIN jobs j ON j.id = r.job_id
				WHERE r.device_id = d.id AND r.status IN ('sent', 'running') AND j.body = $3 AND j.params ->> 'packageId' = c.id::text)`,
			packageID, deviceID, agentproto.NativePrivateInstall))
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		return err
	})
	if err != nil {
		return nil, err
	}
	return s.open(e)
}

// OfficeODT opens an organization's uploaded Office Deployment Tool for an
// Office job (WP-O6): the file, its size and its SHA-256 as uploaded. ok is
// false when the organization has none, or it is disabled. The caller has
// already been checked against the devices it targets.
func (s *Service) OfficeODT(ctx context.Context, org uuid.UUID) (file io.ReadCloser, size int64, sum string, ok bool, err error) {
	var e *Entry
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var qerr error
		e, qerr = scanEntry(tx.QueryRow(ctx, `SELECT `+entryColumns+` FROM software_catalog c
			WHERE c.organization_id = $1 AND c.office_odt AND c.enabled`, org))
		return qerr
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, 0, "", false, nil
	}
	if err != nil {
		return nil, 0, "", false, err
	}
	pkg, err := s.open(e)
	if err != nil {
		return nil, 0, "", false, err
	}
	return pkg, e.FileSize, e.SHA256, true, nil
}
