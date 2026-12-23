package warranty

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"time"
)

// Vendors with a lookup service. HP has none that EasyRMM may use.
const (
	VendorDell   = "dell"
	VendorLenovo = "lenovo"
	VendorHP     = "hp"
)

// hpReason is why HP computers are not looked up.
const hpReason = "HP has no warranty service EasyRMM may use: its licensed tools and API are not used. Enter the date by hand."

// The services (ADR-0118 cites where each is described).
const (
	dellTokenURL    = "https://apigtwb2c.us.dell.com/auth/oauth/v2/token" //nolint:gosec // an address, not a credential
	dellWarrantyURL = "https://apigtwb2c.us.dell.com/PROD/sbil/eapi/v5/asset-entitlements"
	lenovoURL       = "https://supportapi.lenovo.com/v2.5/warranty"
	// dellBatch is the most service tags one Dell request carries.
	dellBatch   = 50
	maxResponse = 4 << 20
)

// hosts is the whole list of hosts a lookup may reach.
var hosts = map[string]bool{"apigtwb2c.us.dell.com": true, "supportapi.lenovo.com": true}

// errAuth is a credential the service refused; errBusy its rate limit.
var (
	errAuth = errors.New("the service refused the credentials")
	errBusy = errors.New("the service asked to slow down")
)

// Entitlement is what a service said of one serial number.
type Entitlement struct {
	// Found is false when the service does not know the serial.
	Found        bool
	Start, End   time.Time
	Shipped      time.Time
	ServiceLevel string
}

type credentials struct{ clientID, secret string }

func (s *Service) do(req *http.Request, into any) error {
	if s.host != nil {
		if !s.host(req.URL.Hostname()) {
			return errors.New("a host outside the fixed list was named")
		}
	} else if req.URL.Scheme != "https" || req.URL.Port() != "" || !hosts[req.URL.Hostname()] {
		return errors.New("a host outside the fixed list was named")
	}
	cl, err := s.client()
	if err != nil {
		return errors.New("the network policy refused the request")
	}
	req.Header.Set("User-Agent", "EasyRMM")
	req.Header.Set("Accept", "application/json")
	resp, err := cl.Do(req)
	if err != nil {
		return errors.New("the service could not be reached")
	}
	defer func() { _ = resp.Body.Close() }()
	switch {
	case resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden:
		return errAuth
	case resp.StatusCode == http.StatusTooManyRequests:
		return errBusy
	case resp.StatusCode != http.StatusOK:
		return fmt.Errorf("the service answered %d", resp.StatusCode)
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, maxResponse))
	if err != nil || json.Unmarshal(b, into) != nil {
		return errors.New("the service's answer could not be read")
	}
	return nil
}

// dellToken signs in with the OAuth client credentials grant.
func (s *Service) dellToken(ctx context.Context, c credentials) (string, error) {
	form := url.Values{"grant_type": {"client_credentials"}, "client_id": {c.clientID}, "client_secret": {c.secret}}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, s.dellTokenURL, strings.NewReader(form.Encode()))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	var out struct {
		Token string `json:"access_token"`
	}
	if err := s.do(req, &out); err != nil {
		return "", err
	}
	if out.Token == "" {
		return "", errAuth
	}
	return out.Token, nil
}

// dell looks up at most dellBatch service tags; the answer is keyed by the
// upper-cased tag. A tag the service leaves out is not found.
func (s *Service) dell(ctx context.Context, token string, tags []string) (map[string]Entitlement, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, s.dellURL+"?"+url.Values{"servicetags": {strings.Join(tags, ",")}}.Encode(), nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+token)
	var list []struct {
		Tag          string `json:"serviceTag"`
		Invalid      bool   `json:"invalid"`
		Shipped      string `json:"shipDate"`
		Entitlements []struct {
			Start   string `json:"startDate"`
			End     string `json:"endDate"`
			Service string `json:"serviceLevelDescription"`
		} `json:"entitlements"`
	}
	if err := s.do(req, &list); err != nil {
		return nil, err
	}
	out := make(map[string]Entitlement, len(list))
	for _, a := range list {
		var e Entitlement
		e.Shipped = parseDate(a.Shipped)
		for _, t := range a.Entitlements {
			start, end := parseDate(t.Start), parseDate(t.End)
			if !start.IsZero() && (e.Start.IsZero() || start.Before(e.Start)) {
				e.Start = start
			}
			if end.After(e.End) {
				e.End, e.ServiceLevel = end, t.Service
			}
		}
		e.Found = !a.Invalid && !e.End.IsZero()
		out[strings.ToUpper(a.Tag)] = e
	}
	return out, nil
}

type lenovoAnswer struct {
	Serial    string `json:"Serial"`
	Shipped   string `json:"Shipped"`
	ErrorCode int    `json:"ErrorCode"`
	Warranty  []struct {
		Start string `json:"Start"`
		End   string `json:"End"`
		Name  string `json:"Name"`
	} `json:"Warranty"`
}

// lenovo looks up one serial number; the service answers one object, or a
// list when it knows the serial for more than one product.
func (s *Service) lenovo(ctx context.Context, c credentials, serial string) (Entitlement, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, s.lenovoURL+"?"+url.Values{"Serial": {serial}}.Encode(), nil)
	if err != nil {
		return Entitlement{}, err
	}
	req.Header.Set("ClientID", c.secret)
	var raw json.RawMessage
	if err := s.do(req, &raw); err != nil {
		return Entitlement{}, err
	}
	var list []lenovoAnswer
	if json.Unmarshal(raw, &list) != nil {
		var one lenovoAnswer
		if json.Unmarshal(raw, &one) != nil {
			return Entitlement{}, errors.New("the service's answer could not be read")
		}
		list = []lenovoAnswer{one}
	}
	var e Entitlement
	for _, a := range list {
		if d := parseDate(a.Shipped); !d.IsZero() {
			e.Shipped = d
		}
		for _, w := range a.Warranty {
			start, end := parseDate(w.Start), parseDate(w.End)
			if !start.IsZero() && (e.Start.IsZero() || start.Before(e.Start)) {
				e.Start = start
			}
			if end.After(e.End) {
				e.End, e.ServiceLevel = end, w.Name
			}
		}
	}
	e.Found = !e.End.IsZero()
	return e, nil
}

// parseDate reads the day of a timestamp, zero when it is not one. Year 1
// and other placeholders count as none.
func parseDate(s string) time.Time {
	if len(s) < len(time.DateOnly) {
		return time.Time{}
	}
	t, err := time.Parse(time.DateOnly, s[:len(time.DateOnly)])
	if err != nil || t.Year() < 1990 {
		return time.Time{}
	}
	return t
}

// vendorOf names the maker whose lookup a manufacturer's computer takes,
// empty when none.
func vendorOf(makerKey string) string {
	for _, v := range []struct {
		vendor string
		makers []string
	}{
		{VendorDell, []string{"dell", "alienware"}},
		{VendorLenovo, []string{"lenovo"}},
		{VendorHP, []string{"hp", "hpe"}},
	} {
		if slices.Contains(v.makers, makerKey) {
			return v.vendor
		}
	}
	return ""
}
