package splash

import "testing"

func TestComputeLayoutNeverOverlaps(t *testing.T) {
	for _, tc := range []struct {
		name    string
		v       View
		detailH int
		noteH   int
	}{
		{"short", View{Code: "ABC"}, 40, 0},
		{"long consent text", View{Code: "ABC"}, 160, 0},
		{"notice", View{Code: "ABC", Notice: "x"}, 60, 90},
		{"input", View{Input: "Code"}, 60, 0},
		{"huge", View{Code: "ABC", Notice: "x"}, 300, 200},
	} {
		l := ComputeLayout(tc.v, tc.detailH, tc.noteH)
		if l.ClientH < 430 {
			t.Errorf("%s: client %d", tc.name, l.ClientH)
		}
		bottom := l.DetailY + l.DetailH
		if tc.v.Code != "" {
			if l.LabelY < bottom {
				t.Errorf("%s: label %d overlaps detail ending %d", tc.name, l.LabelY, bottom)
			}
			bottom = l.CodeY + layoutCodeH
		}
		if tc.v.Input != "" {
			if l.LabelY < bottom || l.InputY < l.LabelY+layoutLabelH {
				t.Errorf("%s: input block %+v", tc.name, l)
			}
			bottom = l.InputY + layoutInputH
		}
		if tc.v.Notice != "" {
			if l.NoticeY < bottom || l.NoticeH < tc.noteH {
				t.Errorf("%s: notice %+v bottom %d", tc.name, l, bottom)
			}
			bottom = l.NoticeY + l.NoticeH
		}
		if l.ButtonY < bottom || l.ButtonY+layoutButtonH+layoutMargin != l.ClientH {
			t.Errorf("%s: buttons %d under content ending %d, client %d", tc.name, l.ButtonY, bottom, l.ClientH)
		}
	}
}

func TestComputeLayoutKeepsTheOldSizeForShortText(t *testing.T) {
	if l := ComputeLayout(View{Code: "ABC"}, 40, 0); l.ClientH != 430 || l.ButtonY != 372 {
		t.Errorf("%+v", l)
	}
}
