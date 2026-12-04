#!/usr/bin/env python3
"""Writes the Linux STIG packs and the two Linux baseline profiles of the compliance engine (ADR-0078, ADR-0051).

Sources, both openly licensed:
  * DISA's STIGs for Ubuntu 22.04/24.04 and RHEL 8/9 (U.S. government works, public domain). Only rule ids are used.
  * ComplianceAsCode/content (BSD-3-Clause), whose control files say which rule names each STIG id is about:
      controls/stig_ubuntu2404.yml                  (V1R6)
      products/rhel9/controls/stig_rhel9.yml        (V2R10)
    Pinned by SHA-256 below. Their rule names are read to place each STIG id; their text is not copied.

Usage: gen-linux-packs.py CAC_DIR CONTENT_DIR
CAC_DIR holds the five YAML files (the four STIG files and controls/anssi.yml), each named by its path with "/" written as "__".
CONTENT_DIR is server/internal/compliance/content. The script writes packs/stig-ubuntu-2404, -2204, stig-rhel-9 and -8 (.json) and the two profiles into packs/profiles.json (replacing them if they are there).
Then run: go run ./server/cmd/packlint -update   (it rewrites manifest.json and NOTICE.generated).
It needs PyYAML.
"""
import hashlib
import json
import os
import re
import sys

import yaml

PINS = {
    "ubuntu2404": "4e4680036c028b8d6ae2498a0bea5fae18070221fa2e6c227d5c7ee660575830",
    "rhel9": "822b1a41f96437c25853730663fad59bc4dbbfc37eeb04dce94f1a47970700eb",
    "ubuntu2204": "5171c0623285209805866c398cb619dd525dba113901d1dd3e37955189e6c0e0",
    "rhel8": "79b26e58be2ecd52c07e98f947036e8a52dcec57151e108fe97f12befb6291a4",
    "anssi": "cba5dc4160eda32618355c0436e93fd8c99d7f26d80711194784291ea55b24b9",
}
DATE = "2026-12-03"
SRC = {
    "ubuntu2404": "controls/stig_ubuntu2404.yml",
    "rhel9": "products/rhel9/controls/stig_rhel9.yml",
    "ubuntu2204": "controls/stig_ubuntu2204.yml",
    "rhel8": "products/rhel8/controls/stig_rhel8.yml",
    "anssi": "controls/anssi.yml",
}

