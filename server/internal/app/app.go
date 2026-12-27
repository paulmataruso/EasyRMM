// Package app assembles the server: database, services, HTTP routes, the
// TLS edge, the health endpoint and background maintenance.
package app

import (
	"context"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/mail"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/agentchannel"
	"github.com/paulmataruso/easyrmm/server/internal/agentfiles"
	"github.com/paulmataruso/easyrmm/server/internal/agentlogs"
	"github.com/paulmataruso/easyrmm/server/internal/agentprotection"
	"github.com/paulmataruso/easyrmm/server/internal/agentreach"
	"github.com/paulmataruso/easyrmm/server/internal/agentrestart"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/agentsettings"
	"github.com/paulmataruso/easyrmm/server/internal/apikeys"
	"github.com/paulmataruso/easyrmm/server/internal/assets"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auditfwd"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/automation"
	"github.com/paulmataruso/easyrmm/server/internal/bmc"
	"github.com/paulmataruso/easyrmm/server/internal/cabackups"
	"github.com/paulmataruso/easyrmm/server/internal/capture"
	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/compliance"
	calerts "github.com/paulmataruso/easyrmm/server/internal/compliance/alerts"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/assess"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/content"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/engine"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/fix"
	"github.com/paulmataruso/easyrmm/server/internal/config"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/defenderlog"
	"github.com/paulmataruso/easyrmm/server/internal/devicecounts"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/diskselftest"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/easypatch"
	"github.com/paulmataruso/easyrmm/server/internal/enginecreds"
	"github.com/paulmataruso/easyrmm/server/internal/fwpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/hardware"
	"github.com/paulmataruso/easyrmm/server/internal/helpdesk"
	"github.com/paulmataruso/easyrmm/server/internal/hostwatchdog"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/adapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/agentapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/agentfilesapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/agentlogsapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/agentprotectionapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/agentrestartapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/agentsettingsapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/agentupdatesapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/alertsapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/apikeyapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/assetsapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/auditapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/auditfwdapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/authapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/automationapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/backupapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/bmcapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/cabackupsapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/captureapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/changesapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/collectedlogsapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/complianceapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/defenderapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/devicesapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/diskselftestapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/docsapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/easypatchapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/enrollapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/firewallapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/fwcatalogapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/fwpolicyapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/gpoapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/hardwareapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/helpapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/hypervapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/incidentapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/inventoryapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/jobkeyapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/jobsapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/keystoreapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/linuxfwapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/linuxsshapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/logsettingsapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/mailserverapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/modreadapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/modulesapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/namemoveapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/notifyapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/ntpapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/postureapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/quickassistapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/rdgwapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/rdpcredsapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/remoteapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/removalapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/repairsapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/reportsapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/scheduleapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/searchapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/serverlogapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/softwareapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/sshkeysapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/ssoapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/tenancyapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/tlsaddnameapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/tlsapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/tlsdnsapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/tlsmoveapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/tlstrustapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/trmmimportapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/updaterapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/usersapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/wallpaperapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/warrantyapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/winutilapi"
	hvops "github.com/paulmataruso/easyrmm/server/internal/hyperv"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv/agentinstall"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv/relay"
	"github.com/paulmataruso/easyrmm/server/internal/inventory"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/linuxfw"
	"github.com/paulmataruso/easyrmm/server/internal/logdetect"
	"github.com/paulmataruso/easyrmm/server/internal/logsettings"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
	"github.com/paulmataruso/easyrmm/server/internal/mailer"
	"github.com/paulmataruso/easyrmm/server/internal/mailserver"
	"github.com/paulmataruso/easyrmm/server/internal/meshcentral"
	"github.com/paulmataruso/easyrmm/server/internal/modsnap"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
	"github.com/paulmataruso/easyrmm/server/internal/namemoves"
	"github.com/paulmataruso/easyrmm/server/internal/notify"
	"github.com/paulmataruso/easyrmm/server/internal/ntpfleet"
	"github.com/paulmataruso/easyrmm/server/internal/office"
	"github.com/paulmataruso/easyrmm/server/internal/officepayload"
	"github.com/paulmataruso/easyrmm/server/internal/pkgindex"
	"github.com/paulmataruso/easyrmm/server/internal/pkgmanagers"
	"github.com/paulmataruso/easyrmm/server/internal/pkgsearch"
	"github.com/paulmataruso/easyrmm/server/internal/pki"
	"github.com/paulmataruso/easyrmm/server/internal/posture"
	"github.com/paulmataruso/easyrmm/server/internal/quickassist"
	"github.com/paulmataruso/easyrmm/server/internal/rdpcreds"
	"github.com/paulmataruso/easyrmm/server/internal/recovery"
	"github.com/paulmataruso/easyrmm/server/internal/remote"
	"github.com/paulmataruso/easyrmm/server/internal/reports"
	"github.com/paulmataruso/easyrmm/server/internal/reportsched"
	"github.com/paulmataruso/easyrmm/server/internal/schedule"
	"github.com/paulmataruso/easyrmm/server/internal/scriptlib"
	"github.com/paulmataruso/easyrmm/server/internal/search"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/serverenv"
	"github.com/paulmataruso/easyrmm/server/internal/serverlog"
	"github.com/paulmataruso/easyrmm/server/internal/software"
	"github.com/paulmataruso/easyrmm/server/internal/sshkeys"
	"github.com/paulmataruso/easyrmm/server/internal/sso"
	"github.com/paulmataruso/easyrmm/server/internal/tenancy"
	"github.com/paulmataruso/easyrmm/server/internal/tlsaddname"
	"github.com/paulmataruso/easyrmm/server/internal/tlsauthority"
	"github.com/paulmataruso/easyrmm/server/internal/tlscert"
	"github.com/paulmataruso/easyrmm/server/internal/tlsdns"
	"github.com/paulmataruso/easyrmm/server/internal/tlsmove"
	"github.com/paulmataruso/easyrmm/server/internal/tlstrust"
	"github.com/paulmataruso/easyrmm/server/internal/trmmimport"
	"github.com/paulmataruso/easyrmm/server/internal/updater"
	"github.com/paulmataruso/easyrmm/server/internal/users"
	"github.com/paulmataruso/easyrmm/server/internal/wallpaper"
	"github.com/paulmataruso/easyrmm/server/internal/warranty"
	"github.com/paulmataruso/easyrmm/server/internal/webui"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/activedirectory"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/adaccount"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/backup"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/bitlocker"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/defender"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/domainmember"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/firewall"
	winfwpolicy "github.com/paulmataruso/easyrmm/server/internal/winmod/firewall/policy"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/grouppolicy"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/grouppolicy/gpowire"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv"
	hvswitchchange "github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/network/switchchange"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/laps"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/linuxssh"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/ntp"
	remotemod "github.com/paulmataruso/easyrmm/server/internal/winmod/remote"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/roles"
	winrmmod "github.com/paulmataruso/easyrmm/server/internal/winmod/winrm"
	"github.com/paulmataruso/easyrmm/server/internal/winutil"
)

// Version is set at build time with -ldflags.
var Version = "dev"

// builtinScripts is the script library this build ships with (ADR-0094),
// which Run writes to the scripts table. The package's tests start the
// server with a library of their own.
var builtinScripts = scriptlib.Scripts

// NewLogger builds the process logger from configuration.
func NewLogger(format, level string) *slog.Logger {
	var lv slog.Level
	_ = lv.UnmarshalText([]byte(level))
	opts := &slog.HandlerOptions{Level: lv}
	if format == "text" {
		return slog.New(slog.NewTextHandler(os.Stderr, opts))
	}
	return slog.New(slog.NewJSONHandler(os.Stderr, opts))
}

