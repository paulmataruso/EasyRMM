package relay

import (
	"context"
	"errors"
	"net/netip"
	"strconv"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// RDPFile builds the .rdp file for the operator's own mstsc (plan section 4.5): the host's address, port 2179, the VM's
// ID as the pre-connection string, and no password or token. It is proven with real mstsc only, as an owner step.
func RDPFile(address, vmID, username string) ([]byte, error) {
	id, ok := normGUID(vmID)
	if !ok {
		return nil, errors.New("not a VM ID")
	}
	if !hostLiteral(address) {
		return nil, errors.New("not an address")
	}
	if strings.ContainsAny(username, "\r\n\x00") || len(username) > maxUserLen {
		return nil, errors.New("not a user name")
	}
	lines := []string{
		"full address:s:" + address,
		"server port:i:" + strconv.Itoa(hvaccess.ConsolePort),
		"pcb:s:" + id,
		// The console is VMMS, not a Remote Desktop server: mstsc must not negotiate a security layer (RDP, TLS or CredSSP) before
		// the pre-connection blob. Source: the reverse-engineered mstsc recipe for VMConnect, https://gpotter2.github.io/blog/hyperv-video
		// (full address, pcb, server port 2179, negotiate security layer 0). Not proven with real mstsc; that is an owner step.
		"negotiate security layer:i:0",
		"prompt for credentials:i:1",
	}
	if username != "" {
		lines = append(lines, "username:s:"+username)
	}
	return []byte(strings.Join(lines, "\r\n") + "\r\n"), nil
}

// hostLiteral allows an IP address or a host name made of letters, digits, dots and dashes.
func hostLiteral(s string) bool {
	if s == "" || len(s) > 253 {
		return false
	}
	if _, err := netip.ParseAddr(s); err == nil {
		return !strings.Contains(s, "%")
	}
	for _, r := range s {
		if (r < 'a' || r > 'z') && (r < 'A' || r > 'Z') && (r < '0' || r > '9') && r != '.' && r != '-' {
			return false
		}
	}
	return true
}

// ConsoleRDPFile checks the caller as an open of a console does (hyperv.console, the host's and the linked guest's remote
// desktop right, the VM reachable), audits the download and returns the file and a name for it.
func (s *Service) ConsoleRDPFile(ctx context.Context, c access.Caller, hostID uuid.UUID, vmID, address, username string) ([]byte, string, error) {
	id, ok := normGUID(vmID)
	if !ok {
		return nil, "", apperr.Invalid("vmId", "Send the virtual machine's ID.")
	}
	body, err := RDPFile(address, id, username)
	if err != nil {
		return nil, "", apperr.Invalid("address", "Use one of the host's addresses and a plain account name.")
	}
	h, err := s.host(ctx, c, hostID)
	if err != nil {
		return nil, "", err
	}
	v, _, _, code, err := s.authorize(ctx, c, h, hvaccess.KindConsole, id)
	if err != nil {
		if code != "" {
			s.denied(ctx, c, h, hvaccess.KindConsole, id, code, nil)
		}
		return nil, "", err
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		x := &Session{OrganizationID: h.org, SiteID: h.site, DeviceID: h.id, VMID: id, VMName: v.name, Kind: hvaccess.KindConsole, CredentialMode: "none"}
		return s.writeAudit(ctx, tx, c.Actor, hvaccess.AuditConsoleRDPFile, audit.Success, x, h.name, map[string]any{"address": address})
	})
	return body, safeFileName(v.name), err
}

// safeFileName makes a VM's name into the name of the file to save.
func safeFileName(name string) string {
	var b strings.Builder
	for _, r := range name {
		if r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || r == '-' || r == '_' || r == '.' {
			b.WriteRune(r)
		} else {
			b.WriteRune('_')
		}
	}
	out := strings.Trim(b.String(), "._")
	if out == "" {
		out = "console"
	}
	return out + ".rdp"
}