# Rule name (a regular expression, whole name) -> the EasyRMM controls that cover the same area. Every mapping
# is "related": EasyRMM's check and the STIG's value are written independently and may differ.
K = "linux.kernel."
RULES = [
    (r"sshd_disable_empty_passwords", ["linux.ssh.permit-empty-passwords"]),
    (r"sshd_disable_root_login|prevent_direct_root_logins", ["linux.ssh.permit-root-login"]),
    (r"sshd_disable_x11_forwarding", ["linux.ssh.x11-forwarding"]),
    (r"sshd_set_keepalive|var_sshd_set_keepalive", ["linux.ssh.client-alive-count-max"]),
    (r"sshd_idle_timeout_value|sshd_set_idle_timeout", ["linux.ssh.client-alive-interval"]),
    (r"sshd_(use_)?approved_ciphers.*|sshd_use_approved_ciphers.*|ssh_client_use_approved_ciphers.*", ["linux.ssh.ciphers"]),
    (r"harden_sshd_ciphers.*", ["linux.ssh.ciphers", "linux.ssh.crypto-policy"]),
    (r"sshd_approved_macs|ssh_approved_macs|ssh_use_approved_macs.*|sshd_use_approved_macs.*", ["linux.ssh.macs"]),
    (r"harden_sshd_macs.*", ["linux.ssh.macs", "linux.ssh.crypto-policy"]),
    (r"sshd_use_approved_kex.*", ["linux.ssh.kex"]),
    (r"sshd_include_crypto_policy|configure_crypto_policy|crypto_policy_not_overridden", ["linux.ssh.crypto-policy"]),
    (r"kernel_module_cramfs_disabled", ["linux.kernel-modules.cramfs"]),
    (r"kernel_module_sctp_disabled", ["linux.kernel-modules.sctp"]),
    (r"kernel_module_tipc_disabled", ["linux.kernel-modules.tipc"]),
    (r"kernel_module_usb-storage_disabled", ["linux.usb-storage.kept-from-loading"]),
    (r"mount_option_dev_shm_nodev", ["linux.shared-memory.nodev", "linux.shared-memory.fstab"]),
    (r"mount_option_dev_shm_nosuid", ["linux.shared-memory.nosuid", "linux.shared-memory.fstab"]),
    (r"mount_option_dev_shm_noexec", ["linux.shared-memory.noexec", "linux.shared-memory.fstab"]),
    (r"service_auditd_enabled|package_audit_installed", ["linux.audit.service"]),
    (r"audit_rules_usergroup_modification_.*|audit_rules_login_events_.*", ["linux.audit.rules-accounts"]),
    (r"audit_rules_sudoers.*", ["linux.audit.rules-sudoers"]),
    (r"audit_rules_kernel_module_loading_.*", ["linux.audit.rules-kernel-modules"]),
    (r"audit_rules_privileged_commands_(mount|umount)|audit_rules_dac_modification_umount2?", ["linux.audit.rules-mounts", "linux.audit.rules-privileged-commands"]),
    (r"audit_rules_privileged_commands_.*|audit_rules_suid_privilege_function|audit_privileged_commands_.*", ["linux.audit.rules-privileged-commands"]),
    (r"file_permissions_etc_passwd", ["linux.permissions.etc-passwd"]),
    (r"file_permissions_etc_group", ["linux.permissions.etc-group"]),
    (r"file_permissions_etc_shadow", ["linux.permissions.etc-shadow"]),
    (r"file_permissions_etc_gshadow", ["linux.permissions.etc-gshadow"]),
    (r"file_permissions_sshd_config", ["linux.permissions.etc-ssh-sshd-config"]),
    (r"chronyd_.*|package_chrony_installed|service_chronyd_enabled|var_time_service_set_maxpoll|var_multiple_time_servers", ["linux.time.service-running", "linux.time.service-enabled"]),
    (r"package_aide_installed", ["linux.integrity.aide-installed"]),
    (r"aide_build_database", ["linux.integrity.aide-baseline"]),
    (r"aide_periodic_.*|aide_scan_notification", ["linux.integrity.aide-daily"]),
    (r"accounts_passwords_pam_faillock_deny|var_accounts_passwords_pam_faillock_deny", ["linux.lockout.deny-threshold"]),
    (r"account_password_pam_faillock_.*|accounts_passwords_pam_faillock_audit|accounts_passwords_pam_faillock_deny_root", ["linux.lockout.faillock-active"]),
    (r"encrypt_partitions", ["linux.luks.root-encrypted"]),
    (r"check_ufw_active|package_ufw_installed|package_firewalld_installed", ["linux.host-firewall.running"]),
    (r"service_firewalld_enabled", ["linux.host-firewall.enabled"]),
    (r"configured_firewalld_default_deny", ["linux.host-firewall.default-deny"]),
    (r"selinux_state|var_selinux_state|selinux_policytype", ["linux.mac.selinux-mode", "linux.mac.selinux-config", "linux.selinux-apparmor.enforcing"]),
    (r"apparmor_configured|package_apparmor_installed", ["linux.mac.apparmor", "linux.mac.apparmor-profiles", "linux.selinux-apparmor.enforcing"]),
    (r"package_telnetd_removed|package_telnet-server_removed", ["linux.services.telnet"]),
    (r"package_rsh-server_removed", ["linux.services.rsh", "linux.services.rlogin", "linux.services.rexec"]),
]

