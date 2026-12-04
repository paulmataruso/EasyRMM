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

## Where the result shows

Only controls that the packs your organization selected reach are counted: the controls of a selected pack, the ones a
selected framework maps, and the ones its profiles list. If the organization selected no pack, everything counts.
The same count is on the site's card, the **Compliance** column and "Compliance: failing" filter of the Devices list (and
a group's page), and the **Compliance** report. The Devices list also has **Defender** and **Backup** columns and filters
(needs attention, or one state), read from the last stored status of each; they send nothing to the computers.

## Lifting a guard

Some fixes are held back by a guard on purpose: the firewall change that waits for the ports in use to be confirmed,
the account lockout that is not set where failed sign-ins from public addresses were seen, and the refusal to change a
domain controller. In the fix dialog, an item that has such a guard shows **Lift: ...** with what it lets happen. Choose
it only for that item. Lifting a guard needs the computer's name typed, works on one computer at a time, and is written
to the audit log and the agreement. Items of the same computer in the same group of settings lift the same guards.

Two more guards protect the way in to a computer. The **sign-in rights guard** refuses a "deny" right (deny access from
the network, deny log on locally, through Remote Desktop, as a service or as a batch job) that names the Administrators
group, SYSTEM, the account the agent runs as, the only enabled administrator, or every local account; on the network
right it also refuses Remote Management Users, because that would stop WinRM. The **last administrator guard** refuses
to disable the built-in Administrator when no other enabled account is an administrator. Both refuse by default and
leave the setting as it is, with the reason in the result.

## BitLocker

The control **The system volume protected by BitLocker** has a fix. It is tier 3: type the computer's name and confirm
with your second factor. EasyRMM first refuses a computer that has no TPM. Then it stores the recovery key on the server
and checks that it is stored; only after that does the drive start to encrypt. If the key cannot be stored, nothing is
encrypted. Turning BitLocker off is not done from here: use the computer's BitLocker tab.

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
file's remarks say how many there are. **Assessment plan** saves the requirements to assess and the scope as an OSCAL
assessment plan, which the results file names as the plan it imports. The **Everything** ZIP holds the plan, the results
and the system security plan under the names they import each other by.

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

## Domain controllers

On a domain controller, a fix for a registry-based setting (Kerberos encryption types, LDAP signing, LDAP channel binding) writes
into EasyRMM's own Group Policy object, "EasyRMM Compliance - Domain Controllers". It is created if it is missing and linked to the
Domain Controllers OU, and it reaches every domain controller at the next refresh. EasyRMM never edits the Default Domain Policy or the
Default Domain Controllers Policy. The fix is made only on the controller chosen for the domain (Active Directory page), needs the
computer's name typed and your second factor, and the dialog shows the exact value that is written. To undo it, restore the earlier
version of the object from the computer's Group Policy tab.

Settings kept in a security template (user rights, account policies, security options) are not written by EasyRMM on a domain
controller. The queue shows "Fix in Group Policy Management" with the exact path to change there.

## Renaming the built-in accounts

The controls "The built-in Administrator account renamed" and "The built-in Guest account renamed" ask for the new name in the fix
dialog. Renaming is always allowed; the new name is in the result and in the audit log.
