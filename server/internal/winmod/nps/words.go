package nps

import (
	"regexp"
	"strings"
)

// The NPS reason codes of events 6273, in short plain words after Microsoft's list ("NPS Reason Codes", Microsoft
// Learn). A code that is not here keeps the text the event itself carries.
var reasons = map[int]string{
	1:   "Network Policy Server had an internal error.",
	2:   "There are not enough access rights to process the request.",
	3:   "The request from the RADIUS client was malformed.",
	4:   "The global catalog could not be reached.",
	5:   "No domain controller of the account's domain could be reached.",
	6:   "Network Policy Server is unavailable.",
	7:   "The domain in the user name does not exist.",
	8:   "The user account does not exist.",
	9:   "A server extension discarded the request.",
	10:  "A server extension failed.",
	16:  "The user name or password was wrong.",
	17:  "Changing the password failed.",
	18:  "The sign-in method the computer used is not supported.",
	19:  "CHAP needs the account's password stored with reversible encryption, which it is not.",
	20:  "LAN Manager sign-in is not supported.",
	21:  "A server extension rejected the request.",
	22:  "No EAP type could be agreed with the computer.",
	23:  "An EAP error occurred; see the EAP logs on the server.",
	32:  "The server is not in a domain but the request named a domain user.",
	33:  "The user must change their password.",
	34:  "The account is disabled.",
	35:  "The account has expired.",
	36:  "The account is locked out.",
	37:  "The account may not sign in at this time of day.",
	38:  "An account restriction was not met, for example a blank password.",
	48:  "No network policy matched the request.",
	49:  "No connection request policy matched the request.",
	64:  "The account is locked out of remote access.",
	65:  "The account's dial-in setting denies network access.",
	66:  "The sign-in method is not allowed by the matching network policy.",
	67:  "The calling station does not match the account's caller ID setting.",
	68:  "The matching network policy does not allow access at this time.",
	69:  "The called number does not match the network policy.",
	70:  "The connection type (NAS port type) does not match the network policy.",
	72:  "The password has expired and the policy does not let the user change it.",
	73:  "The certificate is not marked for client authentication.",
	80:  "The accounting record could not be written.",
	96:  "The EAP sign-in timed out.",
	97:  "The request held a message that does not belong in this sign-in.",
	112: "The remote RADIUS server rejected the request.",
	113: "The remote RADIUS server group does not exist.",
	115: "The message is neither a connection nor an accounting request, so it was not forwarded.",
	116: "The request could not be sent to the remote RADIUS server.",
	117: "The remote RADIUS server did not answer in time.",
	118: "The remote RADIUS server sent a message that cannot be read.",
	256: "The certificate has been revoked.",
	257: "The certificate revocation list could not be checked: a component is missing.",
	258: "Whether the certificate is revoked could not be checked.",
	259: "The server that publishes the certificate revocation list is unavailable.",
	260: "The EAP message was altered on the way.",
	261: "Active Directory or the local accounts could not be reached.",
	262: "The message was incomplete and was discarded.",
	263: "The credentials received were incomplete.",
	264: "The clocks of the server and the computer do not agree.",
	265: "The certificate comes from an authority the server does not trust.",
	266: "The message was unexpected or badly formed.",
	267: "The certificate is not marked for client authentication.",
	268: "The certificate has expired.",
	269: "The server and the computer have no encryption method in common.",
	270: "The network policy requires a smart card.",
	271: "Network Policy Server was stopping or restarting.",
	272: "The certificate matches more than one account.",
	278: "The certificate has expired.",
	280: "The certificate was not issued by a valid authority.",
}

// The RADIUS NAS-Port-Type values (RFC 2865) a policy condition names by number.
var portTypes = map[string]string{
	"0": "Async (modem)", "1": "Sync", "2": "ISDN", "5": "Virtual (VPN)", "8": "X.25", "11": "SDSL", "12": "ADSL",
	"13": "ADSL", "14": "IDSL", "15": "Ethernet", "16": "xDSL", "17": "Cable", "18": "Wireless (other)",
	"19": "Wireless (Wi-Fi)",
}

// The words for the condition kinds and attributes NPS stores.
var conditionKinds = map[string]string{
	"USERNTGROUPS": "User group", "NTGROUPS": "Windows group", "MACHINENTGROUPS": "Computer group",
}

var attributeNames = map[string]string{
	"NAS-Port-Type": "NAS port type", "NAS-Identifier": "NAS identifier", "NAS-IP-Address": "NAS address",
	"NAS-IPv6-Address": "NAS IPv6 address", "Calling-Station-Id": "Calling station", "Called-Station-Id": "Called station",
	"User-Name": "User name", "Client-Friendly-Name": "RADIUS client name", "Client-IP-Address": "RADIUS client address",
	"Client-Vendor": "RADIUS client vendor", "MS-RAS-Vendor": "Remote access server vendor",
}

var (
	condition = regexp.MustCompile(`^([A-Z0-9_]+)\("(.*)"\)$`)
	allWeek   = "0 00:00-24:00; 1 00:00-24:00; 2 00:00-24:00; 3 00:00-24:00; 4 00:00-24:00; 5 00:00-24:00; 6 00:00-24:00"
)

// wordConditions rewrites NPS's stored conditions, such as MATCH("NAS-Port-Type=^5$"), into plain words. One it does
// not know is left as stored.
func wordConditions(list []string) {
	for i, c := range list {
		list[i] = plainCondition(c)
	}
}

func plainCondition(c string) string {
	m := condition.FindStringSubmatch(c)
	if m == nil {
		return c
	}
	kind, value := m[1], m[2]
	if label, ok := conditionKinds[kind]; ok {
		return label + ": " + strings.ReplaceAll(value, ";", " or ")
	}
	switch kind {
	case "TIMEOFDAY":
		if value == allWeek {
			return "Day and time: any"
		}
		return "Day and time: limited to set hours"
	case "MATCH":
		attr, pattern, ok := strings.Cut(value, "=")
		if !ok {
			return c
		}
		label := attributeNames[attr]
		if label == "" {
			label = attr
		}
		if attr == "NAS-Port-Type" {
			return label + ": " + portList(pattern)
		}
		if exact, found := strings.CutPrefix(pattern, "^"); found {
			if whole, end := strings.CutSuffix(exact, "$"); end {
				return label + ": " + whole
			}
		}
		return label + " matches " + pattern
	}
	return c
}

// portList words a pattern such as ^5$|^19$. Anything but whole numbers is shown as it is stored.
func portList(pattern string) string {
	parts := strings.Split(pattern, "|")
	for i, p := range parts {
		name, ok := portTypes[strings.TrimSuffix(strings.TrimPrefix(p, "^"), "$")]
		if !ok {
			return pattern
		}
		parts[i] = name
	}
	return strings.Join(parts, " or ")
}
