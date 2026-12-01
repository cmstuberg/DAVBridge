# DAV Bridge

Your Nextcloud or iCloud contacts and calendars in Address Book and iCal, on PowerPC
Macs: Mac OS X 10.4 Tiger and 10.5 Leopard, on G3, G4 and G5. It's a pane in System
Preferences, and it keeps syncing in the background.

- **Contacts:** your whole Address Book mirrors one address book on the server, both
  ways, groups included. The first sync backs Address Book up and matches the contacts
  you already have instead of adding them twice.
- **Calendars:** every calendar on the server shows in iCal as its own calendar, named
  "Name (Nextcloud)" or "Name (iCloud)". Pick which ones in the pane. Repeating events
  with exceptions, time zones, all-day events, alarms and attendees come through
  intact. Your own iCal calendars are never touched or uploaded.
- **Sign in** to Nextcloud with a QR code: scan it with your phone, log in there, done.
  DAV Bridge gets its own app password, which signing out revokes. iCloud works with an
  app-specific password, and so does any other CalDAV / CardDAV server.
- **Background sync** every 2 minutes, and soon after you change something on the Mac.
- **Modern HTTPS** (TLS 1.3) through its own OpenSSL 3 and curl, so today's servers
  talk to it; Mac OS X 10.4 and 10.5 can't do that on their own.
- **Sparkle** keeps it up to date.

Sign-ins are kept in your login keychain. The log
(`~/Library/Logs/davbridge.log`) has counts and the names of changed fields, never the
contents of your contacts or events.

## Download

Get the latest `DAVBridge-<version>.zip` from
**[Releases](https://github.com/cmstuberg/DAVBridge/releases/latest)** and unzip it.
Double-click **DAV Bridge.prefPane**; System Preferences offers to install it. Then:

1. Click **+** and choose Nextcloud, iCloud or another server.
2. **Nextcloud:** type your server's address and click Sign In. Scan the QR code with
   your phone's camera (or copy the link to any browser), log in and allow access.
   **iCloud:** your Apple ID and an app-specific password (make one at
   [appleid.apple.com](https://appleid.apple.com), under Sign-In and Security).
3. Choose whether this account syncs your contacts. Only one account can: it mirrors
   your whole Address Book.
4. Tick **Sync in the background**.

## How it works

The pane is the face; a small engine, `davbridge`, does the syncing, in
`~/Library/Application Support/davbridge`, started at login by launchd. Contacts go
straight into Address Book. Calendars go into iCal through Apple's Sync Services, the
same way iCal syncs with other apps and devices. That works on both 10.4 and 10.5, and
no local server or open port is involved.

Things worth knowing:

- Sync Services treats two calendars with the same title as one. That's why server
  calendars carry the account in their name: a local calendar can't be merged with one.
- For the same reason, an event that's in one of your local calendars **and** on the
  server with exactly the same title and start time becomes a single event in the
  server's calendar.
- Deleting a server calendar in iCal hides it on this Mac; its events stay on the
  server. Removing an account takes its calendars out of iCal and leaves Address Book as
  it is.
- A read-only calendar (Nextcloud's birthdays, a shared calendar you can't change)
  shows in iCal, and changes made to it in iCal are put back.

The engine also has a command line for scripting:
`~/Library/Application Support/davbridge/davbridge` (`list`, `sync`, `status`, and so
on; run it without arguments for the list).

## Requirements

- Mac OS X 10.4.11 or 10.5.8 on a G3, G4 or G5
- A Nextcloud, iCloud, or other CalDAV / CardDAV account

## Building

On a PowerPC Mac with Xcode 3.1 (gcc-4.0 and the 10.4u SDK): build the TLS stack
(`tls/build.sh`), `make -C expat`, `make -C dav`, `make -C sparkle`, then
`make -C davbridge pane`, which makes `davbridge/build/pane/DAV Bridge.prefPane`.

| Folder | What |
|--------|------|
| `dav` | libppcdav: CalDAV and CardDAV, sign-in (app passwords, Nextcloud Login Flow, OAuth device code), two-way sync with a crash-safe state file |
| `davbridge/src` | the engine: Address Book (ABMap, ABStore), iCal through Sync Services (ICMap, CalStore), accounts and the background agent |
| `davbridge/pane` | the System Preferences pane |
| `davbridge/test` | the tests (`make test` needs nothing; the rest use test accounts and say so) |

`make -C davbridge test` checks the contact and event mapping on every CPU slice. The
end-to-end and safety tests (`caltest`, `calfuzz`, `abtest`, `abfuzz`) need a test
account on a server and a Mac user whose Address Book and calendars they may change;
they refuse to run as anyone but a test user.

## Licence

DAV Bridge is MIT licensed. Copyright (c) 2026 Chris Stuberg. It includes OpenSSL
(Apache 2.0), curl (curl licence), zlib (zlib licence), Expat (MIT), Sparkle (MIT) and
Nayuki's QR Code generator (MIT); their licences are in
`DAV Bridge.prefPane/Contents/Resources/Licenses`.

Nextcloud and iCloud are trademarks of their owners; DAV Bridge isn't affiliated with
them.
