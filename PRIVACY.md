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

From version 1.0.2, Pteron can also connect to a computer with SSH, without Tailscale. It then
makes a key on your device and adds the public half to your account on that computer. The key stays
on the device and is left out of backups. Your password for the computer is sent only to that
computer, once each time you enter it, and is not saved. Your device keeps the computer's
address, your user name there and the computer's identity until you remove the computer.

Photos and files you send to a pane go only to the computer that pane runs on. Files you save
from a computer stay on your device or go where you choose to share them.

From version 1.0.2, a message you write for a pane and haven't sent is saved on your device, with
its files, so that it isn't lost when the app closes. It is left out of backups, and is deleted
when you clear it or once it is known to have arrived, when its session is gone or its computer is
removed, or after 30 days.
Its text never reaches us, and its files go only to the pane's computer, while you have the
message open.

From version 1.0.2, the text of a message you send to an agent from Compose is saved on your device
too, exactly as you sent it, so that you can use it again: the last 20 messages, and up to 30 that
you choose to keep. Text over 16 KB is not saved, nor are a message's files. A message is saved only
if the app knows, both when you tap Send and as the message leaves, that an agent it recognizes is
the program in front and takes pasted text as a message box does. Once the message has arrived, the
app asks your computer which program is in front. It saves the message only if that is still the same
running agent, and nothing it heard in between, or missed, puts that in doubt. So what you send to a
shell or another program is not saved, nor what you send while the agent reports that it waits for a
password or a sign-in. If the app isn't sure, it doesn't save the message. The app can't tell whether
a message you send to an agent holds a secret, nor that an agent asks for one without reporting it:
delete such a message from the list.

A recent message is deleted after 7 days, and when you remove the computer it was sent to. The app
does this while it is open, so a message can stay longer on your device if you don't open the app.
Messages you keep stay until you delete them. You can delete each message, or clear the recent ones,
at any time. If the saved list is damaged, the app sets that file aside and deletes it the first
time it starts after 7 days. If the file was saved by a newer version of the app, an older version
leaves it as it is. The messages are left out of backups and never reach us.

From version 1.0.2, a reply you type in a finished agent's notification is saved on your device in the same
way before it is sent. Once it is known to be sent, that copy is deleted. If it isn't, the copy stays as an
unsent message, and a notification on your device can show your words until you open the message or clear the
notification. If its pane is closed by then, the app tells you once, offers to copy it, and deletes it. A reply
sent directly from a notification is not added to the recent messages. One that was kept and that you then
send from the app is treated like any other message there. The app also keeps a random-looking number for each of
the last 64 replies, with the time and which result it answered, so that none is sent twice.

From version 1.0.2, when you leave the app it saves the tab on screen, up to 500 lines of each of its
panes, and the names of your sessions and tabs, so that you can read them before your computer answers.
They can hold anything your terminal showed. They stay on your device, can't be read while it is locked,
are left out of backups and never reach us. They are replaced when you leave the app, deleted for a
computer when you remove it or change its address, and deleted after 7 days, the next time you open the
app.

What you share to Pteron from another app is saved on your device, left out of backups, until the app
can put it in the message for the agent you picked. From then on it is part of that message, as above.
One that can't be added waits. It is deleted when you delete it, when the app opens and the agent's
computer has been removed from it, or, once it has waited 7 days, the next time you open Pteron or
share to it. What a share that was cut short left behind goes the same way after an hour.

To list your agents in the share sheet, the app saves the names of the agents, their sessions, tabs and
computers, the titles of their tabs and panes, and the name and process number of each agent's program.
This list stays on your device and is left out of backups. With **Require Face ID** on, it holds no names,
and you choose the agent in the app.

From version 1.0.2, you can read an agent's last answer as text. The first time, the app asks you to allow it for
that computer. Beacon there reads the answer only when you ask for it, and sends it straight to your
device over your own connection. Neither Beacon nor the app saves or logs it, and it never reaches us. The app lets go of it
when you close it. You can take the permission back in Settings → Notifications.

From version 1.0.2, you can answer what an agent asks from your phone. This is off until you allow it on
each computer. When an agent on that computer waits for you, Beacon reads its request: the command, the
files and changes, or the questions with their options. For Claude Code and Qwen Code it does so through an
entry in the agent's settings that it adds with your permission and removes again. The request goes to your
device over your own connection to the computer. Your answer goes back the same way, signed with a key that
only your device has. If a permission is short and nothing in it needs a closer look, its text is also in the
notification, so our push service passes it to Apple. We don't store it. For any other permission the
notification says only what kind of request it is. Beacon works out the line that says what a command does on
your computer, by fixed rules. With **Require Face ID** on, notifications carry no names and no text. Beacon
holds a request in memory until it is answered or over, and writes no request and no answer to a file or a log.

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

With **Require Face ID** on in the app, a computer whose Beacon is version 0.12.0 or later leaves
the names and words out of the notifications it sends to your phone.

Turning notifications off stops your computers from sending them and keeps your phone's entry
for when you turn them on again. **Remove Beacon**, or removing a computer from the app, deletes
that computer's entry. Entries unused for 180 days are deleted, and so are entries whose
notification token Apple no longer accepts.

We use this data only to deliver your notifications. It is kept with this iPhone's entry, so App
Store Connect lists it as linked to your device, but it holds no name, email or account. It is
not used for tracking, and not shared with anyone other than Cloudflare, which runs the service,
and Apple, which delivers the notifications.

## Require Face ID

If you turn on **Require Face ID**, iOS checks your face, fingerprint or passcode and tells the
app only whether the check passed. Pteron never gets any of them. While it is on, the widgets, the
controls, Shortcuts, the watch and the share sheet get no names and no messages from the app, and a reply from a notification is kept as an
unsent message instead of being sent. A control that is already
in Control Center can keep the name of its action until you tap it.

## Root commands

If you set up a Linux computer to ask your phone before it runs a command as root, the command is
encrypted on that computer for your phone alone. The push service never gets it, encrypted or not: it gets only
that a command waits, and which computer asks. The notification says no more than that. When you open it, the
app asks that computer for the command, and Rex and Beacon there pass it on and cannot read it. The app keeps the command in memory while it is on
screen, and never saves or logs it. The keys for this are made in your phone's Secure Enclave and never
leave it. **Forget** in the app deletes them, and so does removing the computer. iOS checks your face or
fingerprint for each approval and never gives it to the app. The app gets the result, and stores a code
from iOS that changes when a face or finger is added or removed, to tell you when you have to pair again.

The computer keeps a record of its own. Its root program writes each command, the account that asked and
how it ended into the system journal, which administrators of that computer can read. It also keeps the end
of the output of the last four commands until the computer restarts.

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
  the Pteron project on GitHub, and your computer downloads Beacon and its updates from there. It also downloads the program for
  root commands from there, if you set those up.
  GitHub's privacy policy applies to those downloads.
- **Tailscale and Rex.** Unless you use SSH, your devices reach your computers through Tailscale.
  Your sessions run in Rex. Their own privacy policies apply to them.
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
