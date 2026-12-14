package splash

// Layout is where the window puts each block, in device-independent pixels
// (96 DPI). The text blocks have no fixed height: the caller measures them
// with the font and width they are drawn in, and the blocks below follow, so
// no text is clipped at any DPI or with any length. It has no Windows
// dependency so that the arithmetic is tested everywhere.
type Layout struct {
	DetailY, DetailH int
	// LabelY is the "Your session code" label, or the input's label; CodeY
	// is the code, InputY the text box. Each is 0 when not shown.
	LabelY, CodeY, InputY int
	NoticeY, NoticeH      int
	ButtonY               int
	ClientH               int
}

// Fixed sizes of the blocks that do not wrap.
const (
	layoutDetailY  = 184
	layoutMinH     = 430
	layoutMargin   = 24
	layoutButtonH  = 34
	layoutGap      = 8
	layoutLabelH   = 16
	layoutCodeH    = 40
	layoutInputH   = 28
	layoutMinBlock = 20
)

// ComputeLayout stacks the blocks of v under the detail text, which is
// detailH tall, and the notice, noticeH tall (0 when there is none). The
// window is never shorter than 430 and grows when the content needs it.
func ComputeLayout(v View, detailH, noticeH int) Layout {
	l := Layout{DetailY: layoutDetailY, DetailH: max(detailH, layoutMinBlock)}
	y := l.DetailY + l.DetailH + layoutGap
	switch {
	case v.Input != "":
		l.LabelY = y
		l.InputY = y + layoutLabelH + 2
		y = l.InputY + layoutInputH + layoutGap
	case v.Code != "":
		l.LabelY = y
		l.CodeY = y + layoutLabelH
		y = l.CodeY + layoutCodeH + layoutGap
	}
	if v.Notice != "" {
		l.NoticeY, l.NoticeH = y, max(noticeH, layoutLabelH)
		y += l.NoticeH + layoutGap
	}
	l.ClientH = max(layoutMinH, y+layoutGap+layoutButtonH+layoutMargin)
	l.ButtonY = l.ClientH - layoutMargin - layoutButtonH
	return l
}
