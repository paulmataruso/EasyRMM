# ADR-0139: AD LDS instances, read only

* Status: Accepted (2026-12-26). Built.
* Asked for by the owner as part of the rest of Active Directory and its server roles. What is read, and that nothing
  is written, is the writer's call and the owner can overturn it.
* Builds on [ADR-0073](0073-windows-management-modules.md) (the framework) and [ADR-0076](0076-server-role-modules.md)
  (role modules).

## Decision

A module `adlds` for computers with the Active Directory Lightweight Directory Services role (the agent reports role
`ad_lds` when a server has the role's setup program, with or without an instance). Its view is in the Roles tab, and it
opens with the existing permission `ad.view`: AD LDS is a directory, and a module that only reads needs no permission of
its own.

One action, `adlds.instance_list`, a snapshot read. For every service `ADAM_<name>` it reads:

* the name, service state, service account, LDAP and SSL ports, data and log folders and their sizes;
* for a running instance, the application partitions, from the RootDSE on `localhost` (anonymous, five seconds);
* the other computers in the configuration set, from the Sites container (signed in as the agent, five seconds);
* what the SSL port presents to a TLS handshake: the certificate's subject and expiry, or that there is none. The
  handshake is the test, because AD LDS takes its certificate from the service's own store or the computer's and binds
  none that could be read elsewhere. The console warns under 30 days and after expiry. Trust and names are not judged.

A stopped instance is shown as stopped and none of the last three are read.

## No writes

Creating and removing instances and changing their schema are rare administration tasks with many choices; a mistake
loses an application's directory. They stay with the Windows tools. Restarting an instance's service could be a small
later addition.

## Consequences

* The agent runs as the computer's account, which by default has no rights in an instance. Ports, folders, partitions
  and the certificate are still read; the replicas show as not known. Adding the computer account to the instance's
  Readers role (`CN=Readers,CN=Roles` of the configuration partition) shows them.
* No alert yet, including for a certificate near expiry.
* The database's lists of module names must include `adlds` before toggles and stored results work.
