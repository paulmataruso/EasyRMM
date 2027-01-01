# ADR-0143: Level pages — one tab registry drawn at the organization, site and group

* Status: Accepted (2027-01-01). Slices L1 (the registry and the pages), L2 (settings on their level) and L3 (the work sections follow the tree) built; L4 follows.
* Amends [ADR-0072](0072-what-each-page-shows.md) (what each page shows, at each
  level of the tree): 0072 decided the matrix and the per-level tabs; this records
  how they are built and the decisions the build settled.

## Context

ADR-0072 gave each level of the tree — organization, site, group — a page whose
main area holds that level's settings and members, with "the same tabs at each
level, in the same order", hidden (never greyed) where they do not apply. Before
this, the organization and site pages each listed their own tabs by hand and the
group page had only Overview, Hardening and Settings; a group's Assets,
Credentials, Encryption and Time had nowhere to show. The navigation tree, when
walked from one level to another, also dropped the open tab.

## Decision

### One declarative registry, split so the tree stays light

The tabs are one list, `web/src/pages/organizations/levelTabList.ts`
(`LEVEL_TAB_LIST`): each entry is its id (the `?tab=` value), label, icon, the
permission it needs, the levels it appears at, and the heading it sits under — data
only, no components. `levelTabs.tsx` joins that list to each tab's component
(`LEVEL_TABS`) and renders it.

The split is deliberate. The navigation tree (`nav/SectionNav.tsx`) imports only
`keptTab` from the list to decide, as it walks from one node to another, whether
the level it lands on shows the open tab (keep it) or not (fall back to Overview).
Importing the list pulls none of the tab components, so the tree does not load
every tab's code to answer that question.

### The same tabs, one order, grouped under headings

`visibleTabs(ctx, LEVEL_TABS)` filters the one list by the selection's level, the
viewer's permission *checked at that level*, and any extra condition (`when`); the
order in the array is the order on screen, the same at every level. Tabs carry a
heading (`Records`, `People and access`, `Monitoring`, `Security`, `Management`);
the page draws them grouped under those headings. A tab that does not apply is
hidden, never greyed.

### Overview is the page's own, and first everywhere

Overview has no registry component; each page passes its content to `LevelTabs` as
`overview` (the organization's sites, the site's groups and devices, the group's
devices). The registry carries Overview at the organization and site so the tree
can walk to it; the group's Overview is supplied by the group page and `LevelTabs`
puts it first whether or not the registry listed it. So `visibleTabs` returns
nothing for a group whose viewer holds no group permission, while the group page
still shows its Overview.

### A group's authority is the group record's, not a scoped permission

A tab's permission is checked at the selection's organization or site
(`useAuth().canAt`). A group is finer than that: whether a viewer may change a
group's devices is a flag on the group record (`canEditDevices`), which no scoped
permission carries. So `LevelTabs` takes an optional `can`, and the group page
passes one that answers `device.edit` from `canEditDevices` (its Settings tab —
group-wide verbose logging) and everything else from `canAt` at the group's
organization and site. Rename and delete follow the record's `canManage`, as
before.

### A group keeps no keystore credentials

The organization and site keep their logins, keys and saved accounts on the
**Credentials** tab; their **Remote access** tab holds the shared-credential switch
(the organization) and a line pointing to Credentials. A group has no keystore,
only the saved accounts that sign in to remote desktop and Hyper-V consoles, so its
accounts live on its **Remote access** tab and it has no Credentials tab. The
account cards are one component (`AccountCards`) at all three levels.

### Only the levels that need it ask about patching

The Patching tab shows once the engine is set up, at the organization and site. Only
a level that offers that tab queries `/patching` for whether the engine is
configured; the group, which has no Patching tab, makes no such request.

### The settings L2 moved (M7's tab, M8–M10)

The Software tab fixes the scope by the page: a new policy is made for that
organization, site or group, with no picker. It lists what is set there and what
is set above it, the latter marked inherited and changed on its own page; the
organization also lists its sites' and groups' policies. Maintenance windows show
to whoever holds `monitoring.view` at the level, and are added with
`monitoring.manage`. An organization's log values are edited on its Logs tab by
holders of the global `settings.manage`, as before; Settings keeps the platform's
values and the usage table, which links to each tab.

### The work sections follow the tree (L3: M4–M7, M11)

Scheduled, Automations and Software take the Organizations tree and narrow their
own page: the node is in the address (`organizationId`, `siteId`, `groupId`,
`deviceId`), read by one hook (`components/ScopeNote.tsx`, `useNodeScope`). A
node whose organization or site cannot be read lists nothing, never everything.
Where the server keeps a list no finer than a level, the page says so in one line:
scheduled tasks by site, workflows and packages by organization; Office
deployments are narrowed in the console to those that cover the node. Quick Assist
has no tree: all organizations is its default, asked one organization at a time
(there is no fleet-wide list), with the push channel only when one is chosen.
Logging asks for a group by naming its computers, up to the server's 200 in one
request; a larger group shows its site and says so.

## Slices

Mirrors ADR-0072. L1 (this ADR): the registry, the level pages, the tree keeping the
open tab, the group's new tabs. L2: settings moved onto their level (maintenance
windows, per-organization log retention, the Software tab, the wallpaper link). L3:
the list sections (Scheduled, Automations, Software, Quick Assist, Logging) following
the tree. L4: Patching scoped per level, including a device's own patching page.

## Consequences

* The organization, site and group pages are one renderer over one list; a new tab
  is one entry plus its component, shown at every level it names, in one place.
* The tree and the pages agree on what a level shows, because both read the one list.
* Old `?tab=` values that were renamed keep working through `TAB_ALIASES`
  (`patch-policy` → `patching`); old URLs redirect, per ADR-0072.
