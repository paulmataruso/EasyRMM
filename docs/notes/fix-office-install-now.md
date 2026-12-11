# fix/office-install-now

Cause: `InstallDeployment` and the auto-install path (`autoinstall.go`) set `activation.savedFrom` to the Office deployment's id (also what `officeBlocked` matches on). `officeSavedFrom` in the job layer only looked in `software_catalog WHERE source='office'`, so every deployment job was refused with 422 "That saved Office package does not exist." Auto-install on check-in had the same bug. Policy-based jobs use a catalog id and were fine. No other deployment action sets savedFrom (add product, change channel, uninstall do not).

Fix: `officeSavedFrom` also accepts an `office_deployments` row (UNION ALL on the id), with the same organization check. Test: `TestOfficeSavedFrom` (integration) fails before, passes after; foreign-org deployment id is still refused.

rc.39 proof: deployment Install now on a device creates the job and Office installs.
