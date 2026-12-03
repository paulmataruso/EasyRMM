# Documentation pages

Pages hold what you know about a customer: how the network is laid out, what
was agreed, what to do when something breaks. They are in the console on the
**Documentation** tab of an organization, of a site, and of a device. Design:
[ADR-0066](../architecture/adr/0066-customer-documentation-and-assets.md).

## Writing a page

1. Open the **Documentation** tab and choose **New page**.
2. Give it a title. Add a section name if you want pages grouped in the list,
   and pin the ones people need first.
3. Write in **Markdown** or **plain text**. The toolbar inserts headings, bold,
   links, lists, task lists, quotes, code and tables. **Preview** shows how
   it will look.
4. Say what changed (optional) and choose **Save**.

Nothing saves by itself, and nothing is kept in your browser. If you leave
with changes, the console asks first.

Markdown is shown safely: HTML in a page is shown as text, links go only to web
and mail addresses and to pages of the console, and the only pictures are the
page's own files (see below).

## Files on a page

Each page has a **Files on this page** card. Upload a drawing, a photo or a
contract there. For a picture, choose the picture button next to it: it copies
a line like `![rack](attachment:ID)`. Paste it into the text where the picture
should show. Files count against the organization's storage like other files
([Files kept with a customer](customer-files.md)).

## Versions

Every save is a version. Saves by the same person within ten minutes are one
version, so fixing a typo does not fill the history. Open **History** on a page
to see its versions, compare any one with another, and **Restore** an older one
as a new version. The history shows the SHA-256 of each version's text, to
people who can read that text and nowhere else.

If someone saves a page while you are editing it, your save is refused and
both texts are shown. Nothing is merged for you: copy what you need and save
again.

## Secrets do not belong in pages

When a line looks like a password, a key or a token, the console shows its
number and asks. You can go back and edit, or **Save anyway**. Store secrets as
[credentials](credentials.md) instead. Lines like these are never searched,
whether or not you saved anyway.

If a secret was saved, an Organization Administrator opens **History**, saves a
corrected version first, then **Redacts** the old one with a reason. A redacted
version loses its title and text for good. **Redact history** on the
organization's page does the same for every earlier version of the pages you
choose, in one step, for a request to erase what is kept about someone. Backups
made before keep the text until they expire.

## Restricted pages

A Site Administrator or above can mark a page **Restricted**. Only Site
Administrators and above can then see it, its history and its files; everyone
else does not see that it exists, not in lists, search, the device tab or
the export. Each time someone opens a restricted page, it is recorded
(`doc_page.view_restricted`). Use it for incidents, contracts and HR matters
you do not show technicians. Credentials are not pages.

## Moving, deleting and the trash

**Move** puts a page at the organization or at one of its sites, never at
another organization. A device's page stays with the device. **Delete** moves a
page to the trash for 30 days; **Restore** takes it out. An Organization
Administrator can **Empty the trash now** to free space.

## Search

The **Search** box on the Documentation tab finds pages, custom field values
and credential names. Each word is the start of a word and needs at least three
letters; a result has every word. Results show a short excerpt with the match
marked. People only find what they can read: a site's staff find their site's
pages, and restricted pages only show to those who may read them. Usernames and
secrets are never searched.

## Export

An Organization Administrator can choose **Export** on the organization's
Documentation tab. It downloads a ZIP: each page's current text as a file
(Markdown or text) in a folder for its site, the files kept at the organization,
its sites and its pages, and `manifest.json` listing pages, contacts, places,
VLANs, subnets and addresses. Versions and credentials are not in it. Restricted pages
are in it only for someone who may read them. The export is recorded
(`doc.export`). One export runs at a time for an organization.

## Limits

* A page holds at most 256 KiB of text; a title 200 characters.
* 60 saves a minute for a person.
* Versions count against the organization's storage quota, and a notice goes
  to its administrators at 80% and 100% (see
  [Files kept with a customer](customer-files.md#storage)). New files are
  refused at 100% of the quota, but pages can still be saved up to 110%, since
  a page holds at most 256 KiB. Past 110% a save is refused until you empty the
  trash, redact old versions, delete files or a Super Administrator raises the
  quota. The server's overall limit stops files, never pages.
