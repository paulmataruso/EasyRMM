package qadirect

import (
	"bytes"
	"errors"
	"testing"
)

func TestFrameRoundTrip(t *testing.T) {
	in := Frame{Monitor: 1, X: 10, Y: 20, W: 640, H: 480, Codec: CodecJPEG, Data: []byte{0xff, 0xd8, 1, 2, 3}}
	out, err := DecodeFrame(EncodeFrame(in))
	if err != nil {
		t.Fatal(err)
	}
	if out.Monitor != 1 || out.X != 10 || out.Y != 20 || out.W != 640 || out.H != 480 || !bytes.Equal(out.Data, in.Data) {
		t.Fatalf("%+v", out)
	}
}

func TestCheckDirections(t *testing.T) {
	frame := EncodeFrame(Frame{W: 1, H: 1, Data: []byte{1}})
	cases := []struct {
		name string
		from Direction
		msg  []byte
		want error
	}{
		{"runner frame", FromRunner, frame, nil},
		{"runner hello", FromRunner, []byte{TypeHello, '{', '}'}, nil},
		{"runner control", FromRunner, []byte{TypeControl, '{', '}'}, nil},
		{"viewer input", FromViewer, []byte{TypeInput, '{', '}'}, nil},
		{"viewer control", FromViewer, []byte{TypeViewer, '{', '}'}, nil},
		{"viewer sends a frame", FromViewer, frame, ErrType},
		{"viewer sends a hello", FromViewer, []byte{TypeHello, '{', '}'}, ErrType},
		{"runner sends input", FromRunner, []byte{TypeInput, '{', '}'}, ErrType},
		{"runner sends viewer control", FromRunner, []byte{TypeViewer, '{', '}'}, ErrType},
		{"unknown type", FromRunner, []byte{99, 1}, ErrType},
		{"empty", FromViewer, nil, ErrEmpty},
		{"big input", FromViewer, append([]byte{TypeInput}, make([]byte, MaxSmall)...), ErrTooBig},
		{"big frame", FromRunner, append(append([]byte{}, frame...), make([]byte, MaxFrame)...), ErrTooBig},
		{"short frame", FromRunner, []byte{TypeFrame, 0, 0, 0}, ErrBadFrame},
		{"zero-size frame", FromRunner, EncodeFrame(Frame{Data: []byte{1}}), ErrBadFrame},
		{"frame off the desktop", FromRunner, EncodeFrame(Frame{X: 16000, W: 1000, H: 1, Data: []byte{1}}), ErrBadFrame},
		{"unknown codec", FromRunner, EncodeFrame(Frame{W: 1, H: 1, Codec: 9, Data: []byte{1}}), ErrBadFrame},
	}
	for _, c := range cases {
		if err := Check(c.from, c.msg); !errors.Is(err, c.want) {
			t.Errorf("%s: %v, want %v", c.name, err, c.want)
		}
	}
}

// The framing parser takes whatever the network gives it: it must not panic.
func FuzzCheck(f *testing.F) {
	f.Add([]byte{TypeFrame, 0, 0, 0, 0, 0, 1, 0, 1, 0, 1, 2})
	f.Add([]byte{TypeInput, '{', '}'})
	f.Add([]byte{})
	f.Fuzz(func(t *testing.T, b []byte) {
		_ = Check(FromRunner, b)
		_ = Check(FromViewer, b)
	})
}
