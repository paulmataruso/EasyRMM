# fix/winutil-proof38 (rc.38 Windows 11 proof, row 4b and the NFS item)

## 4b: undo did not restore the Default profile

Cause: `Invoke-WuItem` found what an apply had saved by comparing the whole key name, `HKEY_USERS\<hive>\...`. A user whose
hive Windows has loaded is named by SID, which is the same on every run. A hive the runner loads itself from
`NTUSER.DAT` (offline users and the Default profile) is loaded under `EasyRMM_<random>`, a new name each run. So at undo
the saved entry was never found for those, and the code fell back to upstream's original value (`HideFileExt` = 1). rmmadmin
and testuser only looked restored because what they held before was also 1.

Fix: `Get-KeyTail` compares the scope and the part of the key after the hive. "Absent" (`x:false`) now removes the value for
every scope.

Proof on .74 (EASYRMM-W11), real `WPFToggleShowExt` request, Default hive loaded under a temporary key and unloaded after each
read: Default `HideFileExt` set absent first; the old runner: apply saved `x=False`, after apply 0, after undo 1 (the defect);
the fixed runner: after undo absent. Default left absent, as found.

Test: `TestRunnerUndoRemovesWhatWasAbsentInLoadedAndOfflineHives` loads the offline hives under a different name for apply
and undo (new harness knob `mountSuffix`); it fails on the old runner ("Default profile: no value before, undo left 1").

## NFS item

Upstream's `WPFFeaturenfs` does the same as ours: enable the three features, then run `nfsadmin` in the same session
(`feature.json`). On .74 with no restart pending the item works in one run (apply: `nfsadmin` found, ok; undo returns the three
features to Disabled). In the proof the enable printed "Restart is suppressed because NoRestart is specified": Windows needed a
restart to finish the feature (the Office removal had left one pending), so `nfsadmin.exe` was not on the computer yet.

Fix: `Set-FeatureState` returns whether Windows needs a restart. When it does, the item's steps that follow are not run;
the result carries the message "Windows must restart to finish enabling <features>; ... Restart the computer and apply
again." and the run is not failed. Test: `TestRunnerFeatureNeedingARestartDoesNotRunItsSteps`.

Real proof must show: with a restart pending, NFS apply reports that message (no `nfsadmin` error), and after the restart a
second apply configures NFS; 4b with a signed-in and an offline user plus Default.
