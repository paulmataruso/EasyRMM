# fix/hv-console-fill

Cause: the console was always a basic Hyper-V session (fixed 1024x768 video; guacd display-update does not resize it) and the viewer
left the fitted 4:3 display at the left of a wide window. Measured on HV1 (172.16.0.85, Server 2025, hv-win-a) with guacd 1.6.0:
basic ignores the requested size and display-update; enhanced (host EnableEnhancedSessionMode on, PCB `<VMID>;EnhancedMode=1`)
honours the size asked at connect (1600x900), ignores display-update, and follows resize-method=reconnect (new RDP connection, 6-8 s).

Built: enhanced PCB when the host's fresh console_info says enhancedMode; agent EnhancedBuilt=true; OpenInput.Basic / OpenResult.Mode;
viewer centres the display (margin auto in a flex box), sends no resize for a console, shows the mode, falls back to basic once when an
enhanced session ends before its first frame; `hyperv.host_enhanced_session` (tier 2) with a toggle on the host's Overview.
Departures: no dynamic resize (reconnect needs more than one guacd connection per session; ADR-0104 amendment 2026-12-12).

rc.40 proof must show: with the host setting off, the console is basic, centred, header says Basic; turn the setting on from the
Overview (audit row), open the console: header says Enhanced, the display fills the window with no band, the guest sign-in appears; a
guest without Remote Desktop falls back to Basic by itself; the setting is restored afterwards. Also check the enhanced sign-in with the
temporary host account (the guest will not know it: the person signs in inside the guest).
HV1 end state: EnableEnhancedSessionMode restored to False; NAT EasyRMM-Test-NAT intact; hv-win-a running, untouched by this work.
