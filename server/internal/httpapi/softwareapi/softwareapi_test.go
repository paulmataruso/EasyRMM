package softwareapi

import (
	"bytes"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// body builds a multipart upload from parts in order: name, filename ("" for
// a field) and content.
func body(t *testing.T, parts ...[3]string) (*bytes.Buffer, string) {
	t.Helper()
	var b bytes.Buffer
	w := multipart.NewWriter(&b)
	for _, p := range parts {
		var err error
		if p[1] != "" {
			var pw interface{ Write([]byte) (int, error) }
			pw, err = w.CreateFormFile(p[0], p[1])
			if err == nil {
				_, err = pw.Write([]byte(p[2]))
			}
		} else {
			err = w.WriteField(p[0], p[2])
		}
		if err != nil {
			t.Fatal(err)
		}
	}
	_ = w.Close()
	return &b, w.FormDataContentType()
}

func upload(t *testing.T, contentType string, b *bytes.Buffer) *httpapi.Error {
	t.Helper()
	r := httptest.NewRequest(http.MethodPost, "/api/v1/software/packages", b)
	r.Header.Set("Content-Type", contentType)
	err := (&API{}).uploadPackage(httptest.NewRecorder(), r)
	switch e := err.(type) {
	case *httpapi.Error:
		return e
	case *apperr.Error:
		// A validation problem is mapped to 422 by the response writer.
		if e.Kind == apperr.KindInvalid {
			return &httpapi.Error{Status: http.StatusUnprocessableEntity}
		}
	}
	t.Fatalf("error %T %v", err, err)
	return nil
}

func TestUploadRefusesMalformedRequests(t *testing.T) {
	if e := upload(t, "application/json", bytes.NewBufferString("{}")); e.Status != http.StatusUnsupportedMediaType {
		t.Errorf("JSON body: %d", e.Status)
	}
	for name, parts := range map[string][][3]string{
		"no file":             {{"metadata", "", `{}`}},
		"file before details": {{"file", "a.deb", "!<arch>\n"}, {"metadata", "", `{}`}},
		"bad details":         {{"metadata", "", `not json`}, {"file", "a.deb", "!<arch>\n"}},
	} {
		b, ct := body(t, parts...)
		if e := upload(t, ct, b); e.Status != http.StatusUnprocessableEntity {
			t.Errorf("%s: %d", name, e.Status)
		}
	}
}
