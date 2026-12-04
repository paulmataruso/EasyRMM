Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$ldap = 'LDAP://dc1.corp.test/CN={31B2F340-016D-11D2-945F-00C04FB984F9},CN=Policies,CN=System,DC=corp,DC=test'
$x = Get-AppLockerPolicy -Domain -Ldap $ldap -Xml
Set-AppLockerPolicy -XmlPolicy 'policy.xml' -Ldap $ldap