// Deps are the assembled services, exposed for tests.
type Deps struct {
	DB       *database.DB
	Audit    *audit.Logger
	Auth     *auth.Service
	Sessions *httpapi.Sessions
	Tenancy  *tenancy.Service
	// Docs keeps the customer record's contacts and places (ADR-0066).
	Docs *docs.Service
	// Assets keeps the asset record (ADR-0066, slice 2).
	Assets  *assets.Service
	Users   *users.Service
	Setup   *usersapi.Setup
	Devices *devices.Service
	Agents  *agents.Service
	// JobKeys is the ring of job keys (ADR-0057).
	JobKeys *jobkeys.Ring
	// AgentFiles is the hash list of everything installed (ADR-0070).
	AgentFiles *agentfiles.Service
	// Jobs is the script library and job delivery (ADR-0017).
	Jobs *jobs.Service
	// Schedule is scheduled script jobs (feature 11).
	Schedule *schedule.Service
	// Changes is the record of revertible changes to computers.
	Changes  *changes.Service
	FwPolicy *fwpolicy.Service
	// NTP keeps the time policies of the fleet and brings computers back to them (ADR-0086, amendment 1).
	NTP *ntpfleet.Service
	// LinuxFirewall manages Linux computers' firewalls (ADR-0090).
	LinuxFirewall *linuxfw.Service
	// DiskSelfTest starts drive self-tests (ADR-0065, slice 7).
	DiskSelfTest *diskselftest.Service
	// WinUtil applies, undoes and checks the items of the pinned WinUtil catalog (ADR-0109).
	WinUtil *winutil.Service
	// Capture runs packet captures and keeps their files (ADR-0110); Viewer relays the console's requests to sharkd.
	Capture *capture.Service
	Viewer  *capture.Viewer
	// AgentRestart restarts a device's agent.
	AgentRestart *agentrestart.Service
	// Inventory stores devices' inventory and metrics (ADR-0018).
	Inventory *inventory.Service
	// Hardware stores devices' disk health (ADR-0065).
	Hardware *hardware.Service
	// BMC keeps the sites' management controllers and what their reader read (ADR-0098).
	BMC *bmc.Service
	// Compliance is the compliance engine: control library, packs and scans
	// (ADR-0078).
	Compliance *engine.Service
	// ComplianceFix is the compliance fix queue (ADR-0078, slice C2).
	ComplianceFix *fix.Service
	// ComplianceAssess is the assessment workspace (ADR-0078, slice C5).
	ComplianceAssess *assess.Service
	// Posture is endpoint security posture (ADR-0082), and ComplianceAlerts the
	// two compliance alerts.
	Posture          *posture.Service
	ComplianceAlerts *calerts.Service
	// AgentLogs stores agents' log records (ADR-0069).
	AgentLogs *agentlogs.Service
	// ServerLog is the server's own log as the console shows it (ADR-0124).
	ServerLog *serverlog.Store
	// LogStore is the log store (ADR-0060); nil without EASYRMM_LOGS_DATABASE_URL
	// or when its pool could not be made.
	LogStore *logstore.Store
	// Modules is the Windows management framework: roles and toggles
	// (ADR-0073).
	Modules *modules.Service
	// AgentChannel is the agents' WebSocket channel; off unless
	// EASYRMM_AGENT_CHANNEL is on (ADR-0059).
	AgentChannel *agentchannel.Hub
	// Monitoring evaluates alert policies and keeps alerts (ADR-0019).
	Monitoring *monitoring.Service
	// HyperV keeps the Hyper-V operations' records, holds and alerts (ADR-0099 section 14).
	HyperV *hvops.Service
	// HyperVGuests keeps the links between a host's virtual machines and EasyRMM computers (ADR-0099 section 7).
	HyperVGuests *hvops.Guests
	// CABackups keeps the certificate authority's backup policies, backups and restores (ADR-0103).
	CABackups *cabackups.Service
	// ModSnap keeps the Windows modules' snapshots (ADR-0073).
	ModSnap         *modsnap.Service
	GroupPolicy     *grouppolicy.Service
	ActiveDirectory *activedirectory.Service
	// DefenderLog stores the Defender events agents send (ADR-0074).
	DefenderLog *defenderlog.Store
	// Recovery repairs agents that stopped working (ADR-0069).
	Recovery *recovery.Service
	// Automation keeps workflows; AutomationEngine runs them when events
	// happen (ADR-0093).
	Automation       *automation.Service
	AutomationEngine *automation.Engine
	// Reports reads devices, software and alerts into tables (ADR-0029).
	Reports *reports.Service
	// ReportSched mails scheduled reports.
	ReportSched  *reportsched.Scheduler
	DeviceCounts *devicecounts.Recorder
	// Software is the software catalog and its policies (ADR-0028).
	Software *software.Service
	AuditFwd *auditfwd.Service
	// AuditRestore ends the audit log's restricted state (ADR-0062).
	AuditRestore *auditRestorer
	// Mail is the mail server: .env's or the console's, its limits and
	// account mail (ADR-0053).
	Mail *mailserver.Service
	// EasyPatch connects patching to an EasyPatch server (ADR-0030).
	EasyPatch *easypatch.Service
	// SSO is single sign-on with OpenID Connect (ADR-0034).
	SSO *sso.Service
	// AgentBuilds are the agent binaries the server hands out.
	AgentBuilds *agents.Builds
	// PKI is the internal certificate authority, for addresses no public CA
	// can certify (ADR-0016); nil when no address uses it.
	PKI *pki.Authority

	// Remote access; nil when it is disabled.
	Mesh        *meshcentral.Client
	Remote      *remote.Service
	Gateway     *remote.Gateway
	MeshSecrets *remote.Secrets
	// RemoteKeys replaces MeshCentral's keys from the console (ADR-0057).
	RemoteKeys *remote.Replacer
	// RDPCreds keeps the RDP credentials people save per device (ADR-0079).
	RDPCreds *rdpcreds.Service
	// HyperVRelay runs the Hyper-V VM console and RDP through a host (ADR-0104).
	HyperVRelay *relay.Service
	// HyperVInstall runs the one-click install of the EasyRMM agent into a Hyper-V virtual machine (ADR-0104).
	HyperVInstall *agentinstall.Service
	// QuickAssist is ad-hoc support sessions (ADR-0080).
	QuickAssist *quickassist.Service
	// Keystore stores the recovery keys agents escrow and has the keystore
	// process check them (ADR-0081); it holds no key.
	Keystore *keystore.Service
	// SSHKeys is the organization's SSH key library (ADR-0102).
	SSHKeys *sshkeys.Service
	// LinuxSSH is the Linux SSH module's server side: its keys, changes and the library's deployer (ADR-0102).
	LinuxSSH *linuxssh.Service
	// AgentSettings holds what operators set for agents (ADR-0058).
	AgentSettings *agentsettings.Service
	// AgentProtection holds the Windows tamper protection of each organization (ADR-0116).
	AgentProtection *agentprotection.Service
	// Helpdesk is Get help (ADR-0121).
	Helpdesk *helpdesk.Service
	// LogSettings are the server's log settings: retention, mode, quotas.
	LogSettings *logsettings.Service
	// TLSTrust asks agents to verify the certificate chains the edge serves
	// and keeps their answers (ADR-0055, slice 5b1).
	TLSTrust *tlstrust.Service
	// Notify is the one notification sender: channels, the outbox, notices
	// (ADR-0053).
	Notify *notify.Service
	// OfficeFeed is the cached Office release feed (ADR-0105).
	OfficeFeed *office.Feed
	// PkgIndex is the server's own package index for the package picker (ADR-0112).
	PkgIndex *pkgindex.Service
	Warranty *warranty.Service
	// Wallpaper keeps the session wallpaper designs (ADR-0142).
	Wallpaper *wallpaper.Service
	// PkgManagers keeps winget and Chocolatey on Windows computers (ADR-0112).
	PkgManagers *pkgmanagers.Service
	// OfficePayloads keeps the Office files for the "From EasyRMM" source.
	OfficePayloads *officepayload.Service
	// HostWatchdog is the console's side of the host watchdog (ADR-0097).
	HostWatchdog *hostwatchdog.Service
	// TRMMImport imports clients, sites and computers from TacticalRMM and moves computers to EasyRMM through it (ADR-0123).
	TRMMImport *trmmimport.Service
	// APIKeys manages API keys for programmatic access (ADR-0088).
	APIKeys *apikeys.Service
	// TLS obtains and renews the certificates of the DNS names in acme mode
	// (ADR-0055); nil in the other modes.
	TLS *tlscert.Service
	// TLSMove records which source each name is served from and moves names
	// between sources (ADR-0055, slice 5b2); the edge routes by it.
	TLSMove *tlsmove.Service
	// TLSAuthority replaces EasyRMM's own certificate authority after a leak
	// (ADR-0057); nil unless the server uses its own authority.
	TLSAuthority *tlsauthority.Service
	// TLSAdd adds a name pair to an IP install (ADR-0055, 5b3).
	TLSAdd *tlsaddname.Service
	// TLSDNS manages DNS-01 challenge credentials (ADR-0055, 5b4).
	TLSDNS    *tlsdns.Service
	moveCerts *moveCerts
	// serving is the edge's certificate function, for signing the Remote Desktop app's files (rdgwedge.go).
	serving atomic.Pointer[getCertificate]
	// added is the name pair TLSAdd holds, as origins, for the router, the
	// session check and the framing policy.
	added *addedOrigins
	// meshFollow keeps MeshCentral's name in step with a move's step 2; nil
	// without remote access.
	meshFollow *meshFollower
	// authentikNames writes the console's names for authentik-setup; nil
	// without Authentik.
	authentikNames *authentikNames
	// certRetire stops renewing the certificate of a retired name; nil
	// without the certificate service.
	certRetire *certRetirer
	// nameMoves is the moves service, which listens for changes while the
	// server runs.
	nameMoves *namemoves.Service
}

