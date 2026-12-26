# Network Policy Server (RADIUS)

A Windows Server with the Network Policy Server role gets an **NPS** view under the device's **Roles** tab
([ADR-0138](../architecture/adr/0138-network-policy-server.md)). Turn it on or off under **Windows modules** like any
other module. Seeing it needs `nps.view` (Site Administrator and up).

It is read only. Change NPS on the server itself, in the Network Policy Server console.

## What it shows

* The service, whether the server is registered in Active Directory, and where the log files go.
* The RADIUS clients. Their shared secrets are never read out.
* Connection request policies, network policies and remote RADIUS server groups, in the order NPS tries them.
* The last 50 access decisions, denied ones marked, each with the policy that decided and the reason.

## No decisions listed

Windows records them only when the audit subcategory is on. On the NPS server, as an administrator:

```
auditpol /set /subcategory:"Network Policy Server" /success:enable /failure:enable
```

A domain's Group Policy audit settings override this; set it there if it goes off again.

## Not registered

A server that is not registered may be unable to read users' dial-in settings. In the Network Policy Server console,
right-click **NPS (Local)** and choose **Register server in Active Directory**.
