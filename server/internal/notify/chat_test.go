package notify

import (
	"encoding/json"
	"fmt"
	"net/url"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// why is the sentence a refusal gives for the address.
func why(err error) string {
	if ae, ok := apperr.As(err); ok {
		return ae.Fields["url"]
	}
	return ""
}

var chatAt = time.Date(2026, 12, 3, 10, 0, 0, 0, time.UTC)

func chatAlert(name, device string) AlertItem {
	return AlertItem{ID: uuid.New(), Name: name, Severity: "critical", Status: "open", Device: device, Site: "HQ", OpenedAt: chatAt}
}

func sameJSON(t *testing.T, got []byte, want string) {
	t.Helper()
	var g, w any
	if err := json.Unmarshal(got, &g); err != nil {
		t.Fatalf("not JSON: %v\n%s", err, got)
	}
	if err := json.Unmarshal([]byte(want), &w); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(g, w) {
		t.Fatalf("payload differs.\ngot:  %s\nwant: %s", got, want)
	}
}

const chatLine = "Critical: Disk almost full on evil[.]example[.]com at HQ, opened 2026-12-03 10:00 UTC."

func digestOf1() Message {
	d := &Digest{New: []AlertItem{chatAlert("Disk almost full", "evil.example.com")}}
	return Message{Subject: d.subjectLine(), Summary: d.subjectLine(), Digest: d}
}

func TestSlackDigestPayload(t *testing.T) {
	got, err := slackBody(digestOf1(), "https://rmm.example.com/")
	if err != nil {
		t.Fatal(err)
	}
	sameJSON(t, got, `{
	  "text": "EasyRMM alerts: 1 new",
	  "blocks": [
	    {"type": "header", "text": {"type": "plain_text", "text": "EasyRMM alerts: 1 new", "emoji": false}},
	    {"type": "section", "text": {"type": "plain_text", "text": "New alerts\n`+chatLine+`", "emoji": false}},
	    {"type": "actions", "elements": [{"type": "button", "text": {"type": "plain_text", "text": "Open the alerts", "emoji": false}, "url": "https://rmm.example.com/alerts"}]}
	  ]}`)
}

func TestSlackTestMessagePayload(t *testing.T) {
	got, err := slackBody(testMessage, "https://rmm.example.com")
	if err != nil {
		t.Fatal(err)
	}
	sameJSON(t, got, `{
	  "text": "EasyRMM test notification: This is a test notification from EasyRMM. If you are reading it, notifications to this channel work.",
	  "blocks": [
	    {"type": "header", "text": {"type": "plain_text", "text": "EasyRMM test notification", "emoji": false}},
	    {"type": "section", "text": {"type": "plain_text", "text": "This is a test notification from EasyRMM. If you are reading it, notifications to this channel work.", "emoji": false}},
	    {"type": "actions", "elements": [{"type": "button", "text": {"type": "plain_text", "text": "Open EasyRMM", "emoji": false}, "url": "https://rmm.example.com"}]}
	  ]}`)
}

func TestTeamsDigestPayload(t *testing.T) {
	got, err := teamsBody(digestOf1(), "https://rmm.example.com")
	if err != nil {
		t.Fatal(err)
	}
	sameJSON(t, got, `{
	  "type": "message",
	  "attachments": [{
	    "contentType": "application/vnd.microsoft.card.adaptive",
	    "contentUrl": null,
	    "content": {
	      "$schema": "http://adaptivecards.io/schemas/adaptive-card.json",
	      "type": "AdaptiveCard", "version": "1.4",
	      "body": [
	        {"type": "RichTextBlock", "inlines": [{"type": "TextRun", "text": "EasyRMM alerts: 1 new", "weight": "Bolder", "size": "Medium"}]},
	        {"type": "TextBlock", "text": "New alerts", "weight": "Bolder", "wrap": true, "separator": true, "spacing": "Medium"},
	        {"type": "RichTextBlock", "spacing": "Small", "inlines": [{"type": "TextRun", "text": "`+chatLine+`\n"}]}
	      ],
	      "actions": [{"type": "Action.OpenUrl", "title": "Open the alerts", "url": "https://rmm.example.com/alerts"}]
	    }
	  }]}`)
}

func TestTeamsTestMessagePayload(t *testing.T) {
	got, err := teamsBody(testMessage, "")
	if err != nil {
		t.Fatal(err)
	}
	sameJSON(t, got, `{
	  "type": "message",
	  "attachments": [{
	    "contentType": "application/vnd.microsoft.card.adaptive",
	    "contentUrl": null,
	    "content": {
	      "$schema": "http://adaptivecards.io/schemas/adaptive-card.json",
	      "type": "AdaptiveCard", "version": "1.4",
	      "body": [
	        {"type": "RichTextBlock", "inlines": [{"type": "TextRun", "text": "EasyRMM test notification", "weight": "Bolder", "size": "Medium"}]},
	        {"type": "RichTextBlock", "spacing": "Small", "inlines": [{"type": "TextRun", "text": "This is a test notification from EasyRMM. If you are reading it, notifications to this channel work.\n"}]}
	      ]
	    }
	  }]}`)
}

// Every message a webhook gets, a chat gets: a single event, an outage, a notice.
func TestChatRendersEveryKindOfMessage(t *testing.T) {
	end := chatAt.Add(time.Hour)
	resolved := chatAlert("CPU high", "SRV-02")
	resolved.Status, resolved.ResolvedAt = "resolved", &end
	msgs := map[string]Message{
		"alert":    {Subject: "Critical: Disk", Summary: "x", Alerts: []AlertItem{chatAlert("Disk", "SRV-01")}},
		"resolved": {Subject: "Resolved", Summary: "x", Alerts: []AlertItem{resolved}},
		"down":     {Subject: "Site HQ: all 3 devices offline", Outage: &OutageItem{Site: "HQ", Devices: 3, StartedAt: chatAt}},
		"up":       {Subject: "Site HQ is back online", Outage: &OutageItem{Site: "HQ", Devices: 3, Back: 3, StartedAt: chatAt, EndedAt: &end}},
		"notice":   {Subject: "Mail server failing", Summary: "x", Notice: &NoticeBody{Title: "Mail server failing", Detail: "It refused sign-in."}},
		"digest":   digestOf1(),
	}
	want := map[string]string{
		"alert":    "Critical: Disk on SRV-01 at HQ, opened 2026-12-03 10:00 UTC.",
		"resolved": "Critical: CPU high on SRV-02 at HQ, resolved 2026-12-03 11:00 UTC.",
		"down":     "HQ: all 3 devices offline since 2026-12-03 10:00 UTC.",
		"up":       "HQ is back online: 3 of 3 devices, at 2026-12-03 11:00 UTC.",
		"notice":   "It refused sign-in.",
		"digest":   chatLine,
	}
	for name, m := range msgs {
		for _, body := range []func(Message, string) ([]byte, error){slackBody, teamsBody} {
			b, err := body(m, "https://rmm.example.com")
			if err != nil {
				t.Fatal(err)
			}
			if !strings.Contains(string(b), want[name]) {
				t.Errorf("%s: %q missing from %s", name, want[name], b)
			}
		}
	}
}

// Values from agents and people can neither link, mention nor format.
func TestChatValuesCannotLinkMentionOrFormat(t *testing.T) {
	a := chatAlert("<!channel> *free* [pay](https://evil.example.com) @here", "www.evil.example.com")
	m := Message{Subject: "EasyRMM alerts: 1 new", Summary: "<!channel>", Digest: &Digest{New: []AlertItem{a}}}
	sb, _ := slackBody(m, "")
	var sl struct {
		Text   string `json:"text"`
		Blocks []struct {
			Type string `json:"type"`
			Text struct {
				Type string `json:"type"`
				Text string `json:"text"`
			} `json:"text"`
		} `json:"blocks"`
	}
	if err := json.Unmarshal(sb, &sl); err != nil {
		t.Fatal(err)
	}
	for _, b := range sl.Blocks {
		if b.Type == "section" && b.Text.Type != "plain_text" {
			t.Fatalf("a value is in a %s", b.Text.Type)
		}
	}
	for _, bad := range []string{"https://evil", "www.evil", "@here"} {
		if strings.Contains(string(sb), bad) {
			t.Errorf("slack: %q is linkable in %s", bad, sb)
		}
	}
	tb, _ := teamsBody(m, "")
	for _, bad := range []string{"https://evil", "www.evil", "@here"} {
		if strings.Contains(string(tb), bad) {
			t.Errorf("teams: %q is linkable in %s", bad, tb)
		}
	}
	// The values sit in TextRuns, never in a TextBlock, which Teams reads as Markdown.
	if strings.Contains(string(tb), "free") && strings.Contains(string(tb), `"TextBlock","text":"<!channel>`) {
		t.Fatal("a value is in a TextBlock")
	}
	// Slack's fallback text is escaped.
	fb, _ := slackBody(Message{Subject: "x", Summary: "<!channel> & co"}, "")
	var fbj struct {
		Text string `json:"text"`
	}
	_ = json.Unmarshal(fb, &fbj)
	if fbj.Text != "x: &lt;!channel&gt; &amp; co" {
		t.Fatalf("fallback not escaped: %s", fb)
	}
}

func TestChatSizeBudgets(t *testing.T) {
	d := &Digest{}
	for i := range 900 {
		d.New = append(d.New, chatAlert(fmt.Sprintf("Check number %d with a fairly long name to use up room", i), fmt.Sprintf("SRV-%04d", i)))
	}
	m := Message{Subject: d.subjectLine(), Summary: d.subjectLine(), Digest: d}

	sb, err := slackBody(m, "https://rmm.example.com")
	if err != nil {
		t.Fatal(err)
	}
	var sl struct {
		Blocks []struct {
			Text struct {
				Text string `json:"text"`
			} `json:"text"`
		} `json:"blocks"`
	}
	if err := json.Unmarshal(sb, &sl); err != nil {
		t.Fatal(err)
	}
	if len(sl.Blocks) > slackMaxBlocks {
		t.Fatalf("%d blocks", len(sl.Blocks))
	}
	for _, b := range sl.Blocks {
		if len(b.Text.Text) > slackMaxText {
			t.Fatalf("a text of %d bytes", len(b.Text.Text))
		}
	}
	if !strings.Contains(string(sb), "…and ") || !strings.Contains(string(sb), " more.") {
		t.Fatal("no \"and N more\"")
	}

	tb, err := teamsBody(m, "https://rmm.example.com")
	if err != nil {
		t.Fatal(err)
	}
	if len(tb) > teamsMaxCard {
		t.Fatalf("a card of %d bytes", len(tb))
	}
	if !strings.Contains(string(tb), "…and ") {
		t.Fatal("no \"and N more\"")
	}
}

func TestChatAddressForms(t *testing.T) {
	ok := map[string][]string{
		KindSlack: {"https://hooks.slack.com/services/T0123/B0456/abcDEF", "https://hooks.slack-gov.com/services/T0123/B0456/abc"},
		KindTeams: {
			"https://prod-12.westus.logic.azure.com:443/workflows/0123abcd/triggers/manual/paths/invoke?api-version=2016-06-01&sp=%2Ftriggers%2Fmanual%2Frun&sv=1.0&sig=SECRET",
			"https://default1234.5a.environment.api.powerplatform.com/powerautomate/automations/direct/workflows/0123abcd/triggers/manual/paths/invoke?api-version=1&sp=%2Ftriggers&sv=1.0&sig=SECRET",
		},
	}
	bad := map[string][]string{
		KindSlack: {
			"https://hooks.slack.com/triggers/T0123/B0456/abc", // Workflow Builder: no Block Kit
			"https://hooks.slack.com/services/T0123/B0456",
			"https://hooks.slack.com.evil.example/services/T0123/B0456/abc",
			"https://hooks.slack.com:8443/services/T0123/B0456/abc",
			"https://example.com/services/T0123/B0456/abc",
		},
		KindTeams: {
			"https://contoso.webhook.office.com/webhookb2/aaa@bbb/IncomingWebhook/ccc/ddd", // retired connector
			"https://outlook.office.com/webhook/aaa@bbb/IncomingWebhook/ccc/ddd",
			"https://prod-12.westus.logic.azure.com/workflows/0123abcd/triggers/manual/paths/invoke", // no sig
			"https://logic.azure.com.evil.example/workflows/0123/triggers/manual?sig=x",
			"https://example.com/workflows/0123/triggers/manual?sig=x",
		},
	}
	for kind, urls := range ok {
		for _, raw := range urls {
			u, _ := url.Parse(raw)
			if err := chatHostOK(kind, u); err != nil {
				t.Errorf("%s %s refused: %v", kind, raw, err)
			}
		}
	}
	for kind, urls := range bad {
		for _, raw := range urls {
			u, _ := url.Parse(raw)
			err := chatHostOK(kind, u)
			if err == nil {
				t.Errorf("%s %s accepted", kind, raw)
			} else if strings.Contains(why(err), "SECRET") || strings.Contains(why(err), "abc") {
				t.Errorf("the refusal echoes the address: %v", err)
			}
		}
	}
	u, _ := url.Parse(bad[KindTeams][0])
	if err := chatHostOK(KindTeams, u); err == nil || !strings.Contains(why(err), "retired") {
		t.Errorf("the retired form is not named: %v", err)
	}
}