// Build constructs the services over an open database.
func Build(ctx context.Context, cfg *config.Config, db *database.DB, log *slog.Logger) (*Deps, error) {
	sealer, err := secrets.NewSealer(cfg.SecretKeys...)
	if err != nil {
		return nil, err
	}
	auditLog := audit.New(db, time.Now)
	mailSvc, err := newMail(db, auditLog, sealer, cfg.SMTP, log)
	if err != nil {
		return nil, err
	}
	hasher := auth.NewHasher(auth.DefaultArgon2Params, cfg.ArgonMaxParallel)
	ac := auth.DefaultConfig()
	ac.RequireMFA = cfg.RequireMFA
	ac.IdleTimeout = cfg.SessionIdle
	ac.MaxSessionAge = cfg.SessionMaxAge
	ac.PasswordResetTTL = cfg.PasswordResetTTL
	ac.PublicURL = cfg.PublicURL.String()
	ac.Issuer = "EasyRMM (" + cfg.PublicURL.Hostname() + ")"
	authSvc := auth.NewService(db, auditLog, hasher, sealer, mailSvc, ac)
	authSvc.SetLogger(log)
	var consoles []string
	for _, o := range cfg.Origins() {
		consoles = append(consoles, originString(o.Console))
	}
	sessions, err := httpapi.NewSessions(authSvc, cfg.SecretKeys[0].Raw, consoles, !cfg.DevInsecureCookie)
	if err != nil {
		return nil, err
	}
	usersSvc := users.New(db, auditLog, authSvc, hasher)
	// With Authentik, before the first-run page could offer itself (ADR-0044).
	if err := firstAdministrator(ctx, cfg, usersSvc, log); err != nil {
		return nil, err
	}
	setup, err := usersapi.NewSetup(ctx, usersSvc, cfg.DataDir, log)
	if err != nil {
		return nil, err
	}
	d := &Deps{
		DB: db, Audit: auditLog, Auth: authSvc, Sessions: sessions,
		Tenancy: tenancy.New(db, auditLog), Docs: docs.New(db, auditLog), Assets: assets.New(db, auditLog), ServerLog: serverlog.NewStore(db), Users: usersSvc, Setup: setup, Mail: mailSvc,
	}
	// Devices that reported an inventory before asset records existed get one.
	if err := d.Assets.Backfill(ctx); err != nil {
		log.Warn("assets: backfill failed", "err", err)
	}
	if cfg.NeedsInternalCA() {
		ca, err := pki.Load(ctx, db, sealer)
		if err != nil {
			return nil, err
		}
		names, ips := internalAddresses(cfg)
		if err := ca.SetAddresses(ctx, names, ips); err != nil {
			return nil, err
		}
		d.PKI = ca
	}
	var mesh agents.MeshAgents
	if cfg.Mesh.Enabled {
		if err := buildRemote(ctx, cfg, d, sealer, log); err != nil {
			return nil, err
		}
		files, err := meshcentral.NewFiles(cfg.Mesh.InternalURL.String(), d.MeshSecrets.LoginKey)
		if err != nil {
			return nil, err
		}
		mesh = remote.NewMeshAgents(d.Remote, files)
		d.RemoteKeys = remote.NewReplacer(remote.RekeyOptions{
			DB: db, Sealer: sealer, Audit: auditLog, Current: d.MeshSecrets, Connected: d.Mesh.Connected,
			Write: func(s *remote.Secrets) error { return writeMeshConfig(cfg, s, log) },
			Users: []remote.KeyUser{d.Mesh, d.Remote, files},
		})
	}
	d.Devices = devices.New(db, cfg.Mesh.Enabled)
	d.Devices.SetAudit(auditLog)
	if d.Remote != nil {
		d.Devices.OnMoved(d.Remote.DevicesChanged)
	}
	d.Agents = agents.New(db, auditLog, mesh, log)
	d.Agents.SetSealer(sealer)
	d.AgentProtection = agentprotection.New(db, auditLog, sealer)
	d.Agents.SetTamperPolicies(d.AgentProtection)
	if d.Gateway != nil {
		// The session wallpaper (ADR-0111): the gateway counts the open
		// desktop sessions of each device, and tells the agent at once when
		// the count changes.
		d.Agents.SetDesktopSessions(d.Gateway.DesktopSessions)
		d.Gateway.OnDesktopChange(d.Agents.DesktopChangedAsync)
	}
	// The ring of job keys (ADR-0057): the first start with it moves the key
	// out of settings; every service asks it for the key that signs each
	// device's instruction.
	ring, err := jobkeys.Open(ctx, db, sealer, log, jobkeys.Options{Version: Version, Audit: auditLog})
	if err != nil {
		return nil, err
	}
	d.JobKeys = ring
	d.Jobs = jobs.New(db, auditLog, ring, cfg.JobRetention, cfg.JobOutputRetention, log)
	d.Agents.SetKeys(ring)
	// Every change to the ring checks the updater's hold and status again
	// inside the ring's lock (ADR-0057).
	ring.SetGuard(updater.Guard(cfg.UpdaterStatusDir))
	d.Compliance = engine.New(db, d.Jobs, auditLog, log)
	// A hardening change of tier 3 needs the session stepped up (ADR-0055).
	d.Jobs.SetStepUp(sessions)
	d.Schedule = schedule.New(db, auditLog, d.Jobs, authSvc, auth.DataScope, log)
	// A scheduled task pins its script's text; when a start brings a built-in
	// script up to this version, the tasks that were in step follow it
	// (ADR-0094).
	d.Jobs.FollowBuiltinScripts(d.Schedule)
	if d.ComplianceFix, err = fix.New(db, d.Jobs, d.Compliance, auditLog, log); err != nil {
		return nil, err
	}
	d.ComplianceFix.SetStepUp(sessions)
	d.ComplianceAssess = assess.New(db, auditLog, sealer, log)
	d.ComplianceAssess.SetStepUp(sessions)
	d.ComplianceAlerts = calerts.New(db, log)
	d.AgentChannel = agentchannel.New(agentchannel.Options{
		Enabled: cfg.AgentChannel, Key: ring.Newest().Private, KeyFor: channelKey(db, ring), Instance: uuid.NewString(), MaxConns: cfg.AgentConnectionsMax,
		Timing: agentchannel.Timing{ConfirmWithin: 2 * agents.HeartbeatInterval}, Log: log,
	})
	d.Agents.OnDeviceGone(func(id uuid.UUID) { d.AgentChannel.Close(id, agentproto.ClosingRemoved) })
	// The floor moved: every server sees it (the one that moved it at once, the
	// others with their next reload) and closes its connections with refresh,
	// so that each agent reconnects (ADR-0057, ADR-0059).
	ring.OnFloorChange(func(from, to int64) {
		log.Info("job key floor changed; refreshing agent connections", "from", from, "to", to)
		d.AgentChannel.Refresh()
	})
	d.QuickAssist = quickassist.New(db, auditLog, ring.Newest().Private, strings.TrimSuffix(cfg.PublicURL.String(), "/"))
	d.QuickAssist.UseRing(ring)
	d.QuickAssist.OnThrottled(quickAssistFlood(db, mailSvc, log))
	d.Helpdesk = helpdesk.New(db, auditLog, log)
	d.Helpdesk.OnWake(d.AgentChannel.Wake)
	d.Helpdesk.SetBrand(func(ctx context.Context) (helpdesk.Brand, error) {
		b, err := d.QuickAssist.RunnerBranding(ctx)
		return helpdesk.Brand{Title: b.Title, Logo: b.Logo, UpdatedAt: b.UpdatedAt}, err
	})
	d.Agents.SetHelp(d.Helpdesk.Policy)
	if d.Mesh != nil {
		d.QuickAssist.SetNodeRemover(d.Mesh.RemoveDevice)
		d.QuickAssist.SetNodeTags(func(ctx context.Context, key string) (string, bool, error) {
			nodes, err := d.Mesh.Nodes(ctx)
			if err != nil {
				return "", false, err
			}
			for _, n := range nodes {
				if n.ID == key {
					return n.Agent.Tag, true, nil
				}
			}
			return "", false, nil
		})
		if d.Remote != nil {
			d.Remote.OnQuickAssistMesh(d.QuickAssist.NotifyMesh)
			d.QuickAssist.SetNodeSync(d.Remote.DevicesChanged)
			d.QuickAssist.OnSiteMade(d.Remote.Changed)
		}
	}
	d.Changes = changes.New(db, d.Jobs, auditLog, log)
	d.FwPolicy = fwpolicy.New(db, d.Changes)
	// The Windows half of the firewall policy wizard (FW3W): its jobs, its change module, and the writes the open change gates.
	winfwpolicy.New(db, d.Jobs).Register(d.Changes, d.FwPolicy)
	d.LinuxFirewall = linuxfw.New(db, d.Jobs, auditLog, log)
	d.LinuxFirewall.RegisterChanges(d.Changes)
	d.LinuxFirewall.RegisterPolicy(d.Changes, d.FwPolicy)
	// The firewall modules never cut an agent off from the server: they are told where the agents connect.
	reach := agentreach.FromURLs(cfg.PublicURL, cfg.MeshPublicURL)
	d.LinuxFirewall.SetServerEndpoints(reach)
	firewall.SetServerEndpoints(reach)
	d.DiskSelfTest = diskselftest.New(db, d.Jobs)
	winCatalog, err := winutil.Load()
	if err != nil {
		return nil, err
	}
	d.WinUtil = winutil.New(db, d.Jobs, winCatalog)
	d.AgentRestart = agentrestart.New(d.Devices, d.Jobs)
	// Packet capture (ADR-0110): files under the data directory; sharkd in the pcapview container, reached through a socket in the data
	// directory's pcapview-run folder, which that container shares.
	if d.Capture, err = capture.New(db, d.Jobs, auditLog, filepath.Join(cfg.DataDir, "captures"), cfg.CaptureRetention); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(filepath.Join(cfg.DataDir, "pcapview-run"), 0o750); err != nil {
		return nil, err
	}
	d.Viewer = capture.NewViewer(filepath.Join(cfg.DataDir, "pcapview-run", "sharkd.sock"))
	d.Capture.Viewer = d.Viewer
	// A scheduled task may start drive self-tests (ADR-0065, slice 7).
	d.Schedule.SetSelfTests(d.DiskSelfTest)
	d.Inventory = inventory.New(db, cfg.MetricsRetention, log)
	d.Hardware = hardware.New(db, cfg.MetricsRetention, cfg.HardwareRetention, log)
	d.Hardware.SetAudit(auditLog)
	d.AgentLogs = agentlogs.New(db, auditLog, cfg.AgentLogRetentionDays, log)
	d.Modules = modules.New(db, auditLog, log)
	// The compliance scan reads a domain's controls from the controller chosen for it (ADR-0075, section 3).
	adCtl := activedirectory.New(db, d.Modules, auditLog)
	d.Compliance.SetControllers(adCtl)
	d.ComplianceFix.SetControllers(adCtl)
	d.Agents.SetRoleStore(d.Modules)
	d.Agents.SetOnReturn(d.Changes.AgentReturned)
	// The winmod job kind runs the catalog's actions where the module is
	// on (ADR-0073, slice 5).
	d.LinuxSSH = linuxssh.New()
	// The Active Directory account the module actions act as (ADR-0125); the keystore is given to it below.
	adAccounts := &adaccount.Source{}
	catalog, err := winmod.NewCatalog(adAccounts.Wrap(slices.Concat(defender.Actions(), backup.Actions(), roles.Actions(), bitlocker.Actions(), ntp.Actions(), laps.Actions(), winrmmod.Actions(), firewall.Actions(), winfwpolicy.Actions(), hyperv.Actions(), remotemod.Actions(), d.LinuxSSH.Actions(), domainmember.Actions()))...)
	if err != nil {
		return nil, err
	}
	d.Jobs.SetWinmod(catalog, d.Modules, sealer)
	d.ActiveDirectory = activedirectory.New(db, d.Modules, auditLog)
	d.Jobs.SetPlacement(d.ActiveDirectory)
	// Group Policy (ADR-0083): its backups, approvals and the gate that checks them.
	d.GroupPolicy = gpowire.New(db, auditLog, d.Modules, catalog, d.Jobs)
	if cfg.AlertRetentionSet {
		log.Warn("EASYRMM_ALERT_RETENTION is ignored: alerts are now kept for good; remove the setting")
	}
	d.Monitoring = monitoring.New(db, auditLog, cfg.MetricsRetention, log)
	// Snapshots and module alerts (ADR-0073, slices 6 and 7): a role that
	// goes clears the module's snapshots and resolves its alerts; a module
	// turned on gets its default policies.
	if err := monitoring.RegisterModuleAlerts(defender.AlertKinds()); err != nil {
		return nil, err
	}
	if err := monitoring.RegisterModuleAlerts(backup.AlertKinds()); err != nil {
		return nil, err
	}
	if err := monitoring.RegisterModuleAlerts(hyperv.AlertKinds()); err != nil {
		return nil, err
	}
	if err := monitoring.RegisterModuleAlerts(ntp.AlertKinds()); err != nil {
		return nil, err
	}
	d.NTP = ntpfleet.New(db, auditLog, d.Jobs, log)
	if err := roles.Register(); err != nil {
		return nil, err
	}
	d.ModSnap = modsnap.New(db, catalog, d.Modules, d.Modules, d.Jobs, log)
	d.Modules.OnRoleRemoved(modsnap.OnRoleRemoved)
	d.Modules.OnRoleRemoved(monitoring.RoleRemovedHook)
	d.Modules.OnEnabled(monitoring.EnsureDefaults)
	d.Monitoring.UseModules(d.Modules)
	d.DefenderLog = defenderlog.New(db, d.Modules, log)
	d.Agents.SetDefenderLog(d.DefenderLog)
	d.Recovery = recovery.New(db, auditLog, cfg.Mesh.Enabled, log)
	if d.Mesh != nil {
		// Nothing about remote access is judged while EasyRMM cannot see
		// MeshCentral, or for a while after it can (ADR-0069).
		d.Monitoring.FollowMesh(d.Mesh.Session)
		d.Recovery.FollowMesh(d.Mesh.Session)
	}
	d.Automation = automation.New(db, auditLog)
	d.AutomationEngine = automation.NewEngine(db, auditLog, automation.Deps{
		Scripts: jobScripts{d.Jobs}, Mail: automationMailer{d.Mail}, Alerts: alertQuieter{d.Monitoring},
	}, log)
	followAlerts(d.Monitoring, d.AutomationEngine)
	followDevices(d.Agents, d.AutomationEngine)
	d.Reports = reports.New(db, auditLog)
	d.DeviceCounts = devicecounts.New(db, log)
	d.ReportSched = reportsched.NewScheduler(db, auditLog, d.Reports, authSvc, auth.DataScope, d.Mail, log)
	d.Software = software.New(db, auditLog, d.Jobs)
	d.Software.UsePackages(filepath.Join(cfg.DataDir, "packages"))
	d.Jobs.SetOfficeODT(d.Software)
	d.OfficePayloads = officepayload.New(db, filepath.Join(cfg.DataDir, "office-payload"), log)
	d.Jobs.SetOfficePayloads(d.OfficePayloads)
	// A computer that checks in with news is looked at for what its scope installs on check-in.
	d.Inventory.OnRecorded(d.Software.QueueAutoInstall)
	d.AuditFwd = auditfwd.New(db, auditLog, sealer, cfg.PublicURL.Hostname(), Version, log)
	d.AuditRestore = &auditRestorer{url: cfg.DatabaseMigrationURL, log: auditLog}
	d.EasyPatch = easypatch.New(db, auditLog, Version, log)
	d.QuickAssist.SetPatchIssuer(d.EasyPatch)
	// A removed device's EasyPatch agent is told to uninstall itself at once,
	// not at the next reconcile pass (ADR-0050).
	d.Agents.OnRemoved(d.EasyPatch.Kick)
	// The patch reports read patching through it.
	d.Reports.UsePatching(d.EasyPatch)
	d.Posture = posture.New(db, d.EasyPatch, log)
	d.Posture.UseAudit(auditLog)
	if err := usePatchingEngine(cfg, d, sealer, log); err != nil {
		return nil, err
	}
	d.SSO = sso.New(db, auditLog, sealer, d.Auth, cfg.PublicURL)
	if err := useAuthentik(ctx, cfg, d.SSO, d.PKI); err != nil {
		return nil, fmt.Errorf("authentik: %w", err)
	}
	d.EasyPatch.SetSigner(ring)
	d.Recovery.SetKey(ring)
	// The EasyPatch agent is repaired with packages from the engine, and
	// judged by what the engine reports of it (ADR-0069).
	d.Recovery.UsePatching(d.EasyPatch)
	// Hyper-V failure safety (ADR-0099 section 14): the gate that records an operation in its job's transaction, the
	// hold that EasyPatch's restarts and the held runs obey, and the settlement of records from the hosts' journals.
	d.HyperV = hvops.New(db, auditLog, catalog, func(ctx context.Context, c access.Caller, device uuid.UUID, action string, params json.RawMessage) error {
		_, err := d.Jobs.RunWinmod(ctx, c, jobs.WinmodInput{DeviceID: device, Action: action, Params: params, Automatic: true})
		return err
	}, log)
	d.HyperV.SetPatching(d.EasyPatch)
	d.HyperVGuests = hvops.NewGuests(db, auditLog)
	// The one-click agent install (ADR-0104): its token comes from the enrollment service, its jobs from the jobs service, and it is told in
	// the enrollment's own transaction when a computer enrolls with its token. A virtual machine with an install open cannot be stopped.
	hvInstall, err := agentinstall.New(db, auditLog, hypervInstallJobs{d.Jobs}, d.Agents, log)
	if err != nil {
		return nil, err
	}
	d.HyperVInstall = hvInstall
	d.Agents.OnTokenEnrolled(hvInstall.OnEnroll)
	d.Jobs.SetVMGuard(hvInstall.GuardVM)
	// The join of Hyper-V operations and device changes: each forbids the other's writes (hyperv/changejoin.go).
	d.Changes.AddBlocker(d.HyperV.ChangeBlocker)
	d.HyperV.SetChangeGate(d.Changes.Gate)
	for _, a := range catalog.Actions() {
		if a.Operation != "" || a.Registered {
			d.Changes.RegisterWrites(jobs.KindWinmod, a.Name)
		}
	}
	// A change to a Windows firewall rule EasyRMM did not add is armed on the computer first (FW1b): its writes, its keep, revert and
	// status jobs, and the settling of the record from their results.
	firewall.RegisterChanges(d.Changes, d.Jobs)
	// An external virtual switch (WP-X) is the same kind of change: armed on the computer first, kept by a person, put back by the host.
	hvswitchchange.RegisterChanges(d.Changes, d.Jobs)
	d.EasyPatch.SetHoldChecker(d.HyperV)
	d.Jobs.SetOperationGate(d.HyperV.Gate())
	d.Jobs.OnWinmodResult(func(ctx context.Context, tx pgx.Tx, ev jobs.WinmodResultEvent) error {
		if ev.Action.Module != modules.HyperV {
			return nil
		}
		if ev.Result != nil && ev.Result.OK {
			if err := d.HyperVGuests.Record(ctx, tx, ev.Action.Name, ev.DeviceID, ev.OrgID, ev.SiteID, ev.Result.Data); err != nil {
				return err
			}
		}
		if err := d.HyperV.OnResult(ctx, tx, hvops.ResultEvent{Action: ev.Action, RunID: ev.RunID, DeviceID: ev.DeviceID, OrgID: ev.OrgID, SiteID: ev.SiteID,
			Result: ev.Result, Params: ev.Params}); err != nil {
			return err
		}
		return d.HyperVInstall.OnResult(ctx, tx, hypervInstallEvent(ev))
	})
	// The console relay (ADR-0104) needs the jobs (built above). Saved RDP credentials come with remote access, so without
	// MeshCentral the relay is built without them; the Remote Desktop app's routes (ADR-0107) need no remote access at all.
	if err := buildHypervRelay(cfg, d, db, log); err != nil {
		return nil, err
	}
	builds, err := agents.LoadBuilds(cfg.AgentDir)
	if err != nil {
		return nil, err
	}
	if len(builds.List()) == 0 {
		log.Warn("no EasyRMM agent builds found; the console cannot offer agent downloads", "dir", cfg.AgentDir)
	}
	d.AgentBuilds = builds
	if len(builds.List()) > 0 && builds.Version() == "" {
		log.Warn("the agent builds have no "+agents.VersionFile+" file; agent updates still work, but the console cannot show versions", "dir", cfg.AgentDir)
	}
	d.Agents.SetUpdates(builds, ring)
	// The dev scope (development only): organizations outside it keep the
	// stable builds. A server that cannot offer them does not start.
	devscope.Set(cfg.DevScopeOrg)
	if devscope.Active() {
		stable, err := loadStable(cfg.AgentStableDir)
		if err != nil {
			return nil, err
		}
		d.Agents.SetStable(stable)
	}
	devscope.Log(log)
	// Windows builds an operator signed take the release's place (ADR-0049).
	if err := d.Agents.LoadSignedBuilds(ctx); err != nil {
		return nil, err
	}
	d.Devices.SetBuilds(d.Agents.BuildLookup)
	d.Recovery.SetBuilds(d.Agents.ReleaseHashes)
	// A device still on this release's build after the next upgrade is
	// repaired from its recovery copy against what is kept here.
	if err := d.Recovery.RecordBuilds(ctx, d.Agents.ReleaseRecords()); err != nil {
		log.Warn("the bundled agent builds could not be recorded; devices on a build of an earlier release cannot be repaired from their recovery copy", "error", err)
	}
	d.wireChannel()
	// The hash list of everything the server hands out or installs, kept
	// current: on start, on a signed build, on a new agent version, on a
	// timer (ADR-0070). Where the development scope takes effect: see
	// agents.DefenderScope.
	d.Agents.SetDefenderScope(agents.ScopeFunc(devscope.Allowed))
	var ks keystore.Verifier
	if cfg.KeystoreSocket != "" {
		ks = &keystore.Client{Path: cfg.KeystoreSocket}
	}
	d.Keystore = keystore.New(db, auditLog, ks, ring, log)
	d.AgentSettings = agentsettings.New(db, auditLog, log)
	if err := applyLogsInitial(ctx, cfg, d.AgentSettings, log); err != nil {
		return nil, err
	}
	d.TLSTrust = tlstrust.New(db, auditLog, ring, log)
	d.TLSTrust.SetEasyPatchHost(easyPatchHost(db, cfg.PublicURL))
	// Reading a key needs the session stepped up (ADR-0055) and mails the
	// organization's administrators (ADR-0053).
	d.Keystore.SetStepUp(sessions)
	adAccounts.Use(d.Keystore)
	d.HyperVInstall.SetADAccounts(d.Keystore)
	d.SSHKeys = sshkeys.New(db, auditLog, d.Keystore)
	d.SSHKeys.SetStepUp(sessions)
	// The Linux SSH module: its changes, keys and the key library's deployer (ADR-0102).
	d.LinuxSSH.Wire(db, auditLog, d.Keystore, d.Jobs, d.Changes, log)
	d.SSHKeys.SetDeployer(d.LinuxSSH)
	d.BMC = bmc.New(db, auditLog, d.Keystore, d.Hardware, sessions, log)
	d.Keystore.SetNotifier(mailSvc)
	d.CABackups = cabackups.New(db, auditLog, d.Jobs, d.Keystore, cfg.DataDir, log)
	d.CABackups.SetStepUp(sessions)
	d.Jobs.OnWinmodResult(d.CABackups.OnResult)
	d.Docs.SetNotifier(mailSvc)
	d.Notify = newNotify(cfg, db, auditLog, sealer, mailSvc, log)
	d.Schedule.SetNotices(d.Notify)
	d.OfficeFeed = newOfficeFeed(cfg, db, d.Notify.Environment(), log)
	d.Jobs.SetOfficeFeed(d.OfficeFeed)
	d.PkgManagers = pkgmanagers.New(db, d.Jobs, log)
	// Warranty lookups and operating system support dates (ADR-0118).
	d.Wallpaper = wallpaper.New(db, auditLog)
	d.Warranty = warranty.New(db, auditLog, sealer, d.Assets, d.Notify.Environment().Snapshot, log)
	d.PkgIndex = pkgindex.New(db, pkgindex.Config{Env: d.Notify.Environment().Snapshot,
		Enabled: settingEnabled(db, software.PackageSearchSetting, log), Audit: auditLog, Log: log, Version: Version})
	d.Agents.SetMoveNotices(d.Notify)
	d.HostWatchdog = hostwatchdog.New(db, auditLog, sealer, d.Notify, cfg.UpdaterStatusDir, cfg.UpdaterRequestsDir, log)
	// The TacticalRMM import (ADR-0123): its run tokens come from the enrollment service, its outbound calls follow the address
	// policy, and the organizations and sites it makes reach the tenancy service's hooks.
	d.TRMMImport, err = trmmimport.New(trmmimport.Deps{DB: db, Audit: auditLog, Tokens: d.Agents, Env: d.Notify.Environment().Snapshot, Log: log})
	if err != nil {
		return nil, err
	}
	d.TRMMImport.OnChange(d.Tenancy.Changed)
	// The exported event log files' space raises a notice at 80% (ADR-0068).
	d.Jobs.SetNotices(d.Notify)
	d.TLSDNS = tlsdns.New(tlsdns.Deps{DB: db, Sealer: sealer, Audit: auditLog, Log: log})
	// The certificate service runs in acme mode for the names .env gives
	// certificates to, and in internal mode only for a name pair the console
	// adds (ADR-0055, 5b3): an IP install gets a DNS name this way.
	if cfg.TLSMode == config.TLSAcme || cfg.TLSMode == config.TLSInternal {
		set := tlsSettings(cfg)
		if cfg.TLSMode == config.TLSInternal {
			set.Names, set.MeshName = nil, "" // the authority issues for .env's names; only an added pair is ordered
		}
		set.DNSSolver = d.TLSDNS.SolverFor
		d.TLS = tlscert.New(tlscert.Deps{DB: db, Sealer: sealer, Audit: auditLog, Alerts: tlsNotices{n: d.Notify}, Log: log}, set)
	}
	d.moveCerts = &moveCerts{tls: d.TLS, pki: d.PKI}
	d.TLSMove = tlsmove.New(tlsmove.Deps{DB: db, Audit: auditLog, Certs: d.moveCerts, Trust: d.TLSTrust,
		EasyPatchHost: easyPatchHost(db, cfg.PublicURL), Log: log})
	if err := d.TLSMove.Load(ctx); err != nil {
		return nil, fmt.Errorf("reading the names' sources: %w", err)
	}
	d.added = newAddedOrigins(cfg, d.PKI)
	if d.PKI != nil {
		d.TLSAuthority = tlsauthority.New(tlsauthority.Deps{DB: db, Audit: auditLog, Sealer: sealer, Served: d.PKI, Trust: d.TLSTrust,
			Hosts: func() []string { return originHosts(cfg) }, Restart: restartServer, Log: log})
	}
	d.TLSAdd = newTLSAdd(cfg, db, auditLog, d, log)
	if err := d.TLSAdd.Load(ctx); err != nil {
		return nil, fmt.Errorf("reading the added name: %w", err)
	}
	d.moveCerts.added = d.TLSAdd
	// BitLocker's enable action asks the keystore's gate before it makes a job.
	d.Jobs.SetEscrowGate(d.Keystore)
	var files agentfiles.Mesh
	if mesh != nil {
		files = mesh
	}
	d.AgentFiles = agentfiles.New(db, log, builds, files, d.EasyPatch)
	d.Agents.OnServedBuildsChanged(func() { go d.AgentFiles.ServedChanged(context.WithoutCancel(ctx)) })
	d.Agents.OnAgentVersion(func(v string) { go d.AgentFiles.VersionReported(v) })
	// The log store never keeps EasyRMM down: its pool does not connect at
	// start, its schema is migrated in the background, and a store that is
	// missing or broken only means no collected logs (ADR-0060).
	d.LogStore = openLogStore(ctx, cfg, log)
	// Retention, mode and quotas come from the main database's log settings;
	// device logs are forwarded to the syslog destinations that carry them
	// (ADR-0060).
	d.LogSettings = logsettings.New(db, auditLog)
	if d.LogStore != nil {
		d.LogStore.SetPolicies(d.LogSettings)
		d.LogStore.SetQuotaReporter(quotaReports{db: d.DB, audit: d.Audit, n: d.Notify, log: log})
		// The size cap and the organizations' shares apply wherever the store is; the
		// free-disk floor and the ballast need the logs root through a read-only mount.
		root := ""
		if logsRootVisible(cfg.LogsRootPath) {
			root = cfg.LogsRootPath
		}
		d.LogStore.SetSpace(newLogSpace(d.LogSettings, d.DB, root, cfg.DataDir))
		// A live view of a device's logs has its agent upload every two
		// seconds: the lease is part of the agent's log instructions, in the
		// heartbeat answer and, at once, over the channel.
		d.AgentLogs.SetCollectFollow(d.LogStore.FollowUntil)
		d.LogStore.OnFollow(func(id uuid.UUID) {
			if d.AgentChannel.Enabled() {
				go d.pushLogs(id)
			}
		})
	}
	d.AuditFwd.SetLogs(d.LogStore)
	d.AuditFwd.SetNotices(destinationNotices{n: d.Notify})
	d.AuditFwd.SetEnvironment(d.Notify.Environment())
	d.APIKeys = apikeys.New(db, auditLog, authSvc)
	sessions.SetAPIKeys(apikeys.NewResolver(d.APIKeys))
	return d, nil
}

