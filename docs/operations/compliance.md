# Compliance: frameworks, score, OSCAL and keeping records

This page covers what an organization's **Compliance** tab shows beyond a scan and the fix queue. The
design is [ADR-0078](../architecture/adr/0078-compliance-engine.md). Everything here is done in the
console. Compliance results are an assessment aid: they say what EasyRMM could check on a computer, and
never that an organization is "compliant" with anything.

## Frameworks

A scan reads what the hardening checks found. Each framework then shows which of its requirements a
check can speak to. These ship with EasyRMM:

| Framework | What it carries |
|---|---|
| NIST SP 800-171 Rev. 2 and CMMC Level 2 | The 110 requirements, with the 297 assessment objectives of SP 800-171A |
| CMMC Level 1 | The 17 practices |
| NIST SP 800-53 Rev. 5 | The 177 base controls of the moderate baseline |
| NIST Cybersecurity Framework 2.0 | The 106 subcategories |
| HIPAA Security Rule | The technical safeguards |
| SOC 2 trust services criteria | 38 criteria by number, with EasyRMM's own short wording (indicative; **held for review**) |
| PCI DSS 4.0.1 | 63 requirements by number, with EasyRMM's own short wording (indicative; **held for review**) |
| ISO/IEC 27001:2022 | The 93 Annex A controls by number, with EasyRMM's own short wording (indicative; **held for review**) |
| Essential Eight | The 8 mitigation strategies, named in EasyRMM's own words; maturity levels are not scored (indicative; **held for review**) |
| Cyber Essentials | The 5 technical control themes as 22 short items in EasyRMM's own words (indicative; **held for review**) |

A setting on a computer is tied to a requirement only where the two really bear on each other. Most
items in 800-53, CSF, SOC 2 and the other indicative frameworks are for people to show (policies, training, reviews); they are listed as
not assessed, never given a result. For 800-171 a check decides only the objective it directly shows, such
as "the lockout policy is implemented"; the other objectives of that requirement stay with the assessor.

A framework whose review is pending (SOC 2, GDPR, the CIS cross-reference and the other indicative ones) is not offered in the
console, and a release build refuses it until the review is cleared.

## The score

The organization's tab, a site's card, a computer's Compliance tab and each framework show one score: the
share of the controls in place, worked out the same way as the security score on the Devices page. A
result that is unknown or too old counts as not in place. Here every control weighs the same.

## Download an OSCAL catalog

Under **Results by framework**, **Download OSCAL catalog** saves the chosen framework as an OSCAL
(NIST's machine-readable format, version 1.2.3) catalog: its requirements, NIST's text where the framework
carries it, and the 800-171 assessment objectives. It is offered to people who may export compliance
records, and only for frameworks of public documents that EasyRMM ships. Each download is written to the
audit log with the file's SHA-256. The CMMC export bundle's OSCAL files use the same version.

For NIST SP 800-171 Revision 2, CMMC Level 2 and CMMC Level 1, **Download OSCAL profile** saves the set of
requirements that apply, chosen from the catalog (NIST publishes an OSCAL catalog of 800-171 Revision 3
only, so the profile points to the catalog EasyRMM writes). It names the catalog file by its name, so keep
the two files in one folder. For CMMC each control carries a `level` property (1 or 2).

## CMMC and 800-171 assessments

Open an assessment's **Exports** tab for the OSCAL files: the system security plan, the plan of action
and **Assessment results**. The assessment results hold one finding for each objective that has a
determination (satisfied or not satisfied). An objective with no determination yet has no finding; the
file's remarks say how many there are. EasyRMM does not write an OSCAL assessment plan.

**Needs a determination per objective.** NIST's assessment objectives (SP 800-171A) were added to the
requirements after some drafts were started. If a draft recorded a determination for the whole of a
requirement that now has objectives, that determination no longer counts, and the requirement shows
**Needs a determination per objective** in the list and in its panel. **Copy "met" to each objective**
(the word is the old determination) gives each objective that has none of its own that same
determination, with the same source and attestation, as a starting point. Each copied note says it was
copied. Objectives that already have a determination are not changed. Check each objective afterwards.
The copy is written to the audit log. Approved assessments are not changed.

## Keeping records

Under **Keeping records**, set how many years to keep compliance records (1 to 50; the default is 6).
Nothing is removed by itself. A person who may approve compliance work sees how many old records there
are, and **Remove old records** deletes them after a confirmation and a fresh step-up. It removes:

* old results of past scans (the latest result of each control on each computer always stays), and
* evidence that is superseded or expired, older than the period, and not used by an assessment from
  inside the period.

Assessments, attestations and audit entries are never removed. The removal is written to the audit log
with how many records it took. It cannot be undone.
