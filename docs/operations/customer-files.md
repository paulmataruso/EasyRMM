# Files kept with a customer

Contracts, network diagrams, photos of a rack and other files can be kept
with an organization, one of its sites, or an asset. The design is in
[ADR-0066](../architecture/adr/0066-customer-documentation-and-assets.md#attachments-and-diagrams).

## Where to find them

* **Organization or site page, Files tab**: the files of that organization
  or site. At the organization, the **Storage** card shows what has been
  used.
* **A device's Asset tab**: the files kept with that device's asset record.
  They stay with the record when the device is removed.
* **A device's Documentation tab**, under the pages: files about that device.
  They follow it to another site of its organization. Removing the device, or
  moving it to another organization, deletes them for good, as it does the
  device's pages; they do not go to the trash.

You need `doc.view` to see and download files, and `doc.manage` at the
organization (or the site, for a site's, an asset's or a device's files) to upload,
replace or delete them.

## Uploading, replacing and deleting

* **Upload a file** adds it. A file can be at most 25 MiB.
* A file is never changed. **Upload a new version** adds a new file that
  replaces the old one; the old one stays in the list, marked *Older
  version*, so nothing is lost.
* **Delete** moves a file to the **Trash**, where it stays for 30 days and
  can be restored. After 30 days it is removed for good, and the space is
  freed.
* Deleting a site or an organization that holds files asks you to confirm
  the number of files that go with it.

## What can be uploaded

Pictures (PNG, JPEG, GIF, WebP), PDF, Word, Excel, PowerPoint, Visio and
OpenDocument files, draw.io diagrams, and text files (plain text, CSV,
Markdown, log, JSON, XML, YAML, `.conf`, `.cfg`, `.ini` and SVG).

EasyRMM checks the ending of the name and then the contents, and refuses a
file whose contents do not match its ending. It does not accept programs,
scripts, web pages or archives (such as `.zip`): an archive can hide any of
those, and EasyRMM has no virus scanner to look inside.

## Downloading and viewing

**Download** always saves the file; EasyRMM never opens one as a web page,
so a file cannot run anything in the console. Only pictures can be viewed
in the console (the eye button); SVG and PDF are downloaded. A picture
shows a small thumbnail in the list; WebP pictures show an icon.

Every download is recorded in the audit log, with the file's ID, type and
size. The file's name is never put in the audit log, since a name can hold
personal data. Viewing a picture is not recorded.

If a download stops before the end, the file's stored copy no longer matches
its checksum. Report it to the administrator; nothing is sent past the
last good chunk.

Files can also hang off a [page](documentation-pages.md#files-on-a-page).

## Storage

Files are kept in the database, so they are in every backup with no
extra step, and they make the database, the dumps and the updater's copy of
the data root larger.

* Each organization has a **quota**, 1 GiB by default. A file that would go
  over it is refused with *quota exceeded*.
* The whole server has a **limit**, 20 GiB by default. A file that would go
  over it, in any organization, is refused with *storage full*.
* Files in the trash count until they are removed for good.

* The bodies of [pages](documentation-pages.md) and their versions count too.

A Super Administrator (permission `settings.manage`) changes both on the
organization's Files tab, in **Storage, Change limits**.

When an organization reaches 80% of its quota, and again at 100%, its
Organization Administrators and the Super Administrators get an email. The
server's own total tells the Super Administrators at 80% and at 100% of its limit.
Each level is told once, and again only after usage has fallen below it and come
back. Without mail set up, the meters on the Files tab still show the state.

Watch the server total beside the disk's free space; the updater needs room
for a copy of it when you upgrade.

## Limits while using it

At most four uploads run at once on the server and two per person, and at
most 16 downloads run at once on the server and four per person. Beyond
that the console is told to try again in a moment.