// loadStable loads the stable agent builds the dev scope needs: a server that
// cannot offer them, a missing or empty directory, does not start.
func loadStable(dir string) (*agents.Builds, error) {
	stable, err := agents.LoadBuilds(dir)
	if err != nil {
		return nil, fmt.Errorf("EASYRMM_DEV_SCOPE_ORG is set, so the stable agent builds are needed: %w", err)
	}
	if len(stable.List()) == 0 {
		return nil, fmt.Errorf("EASYRMM_DEV_SCOPE_ORG is set, but EASYRMM_AGENT_STABLE_DIR (%s) holds no agent builds: organizations outside the scope would get none", dir)
	}
	return stable, nil
}

// buildRemote assembles the MeshCentral integration.
// usePatchingEngine gives d.EasyPatch the patching engine in this
// deployment, on loopback (ADR-0038).
func usePatchingEngine(cfg *config.Config, d *Deps, sealer *secrets.Sealer, log *slog.Logger) error {
	p := cfg.Patching
	signer, err := easypatch.NewSigner(p.Key)
	if err != nil {
		return err
	}
	engine, err := easypatch.NewEngineClient(p.URL, signer, Version)
	if err != nil {
		return err
	}
	var opts []easypatch.EngineOption
	if cfg.TLSMode == config.TLSInternal && d.PKI != nil {
		// The engine's public address is EasyRMM's, with EasyRMM's own
		// certificate authority: agents are given it (ADR-0042).
		opts = append(opts, easypatch.AgentCA(d.PKI.CAPEM))
	}
	// An imported EasyPatch's agents keep the names they enrolled with.
	if len(p.AgentHostnames) > 0 {
		opts = append(opts, easypatch.AgentHostnames(p.AgentHostnames))
	}
	// The engine emails through EasyRMM's mail server in force, which
	// reaches it within seconds of every change (ADR-0053), unless a
	// Microsoft 365 application signs in to it, which the engine cannot.
	// Its digests, which EasyRMM's servers compare theirs with, are keyed
	// by keys of their own, derived from each secret key.
	mailKeys, err := sealer.DeriveKeys("easyrmm engine mail digest v1")
	if err != nil {
		return err
	}
	opts = append(opts, easypatch.Mail(func(ctx context.Context) (easypatch.MailConfig, error) {
		m, err := d.Mail.InForce(ctx)
		if err != nil || m == nil {
			return easypatch.MailConfig{}, err
		}
		if mailserver.WithholdsFromEngine(m) {
			return easypatch.MailConfig{Withheld: mailserver.EngineWithheld}, nil
		}
		return easypatch.MailConfig{Host: m.Host, Port: m.Port, Username: m.Username, Password: m.Password, FromAddress: m.FromAddress,
			FromName: m.FromName, Security: m.Security}, nil
	}, mailKeys))
	if err := d.EasyPatch.UseEngine(engine, opts...); err != nil {
		return fmt.Errorf("patching engine: %w", err)
	}
	log.Info("patching: the engine in this deployment", "url", p.URL)
	// Organization and site changes reach the engine within seconds
	// (ADR-0040), and so do the mail server's.
	d.Tenancy.OnChange(d.EasyPatch.Kick)
	d.Mail.OnChange(d.EasyPatch.Kick)
	return nil
}

