# AD LDS

A computer with the Active Directory Lightweight Directory Services role has an **AD LDS** view in its **Roles** tab
(ADR-0139). The agent must be new enough to report the role. Opening it needs `adlds.view` (Site Administrator and up).

It lists each instance: service state, LDAP and SSL ports, service account, data and log folders with their sizes,
application partitions, replicas and the certificate on the SSL port. It only reads; create, remove and change instances
with the Windows tools.

* **Replicas: not known.** The agent's computer account may not read the instance's configuration. To show them, add
  the computer account to the instance's Readers role (`CN=Readers,CN=Roles` of the configuration partition, with ADSI
  Edit).
* **No usable certificate.** The SSL port answered but no TLS connection could be made. Put a server authentication
  certificate with its private key in the instance service's Personal store, and let the service account read the key.
* **Certificate expiry.** A badge shows under 30 days and after expiry.
* A stopped instance shows its ports and folders only.