CATEGORIES = [
    (r"package_.*_removed|xwindows_remove_packages", "A package that must be absent"),
    (r"package_.*_installed|install_smartcard_packages|vlock_installed", "A package that must be present"),
    (r"ssh.*|harden_ssh.*|file_.*sshd.*|directory_.*sshd.*", "SSH setting"),
    (r"audit_rules_.*|audit_privileged_commands_.*|audit_sudo_.*", "Audit rule"),
    (r"auditd_.*|var_auditd_.*|service_auditd_.*|directory_.*audit.*|file_.*audit.*|dir_.*journal.*", "Audit daemon and log files"),
    (r"account.*|var_account.*|var_password.*|set_password.*|no_empty.*|no_duplicate.*|group_unique.*|gid_.*|no_shelllogin.*|use_pam_wheel.*|prevent_direct.*|inactivity.*|var_.*pam.*", "Account and password setting"),
    (r"file_.*|dir_.*|directory_.*|root_permissions.*", "Ownership or mode of a file or directory"),
    (r"sysctl_.*", "Kernel parameter"),
    (r"mount_option_.*|partition_for_.*", "Mount option or separate partition"),
    (r"kernel_module_.*|coredump.*|service_systemd-coredump.*|disable_users_coredumps", "Kernel module or core dumps"),
    (r"dconf_.*|gnome_.*|disable_ctrlaltdel.*|xwindows.*", "Desktop or console setting"),
    (r"chronyd.*|service_chronyd.*|var_time.*|var_multiple_time.*|ensure_rtc.*|var_timesync.*", "Time service"),
    (r"sudo.*|var_sudo.*|ensure_sudo.*", "sudo setting"),
    (r"grub2.*|require_.*_auth|bios_.*|service_debug-shell.*", "Boot loader and boot-time setting"),
    (r"sssd.*|smartcard.*|opensc.*|only_allow_dod.*|var_smartcard.*|configure_opensc.*|var_sssd.*|package_pam_sss.*", "Smart card or directory sign-in"),
    (r"aide.*", "File integrity check (AIDE)"),
    (r"selinux.*|var_selinux.*|apparmor.*", "Mandatory access control"),
    (r"firewalld.*|ufw.*|check_ufw.*|configured_firewalld.*|var_network_filtering.*|network_.*|wireless.*", "Network filtering"),
    (r"rsyslog.*", "Logging"),
    (r"banner.*|remote_login_banner.*|login_banner.*|var_ssh_confirm.*", "Login banner"),
    (r"enable_gpgcheck.*|ensure_gpgcheck.*|ensure_redhat.*|ensure_epel.*|clean_components.*|apt_conf.*|security_patches.*|installed_OS.*", "Software updates and package trust"),
    (r"fapolicy.*|usbguard.*|libreswan.*|postfix.*|disable_host_auth|no_host_based.*|no_user_host.*", "Other service or policy"),
    (r"service_.*", "A service that must run or stay off"),
]


def category(rule_names):
    for r in rule_names:
        for pat, label in CATEGORIES:
            if re.fullmatch(pat, r):
                return label
    return "Operating system setting"


def controls_for(rule_names, library):
    out = []

    def add(cid):
        if cid in library and cid not in out:
            out.append(cid)

    for r in rule_names:
        for pat, cids in RULES:
            if re.fullmatch(pat, r):
                for c in cids:
                    add(c)
        m = re.fullmatch(r"sysctl_(.*)", r)
        if m:
            add(K + m.group(1).replace("_", "-"))
    return sorted(out)


LEVELS = {"high": "CAT I", "medium": "CAT II", "low": "CAT III"}