// m365Authority is where Microsoft 365 applications ask for tokens:
// Microsoft's identity platform, unless a test sets its stand-in's.
var m365Authority string

// newMail builds the mail server's service: .env's mail server, signing in
// with .env's Microsoft 365 application when it has one, or the console's.
func newMail(db *database.DB, auditLog *audit.Logger, sealer *secrets.Sealer, c config.SMTPConfig, log *slog.Logger) (*mailserver.Service, error) {
	app, err := c.SMTPApplication()
	if err != nil {
		return nil, fmt.Errorf("EASYRMM_SMTP_*: %w", err)
	}
	var opts []mailserver.Option
	if app != nil {
		opts = append(opts, mailserver.EnvApplication(app))
	}
	if m365Authority != "" {
		opts = append(opts, mailserver.Authority(m365Authority))
	}
	return mailserver.New(db, auditLog, sealer, envMail(c), log, opts...)
}

// openLogStore makes the log store's pool and starts its migration and
// upkeep in the background. It returns nil, with the reason logged, when the
// store is not configured or its connection strings cannot be read.
func openLogStore(ctx context.Context, cfg *config.Config, log *slog.Logger) *logstore.Store {
	if cfg.LogsDatabaseURL == "" {
		log.Info("log store: EASYRMM_LOGS_DATABASE_URL is not set; collected logs are off")
		return nil
	}
	pool, err := logstore.OpenPool(ctx, cfg.LogsDatabaseURL, Version)
	if err != nil {
		log.Error("log store: EASYRMM_LOGS_DATABASE_URL cannot be used; collected logs are off", "error", err)
		return nil
	}
	var owner *pgx.ConnConfig
	if cfg.LogsDatabaseMigrationURL != "" {
		if owner, err = pgx.ParseConfig(cfg.LogsDatabaseMigrationURL); err != nil {
			log.Error("log store: EASYRMM_LOGS_DATABASE_MIGRATION_URL cannot be used; collected logs are off", "error", err)
			pool.Close()
			return nil
		}
	}
	st := logstore.New(pool, log)
	go func() {
		st.Start(ctx, owner)
		st.Close()
	}()
	return st
}

// MailCheck checks the mail server in force as the running server does and
// prints its answer: it connects and signs in, getting a token first when
// a Microsoft 365 application signs in, and quits without sending.
//
//	docker compose exec server easyrmm-server mail check
func MailCheck(ctx context.Context, cfg *config.Config, log *slog.Logger, out io.Writer) error {
	sealer, err := secrets.NewSealer(cfg.SecretKeys...)
	if err != nil {
		return err
	}
	db, err := database.Open(ctx, cfg.DatabaseURL, database.PoolOptions{MaxConns: 2, Version: Version})
	if err != nil {
		return err
	}
	defer db.Close()
	svc, err := newMail(db, audit.New(db, time.Now), sealer, cfg.SMTP, log)
	if err != nil {
		return err
	}
	answer, err := svc.Check(ctx)
	if err != nil {
		return err
	}
	_, err = fmt.Fprintln(out, answer)
	return err
}

// envMail is .env's mail server (EASYRMM_SMTP_*), nil without
// EASYRMM_SMTP_HOST. EASYRMM_SMTP_FROM may carry a name, as
// "EasyRMM <rmm@example.com>"; EASYRMM_SMTP_TLS calls TLS from the first
// byte implicit.
func envMail(c config.SMTPConfig) *mailer.Config {
	if c.Host == "" {
		return nil
	}
	m := &mailer.Config{Host: c.Host, Port: c.Port, Username: c.Username, Password: c.Password, FromAddress: c.From, Security: c.TLS}
	if a, err := mail.ParseAddress(c.From); err == nil {
		m.FromAddress, m.FromName = a.Address, a.Name
	}
	if c.TLS == "implicit" {
		m.Security = mailer.TLS
	}
	return m
}

func buildRemote(ctx context.Context, cfg *config.Config, d *Deps, sealer *secrets.Sealer, log *slog.Logger) error {
	sec, err := remote.LoadSecrets(ctx, d.DB, sealer)
	if err != nil {
		return err
	}
	var svc *remote.Service
	client, err := meshcentral.NewClient(meshcentral.ClientOptions{
		BaseURL: cfg.Mesh.InternalURL.String(),
		Key:     sec.LoginKey,
		Log:     log,
		OnEvent: func(ev meshcentral.Event) { svc.HandleEvent(ev) },
		OnReady: func() { svc.Changed() },
	})
	if err != nil {
		return err
	}
	svc = remote.New(d.DB, d.Audit, client, remote.Config{MeshURL: cfg.MeshPublicURL, LoginKey: sec.LoginKey, DiscoveryGrace: remote.DefaultDiscoveryGrace}, log)
	gw, err := remote.NewGateway(svc, remote.GatewayConfig{Upstream: cfg.Mesh.InternalURL, Secure: !cfg.DevInsecureCookie}, log)
	if err != nil {
		return err
	}
	d.RDPCreds = rdpcreds.New(d.DB, d.Audit, sealer, d.Auth.LoadPrincipal)
	gw.SetCredentialOpener(rdpOpener{d.RDPCreds})
	d.Tenancy.OnChange(svc.Changed)
	d.Users.OnChange(svc.Changed)
	d.Mesh, d.Remote, d.Gateway, d.MeshSecrets = client, svc, gw, sec
	return nil
}

// MeshServerConfig is the MeshCentral configuration EasyRMM writes.
func MeshServerConfig(cfg *config.Config, sec *remote.Secrets) meshcentral.ServerConfig {
	port := 443
	if p := cfg.MeshPublicURL.Port(); p != "" {
		port, _ = strconv.Atoi(p)
	}
	// Written on every start from the origins served then: a change in them
	// (IP access, the addresses) changes the file, and MeshCentral's start
	// script then restarts MeshCentral.
	var framing, mesh []string
	for _, o := range cfg.Origins() {
		framing = append(framing, originString(o.Console))
		if o.Mesh != nil {
			mesh = append(mesh, originString(o.Mesh))
		}
	}
	return meshcentral.ServerConfig{
		Hostname:       cfg.MeshPublicURL.Hostname(),
		Listen:         cfg.Mesh.InternalURL.Host,
		PublicPort:     port,
		TrustedProxy:   cfg.Mesh.InternalURL.Hostname(),
		FramingOrigins: framing,
		MeshOrigins:    mesh,
		CertURL:        cfg.Mesh.CertURL,
		LoginKey:       sec.LoginKey,
		SessionKey:     sec.SessionKey,
	}
}

// writeMeshConfig writes MeshCentral's config.json and the files its pages
// load from EasyRMM (ADR-0025). MeshCentral's start script restarts it when
// config.json changes; the web files are written first, so they are there
// when it does.
func writeMeshConfig(cfg *config.Config, sec *remote.Secrets, log *slog.Logger) error {
	content, err := MeshServerConfig(cfg, sec).Render()
	if err != nil {
		return err
	}
	web, err := meshcentral.WriteWeb(cfg.Mesh.ConfigDir)
	if err != nil {
		return err
	}
	if web {
		log.Info("wrote MeshCentral session view tuning", "dir", cfg.Mesh.ConfigDir)
	}
	changed, err := meshcentral.WriteConfig(cfg.Mesh.ConfigDir, content)
	if err != nil {
		return err
	}
	if changed {
		log.Info("wrote MeshCentral configuration", "dir", cfg.Mesh.ConfigDir)
	}
	return nil
}

