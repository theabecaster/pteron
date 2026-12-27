# Pteron Privacy Policy

Effective December 27, 2026.

Pteron is an iPhone, iPad and Apple Watch app for Rex, a terminal multiplexer, with a companion
program, Pteron Beacon, that runs on your computers and sends you notifications. Pteron is made
by Abraham Gonzalez. This policy covers the app, Beacon and the Pteron push service.

In short: Pteron has no accounts, no analytics, no ads and no tracking, and sells no data. Your
sessions go straight between your devices and your computers. The only thing we keep is what the
push service needs to deliver notifications to your phone.

## Your sessions

Pteron connects directly from your iPhone or iPad to Rex on your own computers, over your own
Tailscale network. What you see and type in your sessions, the files you browse, and the dev
servers you open from a computer go only between your device and that computer. They do not pass
through any server of ours, and we cannot see them.

Photos and files you send to a pane go only to the computer that pane runs on. Files you save
from a computer stay on your device or go where you choose to share them.

From version 1.0.2, a message you write for a pane and haven't sent is saved on your device, with
its files, so that it isn't lost when the app closes. It is left out of backups, and is deleted
when you send or clear it, when its session is gone or its computer is removed, or after 30 days.
Its text never reaches us, and its files go only to the pane's computer, while you have the
message open.

What you share to Pteron from another app is saved on your device, left out of backups, until the app
can put it in the message for the agent you picked. From then on it is part of that message, as above.
One that can't be added waits. It is deleted when you delete it, when the app opens and the agent's
computer has been removed from it, or, once it has waited 7 days, the next time you open Pteron or
share to it. What a share that was cut short left behind goes the same way after an hour.

To list your agents in the share sheet, the app saves the names of the agents, their sessions, tabs and
computers, the titles of their tabs and panes, and the name and process number of each agent's program.
This list stays on your device and is left out of backups.

## Notifications and the push service

Notifications are optional. When you turn them on, Beacon on your computer sends each
notification to the Pteron push service, which passes it to Apple Push Notification service for
delivery to your phone. The push service runs on Cloudflare. Cloudflare and Apple handle this data
for us, and give it the same or equal protection as this policy.

The push service stores:

- your phone's notification token, which of Apple's delivery environments it uses, and a
  fingerprint (a one-way hash) of that token;
- a random id and a fingerprint of a random key, both made by the app on your phone, which let
  your phone change or delete its entry and nobody else;
- for each computer you get notifications from: a fingerprint of the secret its Beacon uses, the
  computer's name, when it was added, and whether it is one of your own computers;
- daily counts of notifications and changes, to enforce its limits.

To limit requests, it also counts requests per network address. It keeps only a fingerprint of
the address, never the address itself, and deletes each count within a day after its time
window ends.

While you are at one of your own computers, its Beacon can tell the service so, for up to 15
minutes at a time, so your phone is not notified about what you can already see. This record
names no computer and no person, and it is deleted when it expires.

The push service never stores or logs what a notification says. Its log holds only which kind
of request it was, the result, and Apple's answer. It keeps fingerprints of keys and secrets,
never the keys and secrets themselves.

Turning notifications off stops your computers from sending them and keeps your phone's entry
for when you turn them on again. **Remove Beacon**, or removing a computer from the app, deletes
that computer's entry. Entries unused for 180 days are deleted, and so are entries whose
notification token Apple no longer accepts.

We use this data only to deliver your notifications. It is kept with this iPhone's entry, so App
Store Connect lists it as linked to your device, but it holds no name, email or account. It is
not used for tracking, and not shared with anyone other than Cloudflare, which runs the service,
and Apple, which delivers the notifications.

## Installing Beacon

When you install Beacon on a computer that asks for your account's password there, you can type it
in the app. The app passes it to that computer only, over your own connection to it, and does not
keep it. It never reaches us.

## The camera, the microphone and your photo library

Pteron uses the camera only to scan the pairing code a computer shows, to take a photo you choose to
send to a pane, and to take a photo or video you choose to add to a web page you opened from a
computer. It uses the microphone only for the sound of such a video, which goes only to that page.
A web page cannot turn on the camera or the microphone itself. Nothing else is recorded. Pteron adds an image or video to your photo
library only when you choose to save it there.

## Diagnostics

Pteron keeps a log of connection events and the crash reports iOS gives it on your device.
**Send Diagnostics** (Settings → About) shares them as a text file only when you tap it, and only
to where you choose in the share sheet. The file has no computer names or addresses. Nothing is
sent to us automatically. If you turned on sharing with app developers in iOS's Analytics &
Improvements settings, Apple may share crash reports with us, as it does for every app.

## Widgets and Apple Watch

The widgets, the controls and the Apple Watch app show data that the Pteron app keeps on your
devices. The watch gets it from your iPhone. They do not send it anywhere else.

## Other services

- **GitHub.** When you install or update Beacon, the app reads Beacon's release information from
  the Pteron project on GitHub, and your computer downloads Beacon and its updates from there.
  GitHub's privacy policy applies to those downloads.
- **Tailscale and Rex.** Your devices reach your computers through Tailscale, and your sessions
  run in Rex. Their own privacy policies apply to them.
- **Apple.** Notifications are delivered by Apple Push Notification service.

Pteron is independent. It is not affiliated with or endorsed by Superlogical (the maker of Rex),
Tailscale, or the companies behind the coding agents it shows.

## Children

Pteron is a tool for software developers and is not directed to children. We do not knowingly
collect personal information from children.

## Changes

If this policy changes, the new version is published here with a new effective date. The history
of every change is in this file's history on GitHub.

## Contact

Questions about this policy or your data: open an issue at
https://github.com/theabecaster/pteron/issues.
