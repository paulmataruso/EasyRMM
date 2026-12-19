package transfer

import (
	"encoding/json"
	"os"
	"strings"
	"testing"
)

// The fault-injection findings of the image download (WP-I fix). The scripts run only on a Windows host, so these read the sources; the stand-in cases in
// scripts/ci/hyperv-standins/cases/iso.ps1 run the same functions on a model of BITS and of Hyper-V.

func runnerText(t *testing.T) string {
	t.Helper()
	b, err := os.ReadFile("../ops/runner/_hvrun.ps1")
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

// M1: the address is audited as its length and SHA-256, and still goes to the computer as it is.
func TestIsoURLIsSensitive(t *testing.T) {
	const addr = "https://downloads.example.org/win.iso?token=s3cr3t"
	chk, err := validate(t, "iso_fetch", isoParams(map[string]any{"url": addr}))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(chk.Params), "token=s3cr3t") {
		t.Errorf("the address does not reach the computer: %s", chk.Params)
	}
	row, ok := chk.Audit["url"].(map[string]any)
	if !ok || row["sha256"] == nil || row["length"] == nil {
		t.Fatalf("the audit row records the address otherwise than as its length and SHA-256: %#v", chk.Audit["url"])
	}
	if enc, _ := json.Marshal(chk.Audit); strings.Contains(string(enc), "s3cr3t") || strings.Contains(string(enc), "downloads.example.org") {
		t.Errorf("the audit row holds the address: %s", enc)
	}
	// nothing else of the request is hidden
	if chk.Audit["path"] != `D:\ISO\win.iso` {
		t.Errorf("the path is not audited as it is: %v", chk.Audit["path"])
	}
}

// M1: no error of the download is copied as text (it may hold the address).
func TestIsoErrorsDoNotEchoTheAddress(t *testing.T) {
	s := steps(t)
	dl := between(t, s, "function Invoke-Step-iso_fetch-download", "\nfunction Invoke-Step-iso_fetch-complete")
	if !strings.Contains(dl, "catch { $kind = $_.Exception.GetType().Name }") {
		t.Error("the error of Start-BitsTransfer is not reduced to its kind")
	}
	cp := between(t, s, "function Invoke-Step-iso_fetch-complete", "\nfunction Invoke-Step-iso_fetch-hash")
	if !strings.Contains(cp, "catch { $kind = $_.Exception.GetType().Name }") {
		t.Error("the error of Complete-BitsTransfer is not reduced to its kind")
	}
	if strings.Contains(dl, "$_.Exception.Message") || strings.Contains(cp, "$_.Exception.Message") {
		t.Error("a step copies the text of an error")
	}
	b := body(t, "iso_fetch")
	if strings.Contains(b, "Stop-ForHyperVError") || !strings.Contains(b, "Stop-IsoFetchError $_") {
		t.Error("the starting script copies an error's text")
	}
	if f := between(t, lib(t), "function Stop-IsoFetchError", "\n}"); strings.Contains(f, ".Message") {
		t.Error("Stop-IsoFetchError copies an error's text")
	}
	// the runner hides an address in any error text it keeps
	r := between(t, runnerText(t), "function ConvertTo-StopError", "\nfunction Get-StepsModulePath")
	if !strings.Contains(r, "(address hidden)") {
		t.Error("the runner keeps an address in an error text")
	}
}

// M2: the job is told to refuse redirects, the flag is read back, and a job that is not set never runs.
func TestIsoBitsRefusesRedirects(t *testing.T) {
	s := steps(t)
	f := between(t, s, "function Set-IsoBitsNoRedirect", "\nfunction Invoke-Step-iso_fetch-download")
	for _, want := range []string{"IBackgroundCopyJobHttpOptions", "F1BD1079-9F01-4BDC-8036-F09B70095066", "4991D34B-80A1-4291-83B6-3328366B9097", "5CE34C0D-0DC9-4C1F-897C-DAA1B78CEE7C",
		"SetSecurityFlags(uint flags)", "GetSecurityFlags(out uint flags)", "flags & ~0x0700u) | 0x0200u", "-band 0x0700) -eq 0x0200"} {
		if !strings.Contains(f, want) {
			t.Errorf("the redirect setting lacks %s", want)
		}
	}
	// SetSecurityFlags is the seventh method of the interface (the table's order): six placeholders before it
	iface := between(t, f, "interface IBackgroundCopyJobHttpOptions {", "}")
	if i := strings.Index(iface, "void SetSecurityFlags"); i < 0 || strings.Count(iface[:i], "void ") != 6 {
		t.Errorf("SetSecurityFlags is not the seventh method:\n%s", iface)
	}
	dl := between(t, s, "function Invoke-Step-iso_fetch-download", "\nfunction Invoke-Step-iso_fetch-complete")
	before(t, dl, "Suspend-BitsTransfer", "Set-IsoBitsNoRedirect $id")
	before(t, dl, "Set-IsoBitsNoRedirect $id", "Resume-BitsTransfer")
	before(t, dl, "Add-OpOutput $E 'bitsJob' $id 0", "Set-IsoBitsNoRedirect")
	before(t, dl, "Resume-BitsTransfer", "return @{ jobId")
	for _, want := range []string{"if (-not $set) {", "Remove-BitsTransfer -BitsJob $bad", "nothing was downloaded"} {
		if !strings.Contains(dl, want) {
			t.Errorf("a job that cannot be set is not refused: lacks %s", want)
		}
	}
}