// Handler builds the complete HTTP handler for every origin: the console
// and agent API on the public URL and, with IP access, on each IP address;
// the MeshCentral gateway on the matching MeshCentral origins.
func Handler(cfg *config.Config, d *Deps, log *slog.Logger) (http.Handler, error) {
	all := origins(cfg, d.PKI, d.Gateway != nil)
	var addresses []enrollapi.Address
	var agentAddresses []agentapi.Address
	var frames []string
	for _, o := range all {
		addresses = append(addresses, enrollapi.Address{URL: o.Console, Pin: o.Pin, KeyPin: o.KeyPin})
		agentAddresses = append(agentAddresses, agentapi.Address{URL: o.Console, Pin: o.Pin, KeyPin: o.KeyPin})
		if o.Mesh != "" {
			frames = append(frames, o.Mesh)
		}
	}
	var caPEM []byte
	var caInfo *enrollapi.Authority
	if d.PKI != nil {
		caPEM = d.PKI.CAPEM()
		caInfo = &enrollapi.Authority{Fingerprint: d.PKI.Fingerprint(), URL: agentproto.PathCA, CertURL: agentproto.PathCACert}
	}

	mux := http.NewServeMux()
	authapi.New(d.Auth, d.Sessions, authapi.Features{RemoteAccess: d.Remote != nil}).Register(mux)
	tenancyapi.New(d.Tenancy, d.Docs).Register(mux)
	docsapi.New(d.Docs).Register(mux)
	searchapi.New(search.NewService(d.DB, d.Tenancy, d.Jobs, d.Users, d.Docs)).Register(mux)
	assetsapi.New(d.Assets, d.Docs).Register(mux)
	warrantyapi.New(d.Warranty).Register(mux)
	wallpaperapi.New(d.Wallpaper).Register(mux)
	devicesapi.New(d.Devices).Register(mux)
	moves, envPair := nameMoves(cfg, d, agentAddresses)
	d.nameMoves = moves
	// Install commands, reset links and the authenticator issuer name the
	// primary console name, which follows a move (ADR-0061).
	d.Auth.SetPrimary(moves.PrimaryName)
	// Sign-ins start at the primary name, and at another only once the provider
	// has accepted that name's redirect URI (slice 6).
	d.SSO.SetPrimary(moves.PrimaryName)
	// Security keys follow the console's names too: new ones are registered at
	// the primary, old ones keep working there (slice 7).
	d.Auth.SetWebAuthnNames(func() auth.WebAuthnNames {
		primary, origins, narrowed := moves.ConsoleNames()
		return auth.WebAuthnNames{Primary: primary, Origins: origins, Narrowed: narrowed}
	})
	enrollapi.New(d.Agents, d.AgentBuilds, cfg.PublicURL.String(), addresses, caInfo).WithPrimary(moves.PrimaryName).Register(mux)
	if d.Remote != nil {
		remoteapi.New(d.Remote).WithStepUp(d.Sessions).Register(mux)
		rdpcredsapi.New(d.RDPCreds, d.Sessions).Register(mux)
	}
	// The relay's routes and the Remote Desktop app's do not depend on remote access (MeshCentral): a console and a device's own
	// remote desktop open in the operator's app with it off.
	var consoleFlag hypervapi.ConsoleFlag
	if d.RDPCreds != nil {
		consoleFlag = d.RDPCreds
	}
	hypervapi.NewRelay(d.HyperVRelay, d.Sessions, consoleFlag).Register(mux)
	rdgwapi.New(d.HyperVRelay, d.Sessions).Register(mux)
	incidentapi.New(d.Sessions).WithRemoteKeys(d.RemoteKeys).WithAuthority(d.TLSAuthority).
		WithEngine(enginecreds.New(cfg.UpdaterStatusDir, cfg.UpdaterRequestsDir, d.Audit)).Register(mux)
	quickassistapi.New(d.QuickAssist, d.Sessions, d.AgentBuilds).Register(mux)
	usersapi.New(d.Users, d.Setup).Register(mux)
	auditapi.New(d.Audit, d.AuditRestore, d.Sessions).Register(mux)
	serverlogapi.New(d.ServerLog).Register(mux)
	jobsapi.New(d.Jobs, d.Sessions).Register(mux)
	hypervapi.New(d.HyperV, d.Jobs, d.Sessions).Register(mux)
	hypervapi.NewGuests(d.HyperVGuests, d.Sessions).Register(mux)
	// A guest installs from one of the server's own addresses, never one a request names; the key pin is the address's.
	d.HyperVInstall.SetAddresses(hypervInstallAddresses(agentAddresses))
	d.HyperVInstall.SetReach(hypervInstallReach(d))
	if d.RDPCreds != nil {
		d.HyperVInstall.SetResolver(agentinstall.NewSavedAccounts(d.RDPCreds))
	}
	hypervapi.NewInstall(d.HyperVInstall, d.Sessions).Register(mux)
	// A computer moved from TacticalRMM installs from one of the server's own addresses, as a Hyper-V guest does.
	d.TRMMImport.SetAddresses(trmmImportAddresses(agentAddresses))
	trmmimportapi.New(d.TRMMImport, d.Sessions).Register(mux)
	cabackupsapi.New(d.CABackups).Register(mux)
	scheduleapi.New(d.Schedule, d.Sessions, d.Notify).Register(mux)
	modreadapi.New(d.ModSnap).Register(mux)
	linuxfwapi.New(d.LinuxFirewall, d.Sessions).Register(mux)
	fwcatalogapi.New().Register(mux)
	changesapi.New(d.Changes, d.Sessions).Register(mux)
	fwpolicyapi.New(d.FwPolicy, d.Sessions).Register(mux)
	ntpapi.New(d.NTP).Register(mux)
	diskselftestapi.New(d.DiskSelfTest).Register(mux)
	winutilapi.New(d.WinUtil).Register(mux)
	captureapi.New(d.Capture, d.Viewer, d.Sessions).Register(mux)
	agentrestartapi.New(d.AgentRestart).Register(mux)
	inventoryapi.New(d.Inventory).Register(mux)
	hardwareapi.New(d.Hardware).Register(mux)
	bmcapi.New(d.BMC).Register(mux)
	tlstrustapi.New(d.TLSTrust).Register(mux)
	complianceapi.New(d.Compliance, d.ComplianceFix, d.ComplianceAssess).Register(mux)
	postureapi.New(d.Posture).Register(mux)
	agentlogsapi.New(d.AgentLogs).Register(mux)
	collectedlogsapi.New(logstore.NewService(d.LogStore, d.DB).WithAudit(d.Audit)).Register(mux)
	modulesapi.New(d.Modules).Register(mux)
	defenderapi.New(d.DefenderLog, d.Modules).Register(mux)
	backupapi.New(backup.NewCards(d.DB, d.Modules)).Register(mux)
	adapi.New(d.ActiveDirectory, d.Keystore, d.Jobs).Register(mux)
	gpoapi.New(d.GroupPolicy).Register(mux)
	alertsapi.New(d.Monitoring).Register(mux)
	automationapi.New(d.Automation, d.AutomationEngine).Register(mux)
	reportsapi.New(d.Reports, d.ReportSched, d.Sessions).Register(mux)
	softwareAPI := softwareapi.New(d.Software)
	softwareAPI.UsePackageSearch(pkgsearch.New(pkgsearch.SettingsFunc(d.Software.PackageSearchEnabled), d.Notify.Environment().Snapshot, Version))
	softwareAPI.UseDeviceSearch(deviceSearch(d.Jobs))
	if d.PkgIndex != nil {
		softwareAPI.UsePackageIndex(d.PkgIndex)
	}
	if d.PkgManagers != nil {
		softwareAPI.UsePackageManagers(d.PkgManagers)
	}
	if d.OfficeFeed != nil {
		softwareAPI.UseOfficeOptions(d.OfficeFeed.Options)
	}
	softwareAPI.Register(mux)
	firewallapi.New(firewall.NewService(d.DB, d.Audit)).Register(mux)
	auditfwdapi.New(d.AuditFwd).Register(mux)
	logsettingsapi.New(d.LogSettings, d.LogStore).Register(mux)
	mailserverapi.New(d.Mail).Register(mux)
	tlsapi.New(pageTLS(cfg, d.TLS), string(cfg.TLSMode)).WithNames(moveNames(cfg)).Register(mux)
	updaterapi.New(cfg.UpdaterStatusDir, cfg.UpdaterRequestsDir, Version, d.Audit, d.Sessions).WithGuards(rollbackGuards(d)).Register(mux)
	d.HostWatchdog.Register(mux, d.Sessions)
	tlsmoveapi.New(d.TLSMove, d.Sessions).Register(mux)
	tlsaddnameapi.New(d.TLSAdd, d.Sessions).Register(mux)
	serverID, _, _ := serverenv.ServerID(cfg.DataDir) // the record's key; a failure is logged by runEnvRecord
	namemoveapi.New(moves, envPair, d.Sessions).WithAddresses(consoleAddresses(agentAddresses)).WithRemote(d.Remote != nil).
		WithAgents(d.Agents).WithServerID(serverID).Register(mux)
	tlsdnsapi.New(d.TLSDNS, d.Sessions).Register(mux)
	jobkeyapi.New(d.JobKeys, d.Sessions, d.DB).Register(mux)
	easypatchapi.New(d.EasyPatch).Register(mux)
	// Providers set up before there were names to move to keep working at the
	// name their redirect URI was registered for (slice 6).
	if err := d.SSO.SeedConfirmed(context.Background(), originString(cfg.PublicURL)); err != nil {
		log.Warn("single sign-on: recording the name the providers are registered for failed", "error", err)
	}
	ssoapi.New(d.SSO, d.Sessions, cfg.PublicURL).WithNames(ssoNames(moves, agentAddresses)).Register(mux)
	agentupdatesapi.New(d.Agents, d.Devices).Register(mux)
	agentfilesapi.New(d.AgentFiles).Register(mux)
	removalapi.New(d.Agents, d.Devices, d.Sessions).Register(mux)
	repairsapi.New(d.Recovery).Register(mux)
	mux.Handle("GET /api/v1/health", httpapi.Handle(func(w http.ResponseWriter, _ *http.Request) error {
		httpapi.WriteJSON(w, http.StatusOK, map[string]string{"status": "ok", "version": Version})
		return nil
	}))
	// Unknown API paths get a JSON 404, never the web interface.
	mux.Handle("/api/", httpapi.Handle(func(http.ResponseWriter, *http.Request) error {
		return httpapi.ErrNotFound
	}))
	files, err := webui.FS(cfg.WebDir)
	if err != nil {
		return nil, fmt.Errorf("web interface: %w", err)
	}
	keystoreapi.New(d.Keystore).Register(mux)
	sshkeysapi.New(d.SSHKeys).Register(mux)
	linuxsshapi.New(d.LinuxSSH).Register(mux)
	agentsettingsapi.New(d.AgentSettings).Register(mux)
	agentprotectionapi.New(d.AgentProtection, d.Sessions).Register(mux)
	helpapi.New(d.Helpdesk).Register(mux)
	apikeyapi.New(d.APIKeys).Register(mux)
	notifyapi.New(d.Notify).Register(mux)
	mux.Handle("/", webui.Handler(files))

	trusted := cfg.TrustedProxies
	if cfg.TLSMode != config.TLSOffload {
		trusted = nil // nobody sits in front of us
	}
	app := httpapi.Chain(mux,
		httpapi.SecurityHeaders(!cfg.DevInsecureCookie, strings.Join(frames, " "), d.added.Meshes),
		webui.Announce(webui.Build(files)),
		d.Sessions.Load,
		d.Sessions.CSRF,
	)
	agentAPI, err := agentapi.New(d.Agents, d.AgentBuilds, agentAddresses, caPEM, log)
	if err != nil {
		return nil, err
	}
	agentAPI.WithJobs(d.Jobs).WithInventory(d.Inventory).WithHardware(d.Hardware).WithBMC(d.BMC).WithAgentLogs(d.AgentLogs).WithCollectedLogs(d.LogStore).WithLogPosture(d.Posture).WithEasyPatch(d.EasyPatch).WithRepairs(d.Recovery).WithChannel(d.AgentChannel).WithQuickAssist(d.QuickAssist).WithHypervRelay(d.HyperVRelay).WithEscrow(d.Keystore).WithTrust(d.TLSTrust).WithMoves(moves).WithPackages(d.Software).WithCaptures(d.Capture).WithHelp(d.Helpdesk).WithOfficePayloads(d.OfficePayloads).WithWallpapers(d.Wallpaper)
	if d.TLSAdd != nil {
		agentAPI.WithServedNames(d.TLSAdd.Trusted)
	}
	// MeshAgents follow MeshCentral's address when it changes (ADR-0061); it
	// is .env's until a move's step 2 (slice 5).
	if cfg.Mesh.Enabled {
		d.meshFollow = newMeshFollower(cfg, d, moves, log)
		d.meshFollow.publish(d.meshFollow.url())
	}
	if d.TLS != nil {
		d.certRetire = &certRetirer{moves: moves, env: envPair, tls: d.TLS, log: log}
		if d.Auth != nil {
			d.certRetire.keys = d.Auth.HasKeysAt
		}
	}
	if cfg.Authentik.Enabled() && cfg.Authentik.NamesDir != "" {
		d.authentikNames = newAuthentikNames(cfg.Authentik.NamesDir, moves, envPair, d.SSO.ConfirmDeployment, log)
		d.authentikNames.Sync(context.Background())
	}
	// Agents carry no browser session: their routes skip the session and
	// CSRF layers and authenticate every request themselves.
	agentHandler := httpapi.Chain(agentAPI.Handler(), httpapi.SecurityHeaders(!cfg.DevInsecureCookie, ""))
	// EasyPatch agents reach the patching engine in this deployment through
	// EasyRMM's own addresses (ADR-0039).
	target, err := url.Parse(cfg.Patching.URL)
	if err != nil {
		return nil, fmt.Errorf("EASYRMM_PATCHING_URL: %w", err)
	}
	patchingAgents := easypatch.NewAgentProxy(target, !cfg.DevInsecureCookie, log)
	// The names served besides the origins (config.ExtraHostnames): an
	// imported EasyPatch's, for its agents.
	extra := hostHandlers{}
	agentHost := easypatch.AgentHost(patchingAgents, originString(cfg.PublicURL))
	for _, name := range cfg.Patching.AgentHostnames {
		extra[name] = agentHost
	}
	// Authentik's sign-in name (ADR-0044).
	if a := cfg.Authentik; a.Enabled() {
		extra[a.Hostname] = authentikProxy(a.Upstream, !cfg.DevInsecureCookie, log)
	}
	rt := newRouter(all)
	rt.added = d.added.All
	d.Sessions.WithExtraOrigins(d.added.Consoles)
	hosts := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// Step 5: a name that was retired answers 421 with the way back for a
		// computer. The well-known paths (ACME, related origins) are answered.
		if !strings.HasPrefix(r.URL.Path, "/.well-known/") {
			if primary, gone := moves.RetiredFor(r.Host); gone {
				httpapi.WriteError(w, r, &httpapi.Error{Status: http.StatusMisdirectedRequest, Code: "name_retired",
					Message: "This name is no longer used. Use " + primary + ". On a computer, run: easyrmm-agent set-server " + primary})
				return
			}
		}
		m, ok := rt.match(r.Host)
		if !ok {
			if h, ok := extra.match(r.Host); ok {
				h.ServeHTTP(w, r)
				return
			}
			httpapi.WriteError(w, r, &httpapi.Error{Status: http.StatusMisdirectedRequest, Code: "unknown_host", Message: "This server does not serve that address."})
			return
		}
		r = httpapi.WithOrigin(r, m.origin)
		if !m.mesh && !strings.HasPrefix(r.URL.Path, agentproto.PathPrefix) && (patchingAgents == nil || !easypatch.AgentPath(r.URL.Path)) {
			// Step 4: an old console name sends browsers to the new one.
			if to, ok := moves.RedirectFor(r.Host, r.URL.RequestURI()); ok {
				http.Redirect(w, r, to, http.StatusPermanentRedirect) //nolint:gosec // G710: the primary console name this server records and the request's own path
				return
			}
		}
		switch {
		case m.mesh:
			// Remote access: agents, and browsers holding a session grant.
			d.Gateway.ServeHTTP(w, r)
		case patchingAgents != nil && easypatch.AgentPath(r.URL.Path):
			// Before the session, CSRF and console layers: an EasyPatch
			// agent carries none of what they check.
			patchingAgents.ServeHTTP(w, r)
		case strings.HasPrefix(r.URL.Path, agentproto.PathPrefix):
			agentHandler.ServeHTTP(w, r)
		default:
			app.ServeHTTP(w, r)
		}
	})
	// The Remote Desktop app's gateway answers on the primary console name, before the redirect of an old name (mstsc cannot
	// follow one) and before the session and CSRF layers (ADR-0107). The files name the server by that same name.
	return httpapi.Chain(d.remoteDesktopGateway(cfg, moves.PrimaryName, hosts, log),
		httpapi.Recover,
		httpapi.RealIP(trusted),
		httpapi.RequestContext(log),
	), nil
}

