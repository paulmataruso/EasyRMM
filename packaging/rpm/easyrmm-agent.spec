# Built by scripts/release/build-rpm.sh from an already built agent; nothing is compiled here (ADR-0056).
%global debug_package %{nil}
%global __strip /bin/true
%global __os_install_post %{nil}
%define _build_id_links none
# gzip payload and SHA-256 file digests: readable by rpm 4.14 (Enterprise Linux 8) and later.
%define _binary_payload w9.gzdio
%define _source_payload w9.gzdio
%define _binary_filedigest_algorithm 8

Name:           easyrmm-agent
Version:        %{er_version}
Release:        1
Summary:        EasyRMM agent
License:        FSL-1.1-ALv2
Vendor:         EasyRMM
AutoReqProv:    no

%description
The EasyRMM agent. This package carries a copy of the agent and installs and
enrolls it from /etc/easyrmm-agent/install.conf. The server updates the
installed agent; later package upgrades replace only the package's copy.

%install
mkdir -p %{buildroot}/usr/libexec/easyrmm-agent %{buildroot}/usr/sbin %{buildroot}/etc/easyrmm-agent
install -m 0755 %{er_source}/easyrmm-agent %{buildroot}/usr/libexec/easyrmm-agent/easyrmm-agent
ln -s ../libexec/easyrmm-agent/easyrmm-agent %{buildroot}/usr/sbin/easyrmm-agent
install -D -m 0644 %{er_source}/LICENSE.md %{buildroot}/usr/share/licenses/easyrmm-agent/LICENSE.md

%files
%license /usr/share/licenses/easyrmm-agent/LICENSE.md
%dir %attr(0755,root,root) /usr/libexec/easyrmm-agent
%attr(0755,root,root) /usr/libexec/easyrmm-agent/easyrmm-agent
/usr/sbin/easyrmm-agent
%dir %attr(0700,root,root) /etc/easyrmm-agent

# The agent's own files (/usr/local/bin/easyrmm-agent, its unit, /var/lib/easyrmm-agent)
# are written by `install` and removed by `uninstall`, not owned by this package (ADR-0056).
# Every script exits 0 whatever the agent says: a failed %post leaves the package half-installed.
%post
/usr/libexec/easyrmm-agent/easyrmm-agent install --package rpm || \
    echo "easyrmm-agent: install did not finish; see: /usr/libexec/easyrmm-agent/easyrmm-agent status" >&2
exit 0

%preun
if [ "$1" -eq 0 ]; then
    /usr/libexec/easyrmm-agent/easyrmm-agent uninstall --package rpm || \
        echo "easyrmm-agent: the agent is still installed; finish with: /usr/local/bin/easyrmm-agent uninstall" >&2
fi
exit 0
