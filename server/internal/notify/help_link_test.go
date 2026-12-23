package notify

import "testing"

func TestAHelpRequestLinksToTheHelpRequests(t *testing.T) {
	help := &Digest{Notices: []NoticeBody{{Kind: helpNotice, Title: "Help request H-1 from PC"}}}
	mixed := &Digest{Notices: []NoticeBody{{Kind: helpNotice}, {Kind: "agent_removed"}}}
	for _, c := range []struct {
		name string
		m    Message
		want string
	}{
		{"one notice", Message{Notice: &help.Notices[0]}, "https://rmm.test/help-requests"},
		{"a digest of them", Message{Digest: help}, "https://rmm.test/help-requests"},
		{"with something else", Message{Digest: mixed}, "https://rmm.test/alerts"},
	} {
		if _, got := chatDocOf(c.m).link("https://rmm.test/"); got != c.want {
			t.Errorf("%s: chat links to %s", c.name, got)
		}
	}
	if got := help.letter("https://rmm.test").Link.URL; got != "https://rmm.test/help-requests" {
		t.Errorf("email links to %s", got)
	}
	if got := mixed.letter("https://rmm.test").Link.URL; got != "https://rmm.test/alerts" {
		t.Errorf("a mixed email links to %s", got)
	}
}
