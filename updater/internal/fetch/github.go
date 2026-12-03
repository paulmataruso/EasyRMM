package fetch

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"

	"github.com/paulmataruso/easyrmm/updater/internal/release"
)

// GitHub is the repository's GitHub releases: the release list from the
// API, the files from their download links. No sign-in: the repository is
// public, and the list is asked for at most once an hour.
type GitHub struct {
	// API is https://api.github.com, Download https://github.com.
	API, Download string
	// Repository is owner/name.
	Repository string
	Client     *http.Client
}

// NewGitHub is this repository's releases on github.com.
func NewGitHub(client *http.Client) *GitHub {
	return &GitHub{API: "https://api.github.com", Download: "https://github.com", Repository: release.Repository, Client: client}
}

// ghRelease is one release of the API's list.
type ghRelease struct {
	Tag   string `json:"tag_name"`
	Draft bool   `json:"draft"`
	Body  string `json:"body"`
}

func (g *GitHub) list(ctx context.Context) ([]ghRelease, error) {
	resp, err := get(ctx, g.Client, g.API+"/repos/"+g.Repository+"/releases?per_page=100", http.Header{
		"Accept":               {"application/vnd.github+json"},
		"X-Github-Api-Version": {"2022-11-28"},
	})
	if err != nil {
		return nil, fmt.Errorf("listing releases: %w", err)
	}
	defer resp.Body.Close()
	body, err := readAll(resp.Body, maxIndexBytes, "the release list")
	if err != nil {
		return nil, err
	}
	var list []ghRelease
	if err := json.Unmarshal(body, &list); err != nil {
		return nil, fmt.Errorf("the release list is not what GitHub returns: %w", err)
	}
	return list, nil
}

// version is the release's version, when its tag has the release form;
// drafts and other tags (EasyPatch's old releases) are not versions.
func (r ghRelease) version() (release.Version, bool) {
	rest, ok := strings.CutPrefix(r.Tag, "easyrmm-")
	if r.Draft || !ok {
		return release.Version{}, false
	}
	v, err := release.ParseVersion(rest)
	if err != nil || v.Kind() == release.KindEdge {
		return release.Version{}, false
	}
	return v, true
}

// Versions lists the published releases and release candidates whose tags
// have the release form.
func (g *GitHub) Versions(ctx context.Context) ([]release.Version, error) {
	list, err := g.list(ctx)
	if err != nil {
		return nil, err
	}
	var vs []release.Version
	for _, r := range list {
		if v, ok := r.version(); ok {
			vs = append(vs, v)
		}
	}
	return vs, nil
}

// Notes returns the release notes by version. They are whatever the
// release's page says: text for people, never trusted for anything else.
func (g *GitHub) Notes(ctx context.Context) (map[string]string, error) {
	list, err := g.list(ctx)
	if err != nil {
		return nil, err
	}
	out := map[string]string{}
	for _, r := range list {
		if v, ok := r.version(); ok {
			out[v.String()] = r.Body
		}
	}
	return out, nil
}

func (g *GitHub) file(ctx context.Context, v release.Version, name string) (*http.Response, error) {
	if v.Kind() == release.KindEdge {
		return nil, fmt.Errorf("%s is an edge build, which has no GitHub release", v)
	}
	return get(ctx, g.Client, g.Download+"/"+g.Repository+"/releases/download/"+v.Tag()+"/"+name, nil)
}

// Manifest downloads the release's manifest and its attestation.
func (g *GitHub) Manifest(ctx context.Context, v release.Version) ([]byte, []byte, error) {
	var out [2][]byte
	for i, f := range []struct {
		name  string
		limit int64
	}{{manifestName(v), release.MaxManifestBytes}, {attestationName(v), release.MaxSigstoreBundleBytes}} {
		resp, err := g.file(ctx, v, f.name)
		if err != nil {
			return nil, nil, err
		}
		out[i], err = readAll(resp.Body, f.limit, f.name)
		_ = resp.Body.Close()
		if err != nil {
			return nil, nil, err
		}
	}
	return out[0], out[1], nil
}

// Bundle downloads the release's deployment bundle.
func (g *GitHub) Bundle(ctx context.Context, v release.Version, w io.Writer) error {
	resp, err := g.file(ctx, v, bundleName(v))
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	return copyLimited(w, resp.Body, MaxBundleBytes, bundleName(v))
}