def build(path, pin_key, key, title, version, req_prefix, os_label, locator, library):
    raw = open(path, "rb").read()
    if hashlib.sha256(raw).hexdigest() != PINS[pin_key]:
        sys.exit("gen-linux-packs: %s is not the pinned file" % path)
    data = yaml.safe_load(raw)
    reqs, maps = [], []
    for c in data["controls"]:
        cid = c["id"]
        if not cid.startswith(req_prefix):
            continue
        names = [str(r).split("=")[0] for r in (c.get("rules") or [])]
        cids = controls_for(names, library)
        level = LEVELS.get((c.get("levels") or ["medium"])[0], "CAT II")
        flags = {"stig_category": level}
        if not cids:
            flags["no_check_yet"] = True
        reqs.append({
            "req_id": cid,
            "parent_id": None,
            "title_own": "Rule %s: %s" % (cid, category(names).lower()),
            "text_full": None,
            "class": "technical",
            "weight": None,
            "flags": flags,
        })
        if cids:
            maps.append({
                "req_id": cid,
                "control_ids": cids,
                "relation": "related",
                "note": "EasyRMM's check covers the same area as this rule; its wanted value is EasyRMM's own and may differ from the STIG's. Related only.",
            })
    prov = {
        "author": "EasyRMM",
        "authored_on": DATE,
        "method": "Rule ids were read from DISA's STIG as ComplianceAsCode lists them, with the rule names that say what each id is about; "
                  "mappings to EasyRMM's own controls were written by EasyRMM by area. No STIG text, check or fix text is carried; the titles are EasyRMM's.",
        "sources": [
            {"source_id": "disa-stig", "locator": locator},
            {"source_id": "complianceascode-content", "locator": SRC[pin_key] + " (sha256 " + PINS[pin_key][:16] + ")"},
        ],
        "derived_from_content": False,
        "reviewer": "pending second-person review",
        "licence_class": "ATTRIBUTION_REQUIRED",
    }
    return {
        "pack": {
            "key": key,
            "version": "2026.1",
            "kind": "framework",
            "title": title,
            "licence_class": "ATTRIBUTION_REQUIRED",
            "source_id": "complianceascode-content",
            "review_state": "none",
        },
        "framework": {
            "key": key,
            "version": version,
            "title": "%s, %s, rule ids" % (os_label, version),
            "publisher": "DISA",
            "source_id": "disa-stig",
            "text_policy": "ids_only",
        },
        "requirements": reqs,
        "objectives": [],
        "mappings": maps,
        "mapping_defaults": {"licence_class": "ATTRIBUTION_REQUIRED", "provenance": prov},
    }


def build_anssi(path, library):
    """ANSSI-BP-028 v2.0 (Licence Ouverte / Etalab 2.0): recommendation ids and their headings, as ComplianceAsCode lists them."""
    raw = open(path, "rb").read()
    if hashlib.sha256(raw).hexdigest() != PINS["anssi"]:
        sys.exit("gen-linux-packs: %s is not the pinned file" % path)
    data = yaml.safe_load(raw)
    reqs, maps = [], []
    for c in data["controls"]:
        names = [str(r).split("=")[0] for r in (c.get("rules") or [])]
        cids = controls_for(names, library)
        level = (c.get("levels") or ["minimal"])[0]
        flags = {"anssi_level": level}
        if not cids:
            flags["no_check_yet"] = True
        reqs.append({"req_id": c["id"], "parent_id": None, "title_own": str(c.get("title", c["id"])).strip()[:80], "text_full": None,
                     "class": "technical" if c.get("status") != "manual" else "organisational", "weight": None, "flags": flags})
        if cids:
            maps.append({"req_id": c["id"], "control_ids": cids, "relation": "related",
                         "note": "EasyRMM's check covers the same area as this recommendation; its wanted value is EasyRMM's own. Related only."})
    for r in reqs:
        if r["class"] == "organisational":
            r["flags"].pop("no_check_yet", None)
    prov = {"author": "EasyRMM", "authored_on": DATE,
            "method": "Recommendation ids and headings are read from ANSSI-BP-028 as ComplianceAsCode lists them; mappings to EasyRMM's own controls were written by EasyRMM by area. No recommendation text beyond the heading is carried.",
            "sources": [{"source_id": "anssi-bp-028", "locator": "ANSSI-BP-028 v2.0, recommendation headings"},
                        {"source_id": "complianceascode-content", "locator": SRC["anssi"] + " (sha256 " + PINS["anssi"][:16] + ")"}],
            "derived_from_content": False, "reviewer": "pending second-person review", "licence_class": "ATTRIBUTION_REQUIRED"}
    return {"pack": {"key": "anssi-bp-028", "version": "2026.1", "kind": "framework", "title": "ANSSI-BP-028, configuration recommendations of a GNU/Linux system (headings)",
                     "licence_class": "ATTRIBUTION_REQUIRED", "source_id": "anssi-bp-028", "review_state": "none"},
            "framework": {"key": "anssi-bp-028", "version": "2.0", "title": "ANSSI-BP-028 v2.0, recommendation headings", "publisher": "ANSSI",
                          "source_id": "anssi-bp-028", "text_policy": "ids_and_own_titles"},
            "requirements": reqs, "objectives": [], "mappings": maps,
            "mapping_defaults": {"licence_class": "ATTRIBUTION_REQUIRED", "provenance": prov}}


