package pkgindex

import (
	"archive/zip"
	"context"
	"database/sql"
	"errors"
	"io"
	"net/url"
	"os"

	_ "modernc.org/sqlite" // reads the winget source's SQLite index, in pure Go
)

// wingetSourceURL is the winget community source, version 2 of its format: an
// MSIX holding Public/index.db, whose "packages" table has one row per package
// (id, name, moniker, latest_version). Version 1 of the format is
// source.msix, which only winget clients older than 1.8 need. Both files were
// checked on the live host (see docs/notes/feat-pkg-index.md).
const wingetSourceURL = "https://cdn.winget.microsoft.com/cache/source2.msix"

const (
	wingetIndexName = "Public/index.db"
	maxWingetDB     = 256 << 20
)

// fetchWinget downloads the source if it changed and reads its packages.
func (f *fetcher) fetchWinget(ctx context.Context, prev map[string]string) (rows []Row, validators map[string]string, err error) {
	etag := ""
	if prev != nil {
		etag = prev["etag"]
	}
	u := wingetSourceURL
	if f.wingetURL != "" {
		u = f.wingetURL
	}
	return f.fetchWingetFrom(ctx, u, etag)
}

func (f *fetcher) fetchWingetFrom(ctx context.Context, rawURL, etag string) ([]Row, map[string]string, error) {
	if _, err := url.Parse(rawURL); err != nil {
		return nil, nil, err
	}
	path, newETag, err := f.getFile(ctx, rawURL, etag)
	if err != nil {
		return nil, nil, err
	}
	defer func() { _ = os.Remove(path) }()
	db, err := extractWingetIndex(path)
	if err != nil {
		return nil, nil, err
	}
	defer func() { _ = os.Remove(db) }()
	rows, err := readWingetIndex(ctx, db)
	if err != nil {
		return nil, nil, err
	}
	return rows, map[string]string{"etag": newETag}, nil
}

// extractWingetIndex copies Public/index.db out of the MSIX (a zip) to a new
// temporary file, at most maxWingetDB bytes of it.
func extractWingetIndex(msix string) (string, error) {
	zr, err := zip.OpenReader(msix)
	if err != nil {
		return "", errors.New("the winget source is not a valid package")
	}
	defer func() { _ = zr.Close() }()
	for _, zf := range zr.File {
		if zf.Name != wingetIndexName {
			continue
		}
		in, err := zf.Open()
		if err != nil {
			return "", errors.New("the winget source could not be opened")
		}
		defer func() { _ = in.Close() }()
		out, err := os.CreateTemp("", "easyrmm-winget-*.db")
		if err != nil {
			return "", errors.New("no space for the winget index")
		}
		if _, err := io.Copy(out, &limited{r: in, n: maxWingetDB}); err != nil {
			_ = out.Close()
			_ = os.Remove(out.Name())
			return "", err
		}
		if err := out.Close(); err != nil {
			_ = os.Remove(out.Name())
			return "", err
		}
		return out.Name(), nil
	}
	return "", errors.New("the winget source has no index")
}

// readWingetIndex reads the packages of an index.db of format 2.
func readWingetIndex(ctx context.Context, path string) ([]Row, error) {
	db, err := sql.Open("sqlite", (&url.URL{Scheme: "file", Opaque: path, RawQuery: "mode=ro&immutable=1"}).String())
	if err != nil {
		return nil, err
	}
	defer func() { _ = db.Close() }()
	var major string
	if err := db.QueryRowContext(ctx, `SELECT value FROM metadata WHERE name = 'majorVersion'`).Scan(&major); err != nil || major != "2" {
		return nil, errors.New("the winget source has a format this server does not read")
	}
	rs, err := db.QueryContext(ctx, `SELECT id, name, COALESCE(moniker, ''), latest_version FROM packages`)
	if err != nil {
		return nil, errors.New("the winget source has a format this server does not read")
	}
	defer func() { _ = rs.Close() }()
	var rows []Row
	for rs.Next() {
		var id, name, moniker, version string
		if err := rs.Scan(&id, &name, &moniker, &version); err != nil {
			return nil, err
		}
		id = clip(id, 200)
		if id == "" {
			continue
		}
		rows = append(rows, Row{ID: id, Name: clip(name, 200), Version: clip(version, 100), Extra: clip(moniker, 200)})
		if len(rows) > MaxRows {
			return nil, errors.New("the winget source is larger than the limit")
		}
	}
	if err := rs.Err(); err != nil {
		return nil, err
	}
	if len(rows) == 0 {
		return nil, errors.New("the winget source is empty")
	}
	return rows, nil
}
