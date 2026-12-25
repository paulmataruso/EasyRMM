# Importing from TacticalRMM

Bring your clients, sites and computers over from TacticalRMM (TRMM), then have
TRMM run EasyRMM's own installer on the computers you choose. TRMM's agent stays
on every computer; removing it later is yours to do in TRMM. The design is
[ADR-0123](../architecture/adr/0123-importing-from-tacticalrmm.md).

The pages are under **Settings**, **Import from TacticalRMM**. Only a super administrator can import, and **Connect** and **Move computers**
ask for your second factor again.

## What is brought over

- **Clients become organizations, sites become sites**: the name and a time
  zone. A client or site whose name is already in EasyRMM (ignoring case) is
  shown as *joins* and uses the one you have; nothing is merged without being
  shown first. You can also put any TRMM site into any organization and site
  you have, whatever their names (see **Preview**).
- **Computers become expected computers**, not devices: the host name, serial,
  workstation or server, operating system and processor, and when TRMM last saw
  them. An expected computer raises no alert, is in no device list or report
  and counts in no month. It becomes a device when EasyRMM's agent enrolls on
  it.
- Nothing else: no custom fields, notes, scripts, policies, checks, tasks,
  alert templates, users or history. They are not even read.

## Before you start

- TRMM 1.0 or later (it was built against 1.6.1).
- The address of **TRMM's API**, such as `https://api.example.com`, over
  HTTPS. EasyRMM refuses plain http, and an address that is a loopback,
  link-local or cloud metadata address, or this server itself. A TRMM on your
  own network (10.x, 172.16-31.x, 192.168.x) is fine.
- **A read-only API key** for the import, made in TRMM under **Settings**,
  **Global Settings**, **API Keys**, for a user whose role is limited to the
  clients and sites you will import and has *List Clients*, *List Sites* and
  *List Agents*. Beware: in TRMM, a role with no allowed clients or sites sees
  everything.
- **For Move computers, a second key** with *Run Script* as well, expiring after
  a day, used for that step only. *Run Script* lets a key run anything as
  SYSTEM or root on the computers its role sees; EasyRMM uses it only for its
  installer on the computers you choose, but the key itself can do more.

EasyRMM never keeps a key. The page holds it while it is open and sends it with
each request; it is not written to the database, a log, the audit log or an
error. During a move the server keeps it in memory for that run only, two hours
at most.

## The steps

The page lists the imports made; **Open** goes back to one, and **New import**
starts another. The steps are along the top. Where a step needs the key and the
page no longer holds it (you reopened an import, or TRMM refused it), it asks
for it. **Close** drops the key.

1. **Connect.** Enter the address and the key. EasyRMM checks the key and TRMM's
   version. If TRMM's certificate is not one this server trusts, EasyRMM shows
   its SHA-256 fingerprint: compare it with the one on TRMM's server, and pin it
   if they are the same.
2. **Choose.** Every client and site the key can see, with its number of
   computers, and the sentence *"This key can see N clients and M sites."* If
   that is more than you meant to allow, stop and fix the key's role in TRMM.
   Tick what to import and press **Save and preview**. From then on EasyRMM uses only what you ticked,
   whatever else the key can see.
   - **A whole site:** tick the site (or the client, for all its sites). All its computers, also ones added
     later, go to one EasyRMM site, chosen in the preview.
   - **Single computers:** press **Show computers** under the site and tick them, leaving the site unticked.
     Each goes to the EasyRMM site you choose for it in the preview. The TRMM site itself is not made or
     linked.
