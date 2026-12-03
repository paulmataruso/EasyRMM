# Custom fields and CSV import

Custom fields keep what a customer's records have no place for, such as a
customer's tier, a site's alarm code word or an asset's cost centre. CSV
import adds or updates many contacts or assets from a spreadsheet. The design
is in [ADR-0066](../architecture/adr/0066-customer-documentation-and-assets.md#custom-fields-and-import).

## Custom fields

Open an organization's **Custom fields** tab. It has two lists:

* **This organization's custom fields**, which Organization Administrators
  (`org.manage`) add, change and delete.
* **Shared custom fields**, which apply in every organization and are
  changed by Super Administrators (`settings.manage`). Everyone who can read
  documentation sees them.

A field has:

* **Kept on**: organizations, sites, contacts or assets. A field on assets
  can be limited to some kinds of asset, such as laptops.
* **A label** people read, and a **key** used in CSV files and fixed for
  good: lower-case letters, digits and underscores, starting with a letter.
  A key is used once for each kind of record, and a shared key cannot be
  used again in an organization.
* **A type**: text (up to 500 characters), number, date (YYYY-MM-DD), yes or
  no, a choice from a list of up to 50, or a web address (`http` or
  `https`). The subject and type cannot be changed once a field is made,
  since values depend on them.
* **Required**: the value cannot be cleared once it is set. A record that
  has no value yet is not blocked from other changes.
* **A position**: lower numbers come first.

There is no secret type. Passwords and keys do not belong in a custom
field: the Passwords tab keeps where a secret is, in the password manager,
not the secret itself.

### Values

A record's custom fields show on its page: the organization's **Overview**,
a site's **Overview**, a device's **Asset** tab, and a contact's **Edit
contact** form. Change the values and choose **Save custom fields**. You need
`doc.manage` at the record; others read them. A field that does not apply to
a record (an asset of another kind) is not shown.

Removing a choice from a list does not change values that already use it;
they show as "no longer offered" until they are changed. Deleting a field
deletes every value kept in it.

Custom field values are searched: the search box on the Documentation tab finds a value by its words, and shows whose it is. The console saves them through the record's own change (`customFields` in the `PATCH` of an organization, a site, a contact or an asset), and a refused value changes nothing.

## Import from CSV

Choose **Import** on the organization's **Contacts** tab or **Assets** tab.
You need `doc.manage` at the organization. The steps are the same for both:

1. Choose a CSV file. **Download the current contacts as CSV** gives a file in
   the right shape, with each record's ID.
2. EasyRMM checks the whole file and changes nothing. It says how many rows
   it would add or change, or lists each row's problem by row and column.
3. A file with no problem can be imported. Fix a file with problems and
   choose it again; nothing is imported until it is clean.

The first line names the columns, in any order; a column that is not known is
refused. The rules:

* A row with an `id` from an export of **the same organization** changes that
  record; any other row adds one. An ID of another organization is refused.
* **An empty cell leaves what is there.** A row never clears a field.
* `site` is a site's name; for contacts, empty means the organization's own.
  An import never moves a record to another site.
* Contacts: `id, site, name, job_title, email, office_phone, mobile_phone,
  note, priority, emergency` (`priority` is primary, secondary or none;
  `emergency` is yes or no). The rules for a contact made by hand apply: a
  new primary contact makes the old one secondary, and a site or the
  organization holds up to 1,000.
* Assets: `id, site, kind, status, notes`, and the asset fields `name,
  manufacturer, model, serial_number, sku, chassis_type, asset_tag,
  smbios_uuid, purchase_date, warranty_expiry, warranty_status,
  os_eol_date`. Dates are YYYY-MM-DD. An import writes a person's values
  beside the agent's and never changes what an agent reported. A serial
  number already recorded in the organization is refused.
* At most 5,000 rows and 5 MiB; save the file as UTF-8. An import of 5,000
  assets takes about half a minute; the real run does the same work as the
  check.
* Text that begins with `=`, `+`, `-` or `@` is written with a leading
  apostrophe in exports, so a spreadsheet does not run it as a formula; the
  import takes the apostrophe off again.

The import is one transaction: it all happens or none of it does. One record
goes into the audit log with the number of rows added, changed and left as
they were; it holds no names or values. A download of an export is also
recorded.
