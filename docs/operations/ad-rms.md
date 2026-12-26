# AD RMS

On a computer with the Active Directory Rights Management Server role, the
device's **Roles** tab has an **AD RMS** view. It needs `adrms.view` (Site Administrator and up) and only reads
([ADR-0140](../architecture/adr/0140-ad-rms-status.md)); manage the cluster in
the Active Directory Rights Management Services console on the server.

| Status | Meaning |
|---|---|
| Not configured | The role is installed and no cluster has been set up. |
| Healthy | The application pool is started, the services that start by themselves are running and the licensor certificate has not ended. |
| Problems | One of those is not so; the card says which. |

The view also shows the cluster's addresses, whether the service connection
point is registered in Active Directory, its servers and database, the licensor
certificate's end date (with a warning under 60 days) and the last 20 warnings
and errors the role logged. A part that cannot be read is named on the status
card; with the database stopped, for example, the addresses and the certificate
cannot be read.

The agent must be a version that reports the role.
