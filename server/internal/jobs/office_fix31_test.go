package jobs

// officeFix31Cases are the cases for the rc.31 proof fixes (docs/notes/fix-office-rc31.md).
// plan runs Resolve-OfficePlan; c2r puts a Click-to-Run registry fixture on the facts.
func officeFix31Cases(
	plan func(rm func(m map[string]any), fm func(m map[string]any)) string,
	c2r func(fixture string) func(m map[string]any),
	factsJSON func(fm func(m map[string]any)) string,
) []officeCase {
	var cs []officeCase
	add := func(name, expr, want string, contains bool) { cs = append(cs, officeCase{name, expr, want, contains}) }
	psLines := func(file string) string {
		return "@(Get-Content -LiteralPath (Join-Path $fix " + psq(file) + "))"
	}

	// The ODT log error: first error, its code, a plain cause. Never the telemetry tail.
	add("odt log 400 names the code and the missing file", "Format-OdtError "+psLines("odt-log-400.txt"),
		"First error in the Office setup log: code 400; the Office download server has no file v64_16.0.20625.20174.cab, so that build is not offered on this channel.", false)
	add("odt log 317 quotes the log's own words", "Format-OdtError "+psLines("odt-log-317.txt"),
		"First error in the Office setup log: code 317; C2RClient returned a failing exit code.", false)
	add("odt log skips routine errors that are not Unexpected", "Format-OdtError (@(\"t\tU\tt\t\tClick-To-Run Non Task Error\ttag\tMedium\twWinMain {`\"ErrorCode`\": 2, `\"ErrorMessage`\": `\"Match in culture O15`\"}\")+"+psLines("odt-log-317.txt")+")",
		"First error in the Office setup log: code 317; C2RClient returned a failing exit code.", false)
	add("odt log file name stops at the file name", "Format-OdtError @(\"t\tU\tt\t\tClick-To-Run Non Task Error\ttag\tUnexpected\tx {`\"ErrorCode`\": 400}\", \"t\tU\tt\t\tG\ttag\tMedium\tx sourcePath http://f.c2r.ts.cdn.office.net/pr/ab/Office/Data/v64_16.0.1.2.cab','Attempt':'1'} y\")",
		"First error in the Office setup log: code 400; the Office download server has no file v64_16.0.1.2.cab, so that build is not offered on this channel.", false)
	add("odt log without an error", "Format-OdtError @('12/07/2026 20:23:40.390	SETUP	0x1		Activity	abc	Medium	ActivityEnded {}')", "The Office setup log names no error.", false)
	add("odt log text is never a telemetry line", "(Format-OdtError "+psLines("odt-log-400.txt")+") -match 'Telemetry|SendEvent|ActivityEnded'", "False", false)

	// A cancelled install leaves no product: Install removes it first, and removeOld=c2r works from it.
	add("plan partly installed goes on from the download", plan(nil, c2r("c2r-partial.json")), "partial|False|False", false)
	add("plan partly installed with removeOld c2r", plan(func(m map[string]any) { m["removeOld"] = "c2r" }, c2r("c2r-partial.json")), "partial|False|True", false)

	// Another language on an installed Office is added (Learn: deploy languages to existing installations).
	m365 := func(m map[string]any) {
		m["products"] = []string{"O365ProPlusRetail"}
		m["channel"] = "Current"
		m["languages"] = []string{"en-us"}
		officeAct(m, "signin", "", 0)
	}
	de := func(m map[string]any) {
		m365(m)
		m["languages"] = []string{"en-us", "de-de"}
	}
	add("plan same language is already installed", plan(m365, c2r("c2r-m365.json")), "already|False|False", false)
	add("plan other language is added", plan(de, c2r("c2r-m365.json")), "proceed|True|False", false)
	add("xml other language keeps the installed ones",
		"$r = ConvertFrom-OfficeArgument "+psq(officeReq(de))+"; $f = "+psq(factsJSON(c2r("c2r-m365.json")))+" | ConvertFrom-Json; New-OfficeConfigXml $r (Resolve-OfficePlan $r $f)",
		`<Configuration><Add OfficeClientEdition="64" Channel="Current" Version="MatchInstalled"><Product ID="O365ProPlusRetail"><Language ID="en-us" /><Language ID="de-de" /></Product></Add><Property Name="FORCEAPPSHUTDOWN" Value="FALSE" /><Display Level="None" AcceptEULA="TRUE" /></Configuration>`, false)
	add("outcome language missing after setup", "$o = Get-OfficeOutcome @{ TimedOut = $false; SetupExit = 0; Requested = @('O365ProPlusRetail'); Installed = @('O365ProPlusRetail'); Languages = @('en-us'); NewLanguages = @('de-de'); Mode = 'signin'; Licensed = $true }; '{0}|{1}' -f $o.Code, $o.Message",
		"1|Office setup finished (exit 0) but the language de-de is not installed.", false)

	// Activation is judged by the real error code of ospp.vbs /act.
	add("act success", "$a = Read-OsppActResult "+psq("---Processing---\n<Product activation successful>")+"; '{0}|{1}' -f $a.Ok, $a.Code", "True|", false)
	for _, c := range []struct{ code, desc, says string }{
		{"0xC004F038", "The Software Licensing Service reported that the computer could not be activated. The count reported by your Key Management Service (KMS) is insufficient.", "has not yet counted enough computers"},
		{"0xC004F074", "The Software Licensing Service reported that the computer could not be activated. No Key Management Service (KMS) could be contacted.", "no KMS host could be reached"},
		{"0x8007232B", "DNS name does not exist.", "was not found in DNS"},
		{"0xC004F042", "The specified Key Management Service (KMS) cannot be used.", "cannot activate this Office edition"},
		{"0x80070005", "Access denied.", "activation failed with error 0x80070005: Access denied."},
	} {
		text := "---Processing---\nLICENSE NAME: Office 24\n<Product activation failed>\nERROR CODE: " + c.code + "\nERROR DESCRIPTION: " + c.desc
		add("act "+c.code, "$a = Read-OsppActResult "+psq(text)+"; Get-KmsErrorText $a.Code $a.Description", c.says, true)
	}
	add("act without a code", "Get-KmsErrorText '' ''", "activation failed and ospp.vbs gave no error code.", false)
	add("outcome 4 says the real reason", "$o = Get-OfficeOutcome @{ TimedOut = $false; SetupExit = 0; Requested = @('ProPlus2024Volume'); Installed = @('ProPlus2024Volume'); Languages = @(); Mode = 'kms'; KmsHost = 'kms.example.test'; Licensed = $false; ActText = 'no KMS host could be reached, so check the host name, the port and the network.' }; '{0}|{1}' -f $o.Code, $o.Message",
		"4|Office is installed but not activated against KMS host kms.example.test: no KMS host could be reached, so check the host name, the port and the network. Run Install again to retry the activation.", false)
	return cs
}
