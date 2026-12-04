package qadirect

import (
	"errors"
	"strings"
	"testing"
)

func TestValidName(t *testing.T) {
	for _, ok := range []string{"report.pdf", "a b.txt", "Ünï.docx", "x"} {
		if err := ValidName(ok); err != nil {
			t.Errorf("%q: %v", ok, err)
		}
	}
	for _, bad := range []string{"", ".", "..", "a/b", `a\b`, "C:x", "a*b", "x.", "x ", " x", "con", "NUL.txt", "com1", "LPT9.log", "a\x00b", "a\nb", strings.Repeat("a", 121), "\xff"} {
		if err := ValidName(bad); !errors.Is(err, ErrFile) {
			t.Errorf("%q: %v", bad, err)
		}
	}
	if err := ValidName("com10"); err != nil {
		t.Errorf("com10 is a file name: %v", err)
	}
}

func TestCheckClipboardAndFiles(t *testing.T) {
	big := append([]byte{TypeClipSet}, make([]byte, MaxClip+1)...)
	cases := []struct {
		name string
		from Direction
		msg  []byte
		want error
	}{
		{"clip out", FromRunner, append([]byte{TypeClip}, "hello"...), nil},
		{"clip in", FromViewer, append([]byte{TypeClipSet}, "hello"...), nil},
		{"clip in the wrong way", FromViewer, append([]byte{TypeClip}, "x"...), ErrType},
		{"clip too big", FromViewer, big, ErrTooBig},
		{"clip not text", FromViewer, []byte{TypeClipSet, 0xff, 0xfe}, ErrBadStruct},
		{"cursor", FromRunner, []byte{TypeCursor, '{', '}'}, nil},
		{"file ack", FromRunner, []byte{TypeFileAck, '{', '}'}, nil},
		{"file from runner", FromRunner, EncodeFile(FileEnd, 1, nil), ErrType},
		{"begin", FromViewer, EncodeFileBegin(FileStart{ID: 1, Name: "a.txt", Size: 5}), nil},
		{"begin with a path", FromViewer, EncodeFileBegin(FileStart{ID: 1, Name: "../a.txt", Size: 5}), ErrFile},
		{"begin too large", FromViewer, EncodeFileBegin(FileStart{ID: 1, Name: "a", Size: MaxFileSize + 1}), ErrFile},
		{"begin negative", FromViewer, EncodeFileBegin(FileStart{ID: 1, Name: "a", Size: -1}), ErrFile},
		{"begin garbage", FromViewer, []byte{TypeFile, FileBegin, 'x'}, ErrBadStruct},
		{"chunk", FromViewer, EncodeFile(FileChunk, 1, []byte("data")), nil},
		{"chunk too big", FromViewer, EncodeFile(FileChunk, 1, make([]byte, MaxChunk+1)), ErrTooBig},
		{"chunk short", FromViewer, []byte{TypeFile, FileChunk, 0}, ErrBadStruct},
		{"end", FromViewer, EncodeFile(FileEnd, 1, nil), nil},
		{"end with data", FromViewer, EncodeFile(FileEnd, 1, []byte("x")), ErrBadStruct},
		{"unknown op", FromViewer, []byte{TypeFile, 9, 0, 0, 0, 0}, ErrBadStruct},
		{"tiny", FromViewer, []byte{TypeFile}, ErrBadStruct},
	}
	for _, c := range cases {
		if err := Check(c.from, c.msg); !errors.Is(err, c.want) {
			t.Errorf("%s: %v, want %v", c.name, err, c.want)
		}
	}
}

func TestMeterFile(t *testing.T) {
	var m Meter
	step := func(msg []byte) (*Done, error) { return m.ViewerMessage(msg) }
	if _, err := step(EncodeFileBegin(FileStart{ID: 7, Name: "a.txt", Size: 6})); err != nil {
		t.Fatal(err)
	}
	if _, err := step(EncodeFile(FileChunk, 7, []byte("abc"))); err != nil {
		t.Fatal(err)
	}
	if _, err := step(EncodeFile(FileChunk, 7, []byte("def"))); err != nil {
		t.Fatal(err)
	}
	d, err := step(EncodeFile(FileEnd, 7, nil))
	if err != nil || d == nil || d.Name != "a.txt" || d.Bytes != 6 {
		t.Fatalf("%+v %v", d, err)
	}
	if m.Files != 1 || m.FileBytes != 6 {
		t.Fatalf("%d files, %d bytes", m.Files, m.FileBytes)
	}
	if _, err := step(EncodeFile(FileChunk, 7, []byte("x"))); !errors.Is(err, ErrFile) {
		t.Fatalf("data after the end: %v", err)
	}
}

