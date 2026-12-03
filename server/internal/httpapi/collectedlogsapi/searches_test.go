package collectedlogsapi

import "testing"

func TestCSVCellsDoNotRunInASpreadsheet(t *testing.T) {
	for in, want := range map[string]string{
		"":             "",
		"plain":        "plain",
		"=1+1":         "'=1+1",
		"+cmd":         "'+cmd",
		"-2":           "'-2",
		"@SUM(A1)":     "'@SUM(A1)",
		"\tx":          "'\tx",
		"\rx":          "'\rx",
		"a=b":          "a=b",
		"10:00 - done": "10:00 - done",
	} {
		if got := CSVCell(in); got != want {
			t.Errorf("%q: %q, want %q", in, got, want)
		}
	}
}

func TestPairsAreByName(t *testing.T) {
	if got := pairs(map[string]string{"b": "2", "a": "1"}); got != "a=1; b=2" {
		t.Fatal(got)
	}
	if pairs(nil) != "" {
		t.Fatal("pairs of nothing")
	}
}
