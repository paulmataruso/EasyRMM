package agentapi

import (
	"context"
	"net/http"
	"strconv"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// Wallpapers serves an agent its organization's wallpaper design (ADR-0142);
// *wallpaper.Service does.
type Wallpapers interface {
	DeviceDesign(ctx context.Context, device, design uuid.UUID) ([]byte, error)
	DevicePicture(ctx context.Context, device uuid.UUID, sha string) ([]byte, error)
}

// WithWallpapers serves designs at agentproto.PathWallpaperDesign. Without it
// the routes answer 404.
func (a *API) WithWallpapers(w Wallpapers) *API {
	a.wallpapers = w
	return a
}

func (a *API) wallpaperDesign(w http.ResponseWriter, r *http.Request, d *agents.Device, _ []byte) error {
	id, err := uuid.Parse(r.PathValue("id"))
	if err != nil || a.wallpapers == nil || d.Retired {
		return httpapi.ErrNotFound
	}
	b, err := a.wallpapers.DeviceDesign(r.Context(), d.ID, id)
	return writeWallpaper(w, "application/json", b, err)
}

func (a *API) wallpaperAsset(w http.ResponseWriter, r *http.Request, d *agents.Device, _ []byte) error {
	if a.wallpapers == nil || d.Retired {
		return httpapi.ErrNotFound
	}
	b, err := a.wallpapers.DevicePicture(r.Context(), d.ID, r.PathValue("sha"))
	return writeWallpaper(w, "application/octet-stream", b, err)
}

func writeWallpaper(w http.ResponseWriter, contentType string, b []byte, err error) error {
	if err != nil {
		return err
	}
	w.Header().Set("Content-Type", contentType)
	w.Header().Set("Content-Length", strconv.Itoa(len(b)))
	_, _ = w.Write(b) //nolint:gosec // what the server stored, served with nosniff
	return nil
}
