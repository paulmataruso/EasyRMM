package main

import (
	"bytes"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestReadFramesTakesOctetCountedMessages(t *testing.T) {
	var got []string
	in := "11 hello world5 a b c"
	if err := readFrames(strings.NewReader(in), func(m string) { got = append(got, m) }); err != nil {
		t.Fatal(err)
	}
	if len(got) != 2 || got[0] != "hello world" || got[1] != "a b c" {
		t.Fatalf("%q", got)
	}
}

func TestReadFramesRefusesWhatIsNotAFrame(t *testing.T) {
	for _, in := range []string{"x hello", "0 ", "99999999 a", fmt.Sprintf("%d a", maxFrame+1), "10 short"} {
		if err := readFrames(strings.NewReader(in), func(string) {}); err == nil {
			t.Errorf("%q was taken", in)
		}
	}
}

// text is what the record holds, read under its lock: the connections write
// while the test looks.
func (r *record) text() string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.w.(*bytes.Buffer).String()
}

func TestSyslogReceiverRecordsEachMessageOnItsOwnLine(t *testing.T) {
	var buf bytes.Buffer
	rec := &record{w: &buf}
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = l.Close() }()
	go serveSyslog(l, rec)
	c, err := net.Dial("tcp", l.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.Write([]byte("9 line one\n11 line two!!!")); err != nil {
		t.Fatal(err)
	}
	_ = c.Close()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) && strings.Count(rec.text(), "\n") < 2 {
		time.Sleep(10 * time.Millisecond)
	}
	got := rec.text()
	if lines := strings.Split(strings.TrimSpace(got), "\n"); len(lines) < 2 || lines[0] != "line one " || !strings.HasPrefix(lines[1], "line two!!!") {
		t.Fatalf("%q", got)
	}
}

func TestWebhookReceiverCountsABurst(t *testing.T) {
	var buf bytes.Buffer
	srv := httptest.NewServer(webhookHandler(&record{w: &buf}))
	defer srv.Close()
	var wg sync.WaitGroup
	for i := range 50 {
		wg.Go(func() {
			resp, err := http.Post(srv.URL, "application/json", strings.NewReader(fmt.Sprintf(`{"n":%d}`, i)))
			if err != nil {
				t.Error(err)
				return
			}
			_ = resp.Body.Close()
			if resp.StatusCode != http.StatusOK {
				t.Errorf("status %d", resp.StatusCode)
			}
		})
	}
	wg.Wait()
	if n := strings.Count(buf.String(), "\n"); n != 50 {
		t.Fatalf("%d lines, want 50", n)
	}
}
