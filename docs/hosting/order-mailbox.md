# Order Mailbox

Sure can read shop order confirmations from one IMAP mailbox per instance and record them as
purchases. Family members forward order emails to that mailbox; Sure checks it every five
minutes, reads each email, and links the purchase to the matching bank transaction.

## Connecting the mailbox

An admin sets up the mailbox on the order mailbox settings page. The connection can also be
preset with environment variables:

| Variable | Meaning |
| --- | --- |
| `PURCHASE_INBOX_IMAP_HOST` | IMAP server, e.g. `imap.gmail.com` |
| `PURCHASE_INBOX_IMAP_PORT` | Port; empty or invalid means `993` |
| `PURCHASE_INBOX_IMAP_SSL` | TLS; only an explicit `false` turns it off |
| `PURCHASE_INBOX_IMAP_USERNAME` | Mailbox address, e.g. `orders@example.com` |
| `PURCHASE_INBOX_IMAP_PASSWORD` | Password, preferably an app password |
| `PURCHASE_INBOX_IMAP_FOLDER` | Folder to read; defaults to `INBOX` |

Use a mailbox that receives nothing but order emails.

## Whose email it is

Each email is routed to a user in one of two ways:

- **Forwarded by hand** (a `sender` route): the email comes from an address the user forwards
  from, matched on `From`.
- **Forwarded automatically** (a `tag` route): the user's mail filter forwards shop emails
  unchanged to the mailbox's plus address, e.g. `orders+k3x9q@example.com`. The email keeps the
  shop's `From`, which must be one of the allowed shop domains (subdomains included). No shop is
  allowed until you add one; for example, add `allegro.pl` to accept Allegro's emails.

The plus tag is read only from the topmost `Delivered-To` header, so plus tags rely on the
receiving mail server always prepending `Delivered-To` when it delivers to the mailbox. `To`,
`Cc` and any lower `Delivered-To` can be written by the sender and are ignored.

## Sender authentication

A forged email could create purchases and recategorize or split a user's transactions, so Sure
checks that the email really comes from its `From` domain. Your mail server records its DMARC
and DKIM checks in an `Authentication-Results` header; Sure accepts an email only if that header
shows DMARC pass for the `From` domain, or DKIM pass for that domain or a parent of it.

- Set the trusted mail server (`authserv_id`) to the name your server writes at the start of its
  `Authentication-Results`, e.g. `mx.google.com`. Testing the connection shows the name on the
  latest email.
- Only the topmost `Authentication-Results` header counts, the one the receiving server added
  last. If it was written by another server, the email is not authenticated, even when a header
  further down names the trusted server. Use a server that adds its own header on top of every
  email it delivers; Gmail and Microsoft 365 do.
- Emails forwarded by hand are always authenticated, because their `From` alone decides whose
  they are. Turning sender verification off only affects automatic forwarding to a plus address,
  and is only safe when the mailbox accepts mail from a relay you trust.

Emails that fail these checks are not recorded and are listed under recently rejected emails on
the settings page.
