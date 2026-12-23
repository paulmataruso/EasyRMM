package notify

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/addrpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// Slack and Microsoft Teams channels (ADR-0053, slice 5). Each is one
// sealed web address, which is a secret in itself: it is never shown back,
// never logged, and never part of an error. The message goes through the
// same transport and address policy as a generic webhook.

// Size budgets, under what Slack and Microsoft publish (50 blocks a message
// and 3,000 characters a text for Slack; about 28 KB a card for Teams).
const (
	slackMaxBlocks = 40
	slackMaxText   = 2500
	teamsMaxCard   = 24 << 10
)

const legacyTeams = "That is an old Office 365 connector address, which Microsoft has retired. In Teams, open the channel's Workflows menu, choose \"Post to a channel when a webhook request is received\" and paste the address it gives you."

// chatHostOK checks the address of a Slack or Teams channel against the
// forms their services use: Slack's incoming webhooks, and the Workflows
// (Power Automate) addresses of Teams. The retired Office 365 connector
// addresses of Teams are refused with a sentence of their own.
func chatHostOK(kind string, u *url.URL) error {
	host := strings.ToLower(strings.TrimSuffix(u.Hostname(), "."))
	if u.Port() != "" && u.Port() != "443" {
		return apperr.Invalid("url", "The web address must use the standard port.")
	}
	switch kind {
	case KindSlack:
		if host != "hooks.slack.com" && host != "hooks.slack-gov.com" {
			return apperr.Invalid("url", "A Slack address starts with https://hooks.slack.com/services/. Make one under Slack's Incoming Webhooks.")
		}
		if parts := strings.Split(strings.Trim(u.Path, "/"), "/"); len(parts) != 4 || parts[0] != "services" || parts[1] == "" || parts[2] == "" || parts[3] == "" {
			return apperr.Invalid("url", "A Slack address looks like https://hooks.slack.com/services/T000/B000/xxxx.")
		}
	case KindTeams:
		if host == "outlook.office.com" || host == "outlook.office365.com" || strings.HasSuffix(host, ".webhook.office.com") || host == "webhook.office.com" {
			return apperr.Invalid("url", legacyTeams)
		}
		if !strings.HasSuffix(host, ".logic.azure.com") && !strings.HasSuffix(host, ".api.powerplatform.com") {
			return apperr.Invalid("url", "A Teams address is a Workflows address, on logic.azure.com or api.powerplatform.com. Make one with the Workflows app in Teams.")
		}
		if !strings.Contains(u.Path, "/workflows/") || !u.Query().Has("sig") {
			return apperr.Invalid("url", "That is not a Workflows webhook address: it has no workflow or no sig in it. Copy the whole address Workflows gives you.")
		}
	}
	return nil
}

// checkChatURL checks a Slack or Teams address: the rules of any webhook
// address (https, no credentials, never EasyRMM's own names) and then the
// forms of the service.
func (s *Service) checkChatURL(kind, raw string) (addrpolicy.Destination, error) {
	d, err := s.checkURL(raw)
	if err != nil {
		return d, err
	}
	if s.anyChatHost {
		return d, nil
	}
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return d, apperr.Invalid("url", "Enter a full web address.")
	}
	return d, chatHostOK(kind, u)
}

func (s *Service) sendChat(ctx context.Context, d *delivery, l *loaded) result {
	fail := func(msg string, status string) result {
		return result{err: msg, recips: map[string]recipientResult{webhookRecipient: {status: status, err: msg}}}
	}
	rawURL, err := s.sealer.Open(l.sealedURL, urlAD(d.channel))
	if err != nil {
		return fail("EasyRMM could not open the channel's sealed web address.", StatusPending)
	}
	var m Message
	if err := json.Unmarshal(d.message, &m); err != nil {
		return fail("The message could not be read.", StatusFailed)
	}
	l.authority = s.chatCA
	var body []byte
	if l.kind == KindSlack {
		body, err = slackBody(m, s.consoleURL)
	} else {
		body, err = teamsBody(m, s.consoleURL)
	}
	if err != nil {
		return fail("The message could not be written.", StatusPending)
	}
	return s.postURL(ctx, d, l, string(rawURL), body, s.now(), func(*http.Request) {})
}