3. **Preview.** For each TRMM site: where it goes, its time zone (the one most
   of its computers report, or one you choose; an existing site keeps its own),
   and its computers.

   With nothing chosen, a site joins the site of the same name in the client's
   organization, or is made there. Change that as you like:
   - Per site, **Destination**: **Create new site** in an organization (the
     client's default, any other you have, or a new one named after the client),
     or **Existing site**: choose the organization, then the site. Several TRMM
     sites, also of different clients, can go to one site.
   - Per client, **Default organization**: where its new sites are made unless a
     site says otherwise. If no site uses it, it is not made.

   **Another organization** opens a search. Each change reads the preview
   again, and **Import** does what the preview shows. What an earlier import
   linked is shown as *Linked* and cannot be changed. A new site whose name its
   organization already has joins that site. Computers that already have
   EasyRMM's agent in the site you choose are linked, not installed again.

   Each computer is sorted into:
   - **Can move:** Windows 10 or Windows Server 2016 and later, on amd64 or
     arm64; Linux.
   - **Already in EasyRMM:** a device of the destination site with the same
     serial and host name. It is linked, nothing is installed.
   - **Stays on TRMM**, with the reason: macOS, an older Windows, 32-bit Windows.
   - **Offline in TRMM:** offline or overdue there. You can try them later.
   - **Needs a look:** a duplicate or placeholder serial, a host name that is in
     two of the TRMM sites, or a name with `|` in it. Computers an earlier
     import expects in the same destination site count too.

   **Computers you picked** are in one table. Under **Goes to**, choose an
   existing site, of any organization, for each; make a new site under
   **Organizations** first if you need one. **Import** stays unavailable until
   every computer has one. A later import keeps the choice. A computer that
   has moved already stays where it is.

   Nothing is written: the preview is the import, rolled back. **Preview again**
   reads TRMM afresh.
4. **Import.** Makes the organizations, sites and expected computers, and
   shows what was created, joined or linked. Nothing is installed yet: the
   computers are listed as waiting until you move them (step 5).
5. **Move computers.** Tick computers of *Can move* (or *Offline in TRMM*),
   press **Continue**, type the sentence shown exactly, and enter the key with
   *Run Script*. If this server has more than one address, choose the one the
   computers install from. The sentence names them, such as *"Install EasyRMM's agent on 12
   computers in Main Office through TacticalRMM. Their TRMM agent stays."*
   EasyRMM then, four computers at a time:
   - makes one deployment token per site for this run: it enrolls into that site
     only, as many times as computers were chosen there, expires after a day and
     is revoked when the run ends;
   - reads the computer in TRMM, and goes on only if it is still in one of the
     imported sites, online, and a system that can move;
   - asks TRMM to run EasyRMM's installer on it, as SYSTEM or root, for up to 10
     minutes. The installer downloads this server's own `install.ps1` or
     `install.sh`, the same as any install, so the Defender exclusions and the
     EasyPatch agent follow as usual.

   A computer is tried once. One TRMM could not reach, or that did not answer in
   time, is shown so, and you can try it again. **Stop** ends the run after the
   computers being installed answer; the others are not started.
6. **Progress.** The page follows a running run by itself, with each
   computer's outcome, reason and **Output**. If the server no longer has the
   key, **Enter the key and move them** goes back to Move computers with those
   computers ticked. Per site: moved, waiting, not reachable in TRMM, cannot move
   (with the reason), and *still patched by TRMM*. A computer has moved when a
   device enrolled with the run's token in its site has its serial and host
   name, or when the installer's answer named the device. A device of the same
   site with only the host name, or only the serial, is offered for you to
   confirm (choose the device and press **Link**); nothing is matched across sites. On a match the device's role
   (workstation or server) is taken from TRMM unless you set one. You can copy
   the waiting computers' host names.

## After the move: patching

EasyPatch patches the moved computers. Turn off TRMM's patch policy for them in
TRMM: the progress page shows, for each moved computer, whether TRMM's policy in
force still approves updates (**Read patch policies again** reads them again,
with the key).
EasyRMM does not change TRMM's policy itself.

TRMM sets Windows' own automatic updates to off on its computers. EasyPatch
installs through Windows Update regardless, but the setting stays on the
computer, also after TRMM's agent is removed, until an EasyPatch Windows Update
policy manages automatic updates.

## Running it again

Connect again with a key (EasyRMM does not keep one) to pick up new computers.
A second import finds what the first made by TRMM's IDs: a client renamed in
TRMM is not made twice, and a name you changed in EasyRMM is kept. A computer
gone from TRMM is listed as *gone from TRMM* and nothing is deleted.

## When something is refused

| What you see | What to do |
|---|---|
| The address must start with https:// | Use TRMM's API address over HTTPS. |
| EasyRMM does not connect to ...: it is ... | The address is one EasyRMM never reaches (loopback, link-local, metadata, this server). |
| This server does not trust the certificate | Compare the fingerprint shown with TRMM's and pin it. |
| TacticalRMM refused the key for ... | The key is wrong, expired, or its role lacks the permission named. |
| ... answered with a redirect | Give the address TRMM's API answers on itself; EasyRMM follows no redirect. |
| This is TacticalRMM 0.x | Upgrade TRMM to 1.0 or later first. |
| A run ended asking for the key again | The key expired (two hours), was refused, or the server restarted. Start a new run for the computers not started. |

Every step is in the audit log: `trmm.connect`, `trmm.preview`, `trmm.import`,
`trmm.move` (the sites, the number of computers, the installer's SHA-256 and the
token IDs), `trmm.move.computer` (each computer's outcome), `trmm.move.stop`,
`trmm.match` (an automatic match) and `trmm.link` (a match you confirmed). None
holds the key.