def dump(path, obj):
    with open(path, "w") as f:
        json.dump(obj, f, indent=1, ensure_ascii=False)
        f.write("\n")


SPECS = [
    ("ubuntu2404", "stig-ubuntu-2404", "DISA STIG for Canonical Ubuntu 24.04 LTS, V1R6 (ids only)", "V1R6", "UBTU-24-", "DISA STIG for Canonical Ubuntu 24.04 LTS", "Ubuntu 24.04 LTS STIG V1R6, rule ids"),
    ("rhel9", "stig-rhel-9", "DISA STIG for Red Hat Enterprise Linux 9, V2R10 (ids only)", "V2R10", "RHEL-09-", "DISA STIG for Red Hat Enterprise Linux 9", "RHEL 9 STIG V2R10, rule ids"),
    ("ubuntu2204", "stig-ubuntu-2204", "DISA STIG for Canonical Ubuntu 22.04 LTS, V2R8 (ids only)", "V2R8", "UBTU-22-", "DISA STIG for Canonical Ubuntu 22.04 LTS", "Ubuntu 22.04 LTS STIG V2R8, rule ids"),
    ("rhel8", "stig-rhel-8", "DISA STIG for Red Hat Enterprise Linux 8, V2R9 (ids only)", "V2R9", "RHEL-08-", "DISA STIG for Red Hat Enterprise Linux 8", "RHEL 8 STIG V2R9, rule ids"),
]


def main(cac, content):
    lib = json.load(open(os.path.join(content, "controls/linux.json")))["controls"]
    library = {c["id"] for c in lib}
    for pin, key, title, version, prefix, os_label, locator in SPECS:
        path = os.path.join(cac, SRC[pin].replace("/", "__"))
        p = build(path, pin, key, title, version, prefix, os_label, locator, library)
        dump(os.path.join(content, "packs/%s.json" % key), p)
        print(key, len(p["requirements"]), "requirements,", len(p["mappings"]), "mapped")

    a = build_anssi(os.path.join(cac, SRC["anssi"].replace("/", "__")), library)
    dump(os.path.join(content, "packs/anssi-bp-028.json"), a)
    print("anssi-bp-028", len(a["requirements"]), "requirements,", len(a["mappings"]), "mapped")

    # The two baselines: the Linux library without the other family's mandatory access control.
    prof_path = os.path.join(content, "packs/profiles.json")
    pf = json.load(open(prof_path))
    pf["profiles"] = [p for p in pf["profiles"] if p["key"] not in ("linux-debian-ubuntu-baseline", "linux-rhel-baseline")]
    skip = {
        "debian": {"linux.mac.selinux-mode", "linux.mac.selinux-config"},
        "rhel": {"linux.mac.apparmor", "linux.mac.apparmor-profiles"},
    }
    for fam, key, title in (
        ("debian", "linux-debian-ubuntu-baseline", "Linux baseline for Debian and Ubuntu"),
        ("rhel", "linux-rhel-baseline", "Linux baseline for RHEL, Rocky, Alma and Fedora"),
    ):
        pf["profiles"].append({
            "key": key,
            "version": "2026.1",
            "title": title,
            "platform": {"os": "linux", "family": fam},
            "framework_key": None,
            "controls": [{"control_id": c["id"], "params": {}} for c in lib if c["id"] not in skip[fam]],
        })
    dump(prof_path, pf)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    main(*sys.argv[1:])
