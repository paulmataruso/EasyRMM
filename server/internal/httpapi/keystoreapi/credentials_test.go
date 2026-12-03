package keystoreapi

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestAppendJSONStringRoundTrips(t *testing.T) {
	for _, s := range []string{
		"plain", `qu"ote\back`, "line\nbreak\r\ttab", "<script>&</script>", "nul\x00and\x1funit\x7f", "ünïcødé 漢字 😀", "", strings.Repeat("a", 1000),
	} {
		b := appendJSONString(nil, []byte(s))
		var got string
		if err := json.Unmarshal(b, &got); err != nil || got != s {
			t.Errorf("%q came back as %q (%v) from %s", s, got, err, b)
		}
		if strings.ContainsAny(string(b), "<>&") {
			t.Errorf("%q leaves markup characters in %s", s, b)
		}
	}
}