func TestMeterLimits(t *testing.T) {
	var m Meter
	_, _ = m.ViewerMessage(EncodeFileBegin(FileStart{ID: 1, Name: "a", Size: 2}))
	if _, err := m.ViewerMessage(EncodeFileBegin(FileStart{ID: 1, Name: "b", Size: 2})); !errors.Is(err, ErrFile) {
		t.Errorf("the same id twice: %v", err)
	}
	if _, err := m.ViewerMessage(EncodeFile(FileChunk, 1, []byte("abc"))); !errors.Is(err, ErrFile) {
		t.Errorf("more than the size: %v", err)
	}
	if d, err := m.ViewerMessage(EncodeFile(FileAbort, 1, nil)); err != nil || d != nil {
		t.Errorf("abort: %v %v", d, err)
	}

	// Four at once is the most; the fifth is refused.
	m = Meter{}
	for i := uint32(1); i <= 4; i++ {
		if _, err := m.ViewerMessage(EncodeFileBegin(FileStart{ID: i, Name: "f", Size: 1})); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := m.ViewerMessage(EncodeFileBegin(FileStart{ID: 5, Name: "f", Size: 1})); !errors.Is(err, ErrFile) {
		t.Errorf("five at once: %v", err)
	}

	// The session's byte ceiling.
	m = Meter{}
	for i := uint32(0); i < MaxSessionBytes/MaxFileSize; i++ {
		_, _ = m.ViewerMessage(EncodeFileBegin(FileStart{ID: i, Name: "f", Size: MaxFileSize}))
		_, _ = m.ViewerMessage(EncodeFile(FileAbort, i, nil))
	}
	if _, err := m.ViewerMessage(EncodeFileBegin(FileStart{ID: 99, Name: "f", Size: 1})); !errors.Is(err, ErrFile) {
		t.Errorf("over the session's bytes: %v", err)
	}

	// The session's file count.
	m = Meter{}
	for i := uint32(0); i < MaxSessionFiles; i++ {
		_, _ = m.ViewerMessage(EncodeFileBegin(FileStart{ID: i, Name: "f", Size: 1}))
		_, _ = m.ViewerMessage(EncodeFile(FileAbort, i, nil))
	}
	if _, err := m.ViewerMessage(EncodeFileBegin(FileStart{ID: 99, Name: "f", Size: 1})); !errors.Is(err, ErrFile) {
		t.Errorf("over the session's files: %v", err)
	}
	if _, err := m.ViewerMessage(EncodeFile(FileEnd, 12345, nil)); !errors.Is(err, ErrFile) {
		t.Errorf("end of a file never begun: %v", err)
	}
}

func TestMeterIgnoresShortMessages(t *testing.T) {
	var m Meter
	if _, err := m.ViewerMessage(nil); !errors.Is(err, ErrEmpty) {
		t.Errorf("%v", err)
	}
	if _, err := m.ViewerMessage([]byte{TypeFile}); !errors.Is(err, ErrBadStruct) {
		t.Errorf("%v", err)
	}
	if a := m.RunnerMessage(nil); a != nil {
		t.Error("an empty message was an ack")
	}
}

func TestMeterClipboard(t *testing.T) {
	var m Meter
	if d, err := m.ViewerMessage(append([]byte{TypeClipSet}, "abc"...)); d != nil || err != nil {
		t.Fatal(d, err)
	}
	m.RunnerMessage(append([]byte{TypeClip}, "de"...))
	m.RunnerMessage([]byte{TypeFrame})
	if _, err := m.ViewerMessage([]byte{TypeInput}); err != nil {
		t.Fatal(err)
	}
	if m.ClipIn != 1 || m.ClipOut != 1 || m.ClipBytes != 5 {
		t.Fatalf("%d %d %d", m.ClipIn, m.ClipOut, m.ClipBytes)
	}
}

func TestMeterAcks(t *testing.T) {
	var m Meter
	_, _ = m.ViewerMessage(EncodeFileBegin(FileStart{ID: 3, Name: "a.txt", Size: 2}))
	_, _ = m.ViewerMessage(EncodeFile(FileChunk, 3, []byte("ab")))
	_, _ = m.ViewerMessage(EncodeFile(FileEnd, 3, nil))
	ack := func(body string) []byte { return append([]byte{TypeFileAck}, body...) }
	a := m.RunnerMessage(ack(`{"id":3,"state":"saved"}`))
	if a == nil || a.Name != "a.txt" || a.Bytes != 2 || a.State != "saved" {
		t.Fatalf("%+v", a)
	}
	if a := m.RunnerMessage(ack("x")); a != nil {
		t.Fatal("garbage was an ack")
	}
	if a := m.RunnerMessage(ack(`{"id":3,"state":"saved"}`)); a != nil {
		t.Fatal("a second answer about the same file was audited again")
	}
	if a := m.RunnerMessage(ack(`{"id":99,"state":"refused"}`)); a != nil {
		t.Fatal("an answer about a file that was never sent was audited")
	}
	tot := m.Totals()
	if tot["files"] != 1 || tot["fileBytes"] != int64(2) {
		t.Fatalf("%v", tot)
	}
}

func TestFileID(t *testing.T) {
	if id, ok := FileID(EncodeFile(FileEnd, 0xdeadbeef, nil)); !ok || id != 0xdeadbeef {
		t.Fatal(id, ok)
	}
	if _, ok := FileID([]byte{TypeFile}); ok {
		t.Fatal("short")
	}
}

func FuzzMeter(f *testing.F) {
	f.Add(EncodeFileBegin(FileStart{ID: 1, Name: "a", Size: 3}))
	f.Add(EncodeFile(FileChunk, 1, []byte("abc")))
	f.Add(EncodeFile(FileEnd, 1, nil))
	f.Fuzz(func(t *testing.T, b []byte) {
		if Check(FromViewer, b) != nil {
			return
		}
		var m Meter
		_, _ = m.ViewerMessage(b)
	})
}