// chatDoc is a message made ready for a chat: EasyRMM's own words and values
// that are cleaned and defanged, as sentences under titles.
type chatDoc struct {
	title    string
	intro    string
	sections []docSection
	// alerts says the message is about alerts, so its link opens them.
	alerts bool
	// help says it is about help requests only, so its link opens those.
	help bool
}

func chatDocOf(m Message) chatDoc {
	doc := chatDoc{title: Defang(Clean(m.Subject, 150))}
	switch {
	case m.Digest != nil:
		doc.sections, doc.alerts, doc.help = m.Digest.sections(), true, m.Digest.onlyHelp()
		return doc
	case len(m.Alerts) > 0 || m.Outage != nil || m.Notice != nil:
		var lines []string
		for _, a := range m.Alerts {
			if a.Status == "resolved" && a.ResolvedAt != nil {
				lines = append(lines, alertLine(a, "resolved", *a.ResolvedAt))
			} else {
				lines = append(lines, alertLine(a, "opened", a.OpenedAt))
			}
		}
		if o := m.Outage; o != nil {
			if o.EndedAt != nil {
				lines = append(lines, fmt.Sprintf("%s is back online: %d of %d devices, at %s.", Defang(o.Site), o.Back, o.Devices, stamp(*o.EndedAt)))
			} else {
				lines = append(lines, fmt.Sprintf("%s: all %d devices offline since %s.", Defang(o.Site), o.Devices, stamp(o.StartedAt)))
			}
		}
		if n := m.Notice; n != nil && n.Detail != "" {
			lines = append(lines, Defang(Clean(n.Detail, 500)))
		}
		if len(lines) > 0 {
			doc.sections = []docSection{{Lines: lines}}
		}
		doc.alerts = len(m.Alerts) > 0 || m.Outage != nil
		doc.help = !doc.alerts && m.Notice != nil && m.Notice.Kind == helpNotice
		return doc
	}
	doc.intro = Defang(Clean(m.Summary, 500))
	return doc
}

func (c chatDoc) link(consoleURL string) (label, to string) {
	if consoleURL == "" {
		return "", ""
	}
	base := strings.TrimRight(consoleURL, "/")
	if c.help {
		return helpLinkLabel, base + helpLinkPath
	}
	if c.alerts {
		return "Open the alerts", base + "/alerts"
	}
	return "Open EasyRMM", base
}

func moreLine(n int) string { return fmt.Sprintf("…and %d more.", n) }

// slackEscape is what Slack asks of text it reads as markup: the fallback
// text, so that nothing in a name can link or mention (<!channel>).
func slackEscape(s string) string {
	return strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;").Replace(s)
}

func slackText(s string) map[string]any {
	return map[string]any{"type": "plain_text", "text": s, "emoji": false}
}

