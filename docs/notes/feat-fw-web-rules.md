# feat/fw-web-rules (FW4a)

Built: web/src/components/firewall (WindowsRuleForm, LinuxRuleForm, LibraryPicker, ProgramPicker, AddressChips, ChoiceField); both device tabs use one RowMenu, edit by ruleId (Windows) / PUT rules/{id} (Linux), RevertBanner; fixed the fwLibrary hook path (double /api/v1).

Proven: vitest (new form tests plus updated page tests), tsc, impeccable detect. Nothing on real machines.

Decided in review: the Linux prune keeps its own Keep card (it is not a registered change yet); "linux_firewall_rule" added to RevertBanner names.

Not done: host ports for SSH and RDP are an optional prop (no server read of them yet), so the usual ports are used until a source exists. The template editors and the GPO FirewallPanel were not changed: no template editor exists in this tree, and the GPO panel has its own field model. hostbrowse move not done (the program browser is the firewall browse read). Management-network chips need a source.
