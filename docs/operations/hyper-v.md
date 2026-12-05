# Hyper-V

You manage a Hyper-V host from its **Hyper-V** device tab
([ADR-0099](../architecture/adr/0099-hyper-v-management.md)). The tab appears
for a Windows Server (2016 or later) that has the Hyper-V role, when the module
is on for the organization and site (**Windows modules** card) and you hold
`hyperv.view`. The agent runs as SYSTEM, which is all Hyper-V needs on the host
itself. No command on the host is needed.

This page is written area by area. Each area is corrected when it is built.

## What it does not cover

* Installing or removing the Hyper-V role. That needs a restart. The console
  can install the PowerShell tools only.
* Anything between two computers: live migration and Replica set-up.
* Cluster-managed VMs are read only. Shielded VMs are read only, with no console.
* A full interactive console (mouse, VMConnect).
* Windows Server before 2016, and Windows 10 or 11.

## Overview

Host facts, volumes, settings, Restart Hyper-V service, and a notice for each
thing that blocks the module (tools missing, hypervisor not running, system
not supported, cluster node). Not yet written; built in the foundation package.

## Virtual machines

The list, search and filter, the right-click menu, start, save, pause, resume,
shut down, restart, turn off, reset, and bulk actions. Not yet written.

## VM detail

Summary, Screen, Settings, Checkpoints and Replication. Not yet written.

## Create and import

New VM, import, export and the free-space check. Not yet written.

## Checkpoints

Create, rename, apply and delete. Not yet written.

## Switches

Create, rename, change and remove, and the automatic revert when a change
touches an adapter the host uses. Not yet written.

## Disks

New, copy, convert, compact, expand, shrink, merge and delete, and why a disk
in a chain is never deleted. Not yet written.

## Tasks

Long work runs as a Hyper-V job and is followed here. It survives an agent
restart or update. Not yet written.

## Console

A picture of the VM's screen and keys, for people who hold
`device.remote_desktop`. Every picture and key is a job with two audit rows.
Not yet written.

## Replication

Health and suspend or resume. Setting replication up is later. Not yet written.

## Events and alerts

Alerts: Hyper-V service stopped, VM critical, heartbeat lost, checkpoint old,
replication unhealthy, and (off by default) a started VM that is off. A log
detection for a crashed VM is off until proven. Not yet written.

## Guest devices

A VM can be proposed as a match for a device in the same organization. You
choose Link or Not this device; nothing is linked silently. Not yet written.

## Who can do what

See [Roles and permissions](../security/rbac.md).