// slackBody makes a Block Kit message: a header, sections of plain text of
// at most 2,500 bytes each, at most 40 blocks in all, then "…and N more.".
func slackBody(m Message, consoleURL string) ([]byte, error) {
	doc := chatDocOf(m)
	type chunk struct {
		text  string
		lines int
	}
	var chunks []chunk
	if doc.intro != "" {
		chunks = append(chunks, chunk{text: doc.intro})
	}
	for _, sec := range doc.sections {
		cur, n := "", 0
		flush := func() {
			if cur != "" {
				chunks = append(chunks, chunk{text: cur, lines: n})
			}
			cur, n = "", 0
		}
		start := func() {
			if sec.Title != "" {
				cur = sec.Title + "\n"
			}
		}
		start()
		for _, ln := range sec.Lines {
			ln = clipBytes(ln, slackMaxText-len(sec.Title)-2)
			if cur != "" && len(cur)+len(ln) > slackMaxText {
				flush()
				start()
			}
			cur += ln + "\n"
			n++
		}
		flush()
	}
	label, to := doc.link(consoleURL)
	room := slackMaxBlocks - 1 // the header
	if to != "" {
		room--
	}
	room-- // "…and N more."
	blocks := []any{map[string]any{"type": "header", "text": slackText(clip(doc.title, 150))}}
	dropped := 0
	for i, c := range chunks {
		if i >= room {
			dropped += c.lines
			continue
		}
		blocks = append(blocks, map[string]any{"type": "section", "text": slackText(strings.TrimRight(c.text, "\n"))})
	}
	if dropped > 0 {
		blocks = append(blocks, map[string]any{"type": "section", "text": slackText(moreLine(dropped))})
	}
	if to != "" {
		blocks = append(blocks, map[string]any{"type": "actions", "elements": []any{
			map[string]any{"type": "button", "text": slackText(label), "url": to},
		}})
	}
	fallback := doc.title
	if doc.intro != "" {
		fallback += ": " + doc.intro
	}
	return json.Marshal(map[string]any{"text": slackEscape(fallback), "blocks": blocks})
}

func teamsRuns(lines []string) map[string]any {
	runs := make([]any, 0, len(lines))
	for _, ln := range lines {
		runs = append(runs, map[string]any{"type": "TextRun", "text": ln + "\n"})
	}
	return map[string]any{"type": "RichTextBlock", "inlines": runs, "spacing": "Small"}
}

// teamsBody makes the message a Workflows webhook takes: an Adaptive Card,
// with every value in a TextRun of a RichTextBlock, which Teams does not
// read as Markdown, at most 24 KB, then "…and N more.".
func teamsBody(m Message, consoleURL string) ([]byte, error) {
	doc := chatDocOf(m)
	body := []any{map[string]any{"type": "RichTextBlock", "inlines": []any{
		map[string]any{"type": "TextRun", "text": doc.title, "weight": "Bolder", "size": "Medium"},
	}}}
	size := len(doc.title) + 400
	if doc.intro != "" {
		body = append(body, teamsRuns([]string{doc.intro}))
		size += len(doc.intro) + 120
	}
	dropped := 0
	for _, sec := range doc.sections {
		var kept []string
		for _, ln := range sec.Lines {
			cost := len(ln) + 60
			if size+cost > teamsMaxCard-1024 {
				dropped++
				continue
			}
			size += cost
			kept = append(kept, ln)
		}
		if len(kept) == 0 {
			continue
		}
		if sec.Title != "" {
			body = append(body, map[string]any{"type": "TextBlock", "text": sec.Title, "weight": "Bolder", "wrap": true, "separator": true, "spacing": "Medium"})
		}
		body = append(body, teamsRuns(kept))
	}
	if dropped > 0 {
		body = append(body, map[string]any{"type": "TextBlock", "text": moreLine(dropped), "isSubtle": true, "wrap": true})
	}
	card := map[string]any{
		"$schema": "http://adaptivecards.io/schemas/adaptive-card.json",
		"type":    "AdaptiveCard", "version": "1.4", "body": body,
	}
	if label, to := doc.link(consoleURL); to != "" {
		card["actions"] = []any{map[string]any{"type": "Action.OpenUrl", "title": label, "url": to}}
	}
	return json.Marshal(map[string]any{"type": "message", "attachments": []any{
		map[string]any{"contentType": "application/vnd.microsoft.card.adaptive", "contentUrl": nil, "content": card},
	}})
}

// clipBytes clips s to at most n bytes at a character boundary.
func clipBytes(s string, n int) string {
	if len(s) <= n || n < 4 {
		return s
	}
	n -= len("…")
	for n > 0 && s[n]&0xC0 == 0x80 {
		n--
	}
	return s[:n] + "…"
}