// Run starts the server and blocks until ctx is canceled.
func Run(ctx context.Context, cfg *config.Config, log *slog.Logger) error {
	// The console's server log (ADR-0124) gets a copy of every line from here
	// on. What is logged before the database is open waits in the queue. The
	// default logger, which a few places write to, is recorded too.
	records := serverlog.NewRecorder()
	log = records.Wrap(log)
	previous := slog.Default()
	slog.SetDefault(log)
	defer slog.SetDefault(previous)
	log.Info("starting EasyRMM server", "version", Version, "tls_mode", cfg.TLSMode, "public_url", cfg.PublicURL.String())
	if cfg.IPAccess {
		if len(cfg.IPAddresses) == 0 && cfg.TLSMode != config.TLSOffload {
			log.Warn("IP access is on but no IP address was found; set EASYRMM_IP_ADDRESSES")
		}
		for _, o := range cfg.Origins()[1:] {
			log.Info("IP access", "console", originString(o.Console))
		}
	}
	if err := os.MkdirAll(cfg.DataDir, 0o700); err != nil {
		return fmt.Errorf("creating data directory: %w", err)
	}
	migCfg, err := pgx.ParseConfig(cfg.DatabaseMigrationURL)
	if err != nil {
		return fmt.Errorf("EASYRMM_DATABASE_MIGRATION_URL: %w", err)
	}
	// A restored database is checked before the migrations, so that none of
	// their records is appended to one first (ADR-0062). An unfinished
	// restore is a permanent refusal: waiting would not change it. A missing
	// identity row starts the server restricted: it refuses every audit
	// record until a super administrator says what happened in the console.
	var refused error
	restricted := false
	if err := waitFor(ctx, log, "database", func(ctx context.Context) error {
		restricted = false
		if err := checkRestored(ctx, migCfg, log); err != nil {
			switch {
			case errors.Is(err, audit.ErrRestoreUnfinished):
				refused = err
				return nil
			case errors.Is(err, audit.ErrIdentityMissing):
				restricted = true
			default:
				return err
			}
		}
		return database.MigrateWithConfig(ctx, migCfg, log)
	}); err != nil {
		return err
	}
	if refused != nil {
		return refused
	}
	db, err := database.Open(ctx, cfg.DatabaseURL, database.PoolOptions{MaxConns: cfg.DatabaseMaxConns, Version: Version})
	if err != nil {
		return err
	}
	defer db.Close()
	// Stopped after everything else, so the last lines are written; deferred
	// after the database's Close, so it runs before it.
	recording, stopRecording := context.WithCancel(context.WithoutCancel(ctx))
	recorded := make(chan struct{})
	go func() {
		defer close(recorded)
		records.Run(recording, db)
	}()
	defer func() { stopRecording(); <-recorded }()

	deps, err := Build(ctx, cfg, db, log)
	if err != nil {
		return err
	}
	deps.ServerLog.Use(records)
	if restricted {
		deps.Audit.Restrict(audit.ReasonIdentityMissing)
		log.Error("the audit log's identity row is missing, so the server starts restricted: no audit record is written and forwarding is held. A super administrator ends this under Settings, Audit log, or run `easyrmm-server audit restored`")
	}
	// The script library this build ships with (ADR-0094) is in the scripts
	// table before anything is served. Like a migration that fails, a
	// library that cannot be written stops the start.
	synced, err := deps.Jobs.SyncBuiltinScripts(ctx, builtinScripts())
	if err != nil {
		return err
	}
	if synced.Changed() {
		log.Info("built-in scripts brought up to this version", "added", synced.Added, "updated", synced.Updated, "removed", synced.Removed,
			"tasks_repinned", synced.Repinned, "tasks_without_script", synced.Orphaned)
	}
	if cfg.SMTP.Host != "" {
		log.Info("e-mail: the mail server is EASYRMM_SMTP_HOST's, from .env, which wins over the console", "host", cfg.SMTP.Host)
	} else if !deps.Mail.Available(ctx) {
		log.Info("e-mail: no mail server; until a super administrator sets one under Settings → Notifications → Mail server, password reset is off and administrators deliver invitation links themselves")
	}
	h, err := Handler(cfg, deps, log)
	if err != nil {
		return err
	}
	// The compliance content (ADR-0078): a file the edition may not carry is
	// refused and logged, and the server starts without it.
	if err := deps.Compliance.LoadContent(ctx, content.FS, compliance.Edition); err != nil {
		log.Error("compliance: loading the content failed", "error", err)
	}
	// Read before the listeners open, then followed (ADR-0052). Offline
	// policies count from when the server began serving agents.
	hold := updater.NewHold(cfg.UpdaterStatusDir, log)
	deps.Monitoring.FollowServing(hold.ServingSince)

	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	var wg sync.WaitGroup
	wg.Go(func() { hold.Run(ctx) })
	wg.Go(func() { deps.HostWatchdog.Run(ctx) })
	wg.Go(func() { runEnvRecord(ctx, cfg, db, log, deps.JobKeys.ID(), deps.Notify) })
	if deps.AgentChannel.Enabled() {
		// A hold ends the agents' connections (restart), and so does stopping.
		deps.AgentChannel.SetHeld(hold.Held)
		wg.Go(func() { deps.AgentChannel.Run(ctx) })
	}
	if deps.nameMoves != nil {
		wg.Go(func() { deps.nameMoves.Listen(ctx) })
	}
	if deps.certRetire != nil {
		wg.Go(func() { deps.certRetire.Run(ctx) })
	}
	if deps.authentikNames != nil {
		wg.Go(func() { deps.authentikNames.Run(ctx) })
	}
	var tasks []func(context.Context) error
	if deps.Remote != nil {
		meshCfg := cfg
		if deps.meshFollow != nil {
			meshCfg = deps.meshFollow.config()
		}
		if err := writeMeshConfig(meshCfg, deps.MeshSecrets, log); err != nil {
			// Remote access stays unavailable; everything else works.
			log.Error("remote access: writing the MeshCentral configuration failed", "error", err, "dir", cfg.Mesh.ConfigDir)
		}
		if deps.meshFollow != nil {
			wg.Go(func() { deps.meshFollow.Run(ctx) })
		}
		wg.Go(func() { deps.Mesh.Run(ctx) })
		wg.Go(func() { deps.Remote.Run(ctx) })
		wg.Go(func() { deps.Gateway.Run(ctx) })
		wg.Go(func() { deps.RemoteKeys.Run(ctx) })
		tasks = append(tasks, deps.Remote.CleanupGrants, deps.RDPCreds.Reseal)
	} else {
		log.Info("remote access is disabled (EASYRMM_MESH_ENABLED=false)")
	}
	tasks = append(tasks, deps.Warranty.Reseal, deps.Agents.Cleanup, deps.Docs.PurgeAttachments, deps.Docs.PurgePages, deps.Docs.CheckQuotaNotices, deps.Inventory.Purge, deps.Hardware.Purge, deps.AgentLogs.Purge, deps.DefenderLog.Cleanup, deps.Capture.Sweep, deps.ServerLog.Purge)
	wg.Go(func() { deps.Viewer.Run(ctx) })
	wg.Go(func() { deps.Agents.Run(ctx) })
	wg.Go(func() { deps.QuickAssist.Run(ctx) })
	wg.Go(func() { deps.Helpdesk.Run(ctx) })
	wg.Go(func() { deps.AgentFiles.Run(ctx, 30*time.Minute) })
	deps.JobKeys.SetHeld(hold.Held)
	wg.Go(func() { deps.JobKeys.Run(ctx) })
	wg.Go(func() { deps.Jobs.Run(ctx) })
	wg.Go(func() { deps.Changes.Run(ctx) })
	wg.Go(func() { deps.NTP.Run(ctx) })
	wg.Go(func() { deps.Schedule.Run(ctx) })
	wg.Go(func() { deps.ReportSched.Run(ctx) })
	wg.Go(func() { deps.DeviceCounts.Run(ctx) })
	wg.Go(func() { deps.Compliance.Run(ctx) })
	wg.Go(func() { deps.ComplianceFix.Run(ctx) })
	wg.Go(func() { deps.ComplianceAlerts.Run(ctx) })
	wg.Go(func() { deps.Posture.Run(ctx) })
	// The logs of an organization or site the main database deleted are purged
	// from the log store a little later (ADR-0060).
	wg.Go(func() { deps.LogSettings.RunPurges(ctx, deps.LogStore) })
	ld := logdetect.New(deps.LogStore, deps.DB, log)
	ld.SetNotices(deps.Notify)
	wg.Go(func() { ld.Run(ctx) })
	wg.Go(func() { deps.Monitoring.Run(ctx) })
	wg.Go(func() { deps.Warranty.Run(ctx) })
	wg.Go(func() { deps.ModSnap.Run(ctx) })
	wg.Go(func() { deps.HyperV.Run(ctx) })
	wg.Go(func() { deps.HyperVInstall.Run(ctx) })
	wg.Go(func() { deps.TRMMImport.Run(ctx) })
	if deps.HyperVRelay != nil {
		wg.Go(func() { deps.HyperVRelay.Run(ctx) })
		wg.Go(func() {
			<-ctx.Done()
			sctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
			defer cancel()
			deps.HyperVRelay.Shutdown(sctx)
		})
	}
	wg.Go(func() { deps.AutomationEngine.Run(ctx) })
	wg.Go(func() { deps.Recovery.Run(ctx) })
	wg.Go(func() { deps.Keystore.Run(ctx) })
	wg.Go(func() { deps.CABackups.Run(ctx) })
	// The networks, routes and names the address policy compares destinations
	// with are read again every minute, for notifications and for the
	// organizations' own syslog destinations.
	wg.Go(func() { deps.Notify.Environment().Run(ctx) })
	wg.Go(func() { deps.OfficePayloads.Run(ctx) })
	deps.Software.StartAutoInstall(ctx, log)
	if deps.OfficeFeed != nil {
		wg.Go(func() { deps.OfficeFeed.Run(ctx) })
	}
	if deps.PkgIndex != nil {
		wg.Go(func() { deps.PkgIndex.Run(ctx) })
	}
	if deps.PkgManagers != nil {
		wg.Go(func() { deps.PkgManagers.Run(ctx) })
	}
	deps.Notify.SetHeld(hold.Held)
	deps.Notify.SetSeenFloor(deps.Monitoring.SeenFloor)
	wg.Go(func() { deps.Notify.Run(ctx) })
	if deps.TLS != nil {
		deps.TLS.SetHeld(hold.Held)
		// A certificate that cannot be loaded never stops the server from
		// starting: it serves what it has, and the Certificates page and an
		// alert say what is wrong.
		if err := deps.TLS.Start(ctx); err != nil {
			log.Error("tls: the certificate service could not start", "error", err)
		}
		wg.Go(func() { deps.TLS.Run(ctx) })
		defer deps.TLS.Close()
	}
	wg.Go(func() { deps.AuditFwd.Run(ctx) })
	wg.Go(func() { deps.Audit.RunLeadCheck(ctx, log) })
	wg.Go(func() { deps.EasyPatch.Run(ctx) })
	wg.Go(func() { deps.EasyPatch.RunAgentPoll(ctx) })
	// The mail server in force: checked at start, after changes and daily,
	// signing in without sending; its answer is logged and in the console.
	wg.Go(func() { deps.Mail.Run(ctx) })
	// Waiting job polls end with the server, not 25 seconds later.
	wg.Go(func() {
		<-ctx.Done()
		deps.Jobs.Close()
		deps.Agents.Close()
	})
	wg.Go(func() { maintain(ctx, db, cfg.AuditRetention, log, tasks...) })
	healthErr := make(chan error, 1)
	if cfg.ListenHealth != "" {
		wg.Go(func() { healthErr <- serveHealth(ctx, cfg.ListenHealth, db, hold, log) })
	}
	e := &edge{cfg: cfg, handler: h, hold: hold, log: log, pki: deps.PKI, tls: deps.TLS, trust: deps.TLSTrust, moves: deps.TLSMove, moveCerts: deps.moveCerts, serving: deps.setServing}
	if deps.meshFollow != nil {
		e.meshHost = deps.meshFollow.host
	}
	wg.Go(func() { deps.TLSMove.Run(ctx, 0) })
	wg.Go(func() { deps.TLSAdd.Run(ctx, 0) })
	runErr := e.run(ctx)
	cancel()
	wg.Wait()
	// Reset e-mail already accepted is sent before the server exits.
	deps.Auth.Wait()
	if runErr != nil {
		return runErr
	}
	select {
	case err := <-healthErr:
		return err
	default:
		return nil
	}
}

