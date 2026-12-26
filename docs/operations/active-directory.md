# Active Directory

## Password and lockout policies

The Directory view of a domain controller has a **Password policies** section (ADR-0130).

* **Domain policy** is what every account has unless a policy below counts for it. If a Group Policy linked at the
  domain also sets it (usually the Default Domain Policy), the section names it: that policy puts its own values
  back, usually within a few hours, so make lasting changes there.
* **Policies for certain users and groups** (fine-grained policies) apply to users and global security groups. When
  two fit a person, the one with the lower precedence number counts. A policy that applies to a protected account or
  group is shown but not changed here.
* A user's **Edit** window says which policy counts for them.

The domain needs a functional level of Windows Server 2008 or later for fine-grained policies.