// M3: the cap is read while the job goes, an unknown size cannot overflow, and a job that does not go is not watched to the ceiling.
func TestIsoSizeCapDuringDownload(t *testing.T) {
	r := runnerText(t)
	for _, want := range []string{"function ConvertTo-StepBytes", "[uint64][long]::MaxValue", "function Get-StepByteCap", "'Get-Cap-'", "function Get-StepCapVerdict", "function Stop-StepOverCap",
		"function Test-StepJobStuck", "'Suspended'", "'TransientError'", "Resume-BitsTransfer", "Remove-BitsTransfer -BitsJob $job"} {
		if !strings.Contains(r, want) {
			t.Errorf("the runner lacks %s", want)
		}
	}
	w := between(t, r, "function Watch-Step", "\n# ---- rolling back")
	before(t, w, "Get-StepCapVerdict $facts $cap", "Stop-StepOverCap")
	before(t, w, "Stop-StepOverCap", "if (Test-JobActive $state) {")
	// the runner's cast: no plain [long] of a BITS count remains
	rj := between(t, r, "function Read-StepJob", "\nfunction Get-StepByteCap")
	if strings.Contains(rj, "[long]$j.Bytes") {
		t.Error("a BITS byte count is cast to [long] without the guard")
	}
	// opt-in: only a step with a cap function has one, and the cap of this download is the size limit
	if !strings.Contains(r, "if (-not (Test-StepFunction $fn)) { return $null }") {
		t.Error("the cap is not opt-in")
	}
	s := steps(t)
	c := between(t, s, "function Get-Cap-iso_fetch-download", "\n}")
	for _, want := range []string{"max = [long]$lim.maxBytes", "code = 'iso_too_large'", "unknownCode = 'iso_size_unknown'"} {
		if !strings.Contains(c, want) {
			t.Errorf("the cap of the download lacks %s", want)
		}
	}
	cp := between(t, s, "function Invoke-Step-iso_fetch-complete", "\nfunction Invoke-Step-iso_fetch-hash")
	if strings.Contains(cp, "[long]$job.Bytes") {
		t.Error("the complete step casts a BITS count to [long] without the guard")
	}
	for _, want := range []string{"ConvertTo-IsoBytes $job.BytesTotal", "'iso_size_unknown'", "Remove-IsoPartial $E"} {
		if !strings.Contains(cp, want) {
			t.Errorf("the complete step lacks %s", want)
		}
	}
	before(t, cp, "'iso_size_unknown'", "Complete-BitsTransfer")
}

// M4: a read error of Hyper-V is a refusal, never "not mounted".
func TestIsoMountTableReadErrorRefuses(t *testing.T) {
	mt := between(t, lib(t), "function Get-IsoMountTable", "\nfunction Get-IsoMounts")
	if strings.Contains(mt, "SilentlyContinue") || strings.Contains(mt, "Hyper-V\\Get-VM)") {
		t.Errorf("a read of the mount table can fail silently:\n%s", mt)
	}
	if n := strings.Count(mt, "catch { Stop-IsoReadFailed }"); n != 2 {
		t.Errorf("%d reads stop on an error", n)
	}
	if !strings.Contains(lib(t), "function Stop-IsoReadFailed { Stop-With 'command_failed'") {
		t.Error("the refusal is not a refusal")
	}
	// both users of the table refuse before anything changes
	d := body(t, "iso_delete")
	before(t, d, "Get-IsoMountTable", "Remove-FileSafely")
	a := body(t, "iso_attach")
	before(t, a, "Get-IsoMountTable", "Add-VMDvdDrive")
}

// m5, m6: the open-operation check and the change are under the journal mutex, in attach and in eject; eject takes the image out in place, falling back to a same-slot re-add like vm_dvd_set.
func TestIsoAttachEjectUnderTheMutexAndInPlace(t *testing.T) {
	for _, n := range []string{"iso_attach", "iso_eject"} {
		b := body(t, n)
		before(t, b, "$mx = Lock-OpJournal", "Get-IsoVmOpen $vmId")
		before(t, b, "Get-IsoVmOpen $vmId", "Set-VMDvdDrive")
		if !strings.Contains(b, "Unlock-OpJournal $mx") || !strings.Contains(b, "'iso_move_open'") {
			t.Errorf("%s lacks the unlock or the move refusal", n)
		}
	}
	a := body(t, "iso_attach")
	before(t, a, "Get-IsoVmOpen $vmId", "Add-VMDvdDrive")
	before(t, a, "Add-VMDvdDrive", "Unlock-OpJournal $mx")
	e := body(t, "iso_eject")
	if !strings.Contains(e, "Set-VMDvdDrive -VMDvdDrive $drive -Path ([System.Management.Automation.Language.NullString]::Value)") {
		t.Error("the image is not taken out of the drive in place first")
	}
	// In-place eject is not reliable on every Hyper-V, so iso_eject falls back the same way vm_dvd_set does: take the drive out and add an empty one at the same slot.
	before(t, e, "Set-VMDvdDrive -VMDvdDrive $drive", "Remove-VMDvdDrive")
	before(t, e, "Remove-VMDvdDrive", "Add-VMDvdDrive")
	for _, want := range []string{"$n = [int]$drive.ControllerNumber", "$l = [int]$drive.ControllerLocation", "-ControllerNumber $n -ControllerLocation $l"} {
		if !strings.Contains(e, want) {
			t.Errorf("the eject fallback does not re-add at the same slot: missing %q", want)
		}
	}
	before(t, e, "Set-VMDvdDrive", "Unlock-OpJournal $mx")
}