// waitFor retries fn until it succeeds or ctx ends, for dependencies that
// start alongside us (the database container).
func waitFor(ctx context.Context, log *slog.Logger, what string, fn func(context.Context) error) error {
	delay := time.Second
	for attempt := 1; ; attempt++ {
		err := fn(ctx)
		if err == nil {
			return nil
		}
		if attempt >= 30 {
			return fmt.Errorf("%s unavailable: %w", what, err)
		}
		log.Warn("waiting for "+what, "attempt", attempt, "error", err)
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(delay):
		}
		delay = min(delay*2, 10*time.Second)
	}
}

// serveHealth serves probes on a loopback address:
// /healthz (process is up) and /readyz (database reachable). They answer
// while the updater holds the server, so that Compose finds it healthy;
// /readyz then says it is held.
func serveHealth(ctx context.Context, addr string, db *database.DB, hold *updater.Hold, log *slog.Logger) error {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte("ok\n"))
	})
	mux.HandleFunc("GET /readyz", func(w http.ResponseWriter, r *http.Request) {
		c, cancel := context.WithTimeout(r.Context(), 3*time.Second)
		defer cancel()
		if err := db.Ping(c); err != nil {
			http.Error(w, "database unavailable", http.StatusServiceUnavailable)
			return
		}
		if hold.Held() {
			_, _ = w.Write([]byte("ready, held by the updater\n"))
			return
		}
		_, _ = w.Write([]byte("ready\n"))
	})
	srv := &http.Server{Addr: addr, Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	ln, err := listen(ctx, addr)
	if err != nil {
		return fmt.Errorf("health listener: %w", err)
	}
	log.Info("health endpoint listening", "addr", ln.Addr().String())
	go func() {
		<-ctx.Done()
		sctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		defer cancel()
		_ = srv.Shutdown(sctx)
	}()
	if err := srv.Serve(ln); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

// maintain removes expired sessions and reset tokens hourly and enforces
// audit retention daily.
func maintain(ctx context.Context, db *database.DB, retention time.Duration, log *slog.Logger, tasks ...func(context.Context) error) {
	var lastPurge time.Time
	tick := time.NewTicker(time.Hour)
	defer tick.Stop()
	for {
		if err := Cleanup(ctx, db); err != nil && ctx.Err() == nil {
			log.Error("maintenance: cleanup failed", "error", err)
		}
		for _, t := range tasks {
			if err := t(ctx); err != nil && ctx.Err() == nil {
				log.Error("maintenance: cleanup failed", "error", err)
			}
		}
		if time.Since(lastPurge) >= 24*time.Hour {
			n, err := PurgeAudit(ctx, db, retention)
			if err != nil && ctx.Err() == nil {
				log.Error("maintenance: audit retention failed", "error", err)
			} else if err == nil {
				lastPurge = time.Now()
				if n > 0 {
					log.Info("maintenance: removed audit records past retention", "count", n, "retention", retention.String())
				}
			}
		}
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
		}
	}
}

// Cleanup deletes sessions and reset tokens that ended more than a week
// ago. Recently ended sessions are kept so users can review them.
func Cleanup(ctx context.Context, db *database.DB) error {
	return db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `DELETE FROM sessions WHERE expires_at < now() - interval '7 days'
			OR idle_expires_at < now() - interval '7 days' OR revoked_at < now() - interval '7 days'`); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM password_reset_tokens WHERE expires_at < now() - interval '1 day'`); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `DELETE FROM recovery_links WHERE expires_at < now() - interval '1 day'`)
		return err
	})
}

// PurgeAudit removes audit records older than retention.
func PurgeAudit(ctx context.Context, db *database.DB, retention time.Duration) (int64, error) {
	var n int64
	err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT easyrmm_purge_audit(make_interval(secs => $1))`, retention.Seconds()).Scan(&n)
	})
	return n, err
}

// channelKey looks up the key that signs each message for a device, from the
// ring (ADR-0057): a connection outlives a rotation, so the key is not the
// one the server started with.
func channelKey(db *database.DB, ring *jobkeys.Ring) func(context.Context, uuid.UUID) (ed25519.PrivateKey, error) {
	return func(ctx context.Context, device uuid.UUID) (ed25519.PrivateKey, error) {
		var k ed25519.PrivateKey
		err := db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			c, err := ring.For(ctx, tx, device)
			if err != nil {
				return err
			}
			if !c.Key.Held() {
				return errors.New("the server holds no key to sign with")
			}
			k = c.Key.Private
			return nil
		})
		return k, err
	}
}

// rollbackGuards reads the live values of ADR-0052's rollback guards: the job
// key's floor, the newest name move's generation and the last switch to a new
// certificate authority's.
func rollbackGuards(d *Deps) func(context.Context) (updaterapi.Guards, error) {
	return func(ctx context.Context) (updaterapi.Guards, error) {
		var g updaterapi.Guards
		floor := d.JobKeys.Floor().Generation
		g.JobKey = &floor
		err := d.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			var move int64
			if err := tx.QueryRow(ctx, `SELECT coalesce(max(generation), 0) FROM name_moves`).Scan(&move); err != nil {
				return err
			}
			g.Move = &move
			authority, err := pki.Generation(ctx, tx)
			g.Authority = &authority
			return err
		})
		return g, err
	}
}
