# Approving root commands

An agent on a Linux computer that needs root asks with `pteron-sudo`. The command waits up to 90 seconds until
the paired phone has shown it and the person has approved it with Face ID. Then the root program there runs exactly
that command, once. This page is the app's side. The program is in `Root/`, and what may be asked for is in
`Root/src/list.rs`: installing, updating and removing packages, and starting and stopping services.

The one rule: what is signed is the identity of the very bytes that the text on the sheet was read from, after a
Face ID of its own, and only the computer's sealed word says that something runs.

**What an approval means.** Full control of the computer, for that command. A package or a service can do anything
there. The sheet says so each time, and never that a command is safe.

## Who is believed

The computer and the phone hold each other's keys from the pairing. Everything the computer says about a command is
sealed to this phone, for this account, and for the one question it answers (`RootWire.info`). Beacon and the push
service carry it and can't read it. So Beacon is believed in three things: that nothing waits, that this phone isn't
the paired one, and that a denial arrived. None of them can start anything. What it says after an approval has left the phone is
never taken for "nothing ran".

The notification names the computer and nothing else. It opens the app, which then asks what waits. That may be a
newer request than the one it came for.

**Never from a notification or the watch.** An agent's request can be allowed on a notification that shows it whole
([agent-choices.md](agent-choices.md), What a notification shows whole). For root there is no such notification: the
command isn't in it, `ROOT_REQUEST` has no buttons, and the gateway refuses the push with any other field. So nothing of a
command can be cut there, and the sheet shows all of it above the buttons. An answer to an agent's request goes to Beacon
as `choice_answer` by that request's id, and an answer to a root command as `root_answer`, signed after Face ID in the
app. Neither can stand for the other. The watch gets nothing of root commands: its Enter and Interrupt go to an agent's pane,
where `pteron-sudo` reads no answer.

## Reading

`State/RootWire.swift` reads and writes the messages. It is strict: one protocol number, one set of surroundings,
visible ASCII only, nothing left over. `Root/fixtures` holds what each side's code made; `RootWireTests` reads the
Rust side's and the Swift side's, and refuses all of `refused.json`. A request whose computer, account or user number
isn't the pairing's is never shown. One that doesn't open may be meant for
another phone, because Beacon asks both while a pairing is being changed: there is nothing to approve, and the pairing stays. A program older than `RootVersion.oldest` is told to be updated.

`State/RootCommand.swift` says in one plain sentence what the command does. It stands above the command and never
replaces it. It exists only if every word of the command was understood, and without one there is no approval: a newer
program's command is shown with "Pteron can't say what this command does. Update Pteron, or run it at the computer." and **Deny**
alone, and `RootCenter.sign` refuses to sign it. So the two lists go together: whatever `Root/src/list.rs` takes needs a sentence here first. A package's architecture
is said too ("libc6 for i386"). `dnf` and `pacman` may find another package under a name, so the sentence says "what dnf
finds under the name …".

## The sheet

`RootLook` (`State/RootLook.swift`) is one look at one request; `RootSheet` draws it; `RootApprovals`, owned by
`WindowModel`, puts it up.

- It belongs to one window, the one the notification or **Show** was tapped in ([architecture.md](architecture.md), Several
  windows). A computer has a sheet in one window only: opened in another, the first goes, and can't be tapped from that moment. One whose
  answer is on its way stays. When the window closes, Face ID's question goes with it.
- One request is answered once, in whatever window: every answer goes through `RootCenter`, which keeps the identity of those
  answered since the launch. A second one is not sent, and the sheet says "Already answered. Look in the pane." Only a denial that
  may not have arrived and an approval that never left can be given again.
- The lock closes it in every window, and an answer that hasn't left by then doesn't leave any more, also when its sheet was closed before
  (`AppLock.locks`).
- It opens only after a tap: on the notification, or on **Show** in the notice that takes the notification's
  place while the app is in front. The notice also shows only for a computer this phone is paired with.
- While the app is locked every computer that asks keeps a place of its own (`RootsWaiting`). Once it opens, the last tap
  gets the sheet and the others a notice. A request that comes by itself never takes a tap's place.
- The request on it is never replaced. One that comes meanwhile is told of in a notice, once the first has ended.
- The buttons come after the whole command and take a touch only once the sheet has stood still for half a second.
- It names the computer as it named itself when it was paired. If two paired computers gave the same name, the app's own name for
  it follows: "ubuntu (Home Server)".
- Its time runs from before the question left the phone, so the phone's count is never too long. When it is
  over, the sheet says that nothing waits any more.
- The app covers the sheet when its window resigns, so the command isn't in the app switcher. The command is in memory
  only: not in the log, a notice, a widget, the watch or a file.

**Approve** makes a new `LAContext` and signs with it. There is no passcode in the place of Face ID, and nothing stays unlocked.
Leaving the app, the lock, closing the sheet and the end of the time each end that context, and a signature
that still comes is dropped. After it, the app must be in front again before anything leaves; a call keeps it from that.

| What came back | What the sheet says |
|---|---|
| the sealed word that it started | Running on studio |
| the sealed word that it didn't | Not run. (Not run: the time was over. if the phone's count was) |
| anything else: no answer, an empty one, one that doesn't open, a lost connection | Couldn't confirm. Look in the pane. |
| a denial that arrived | Denied. Nothing was approved. |
| nothing was asked: this phone answered it before | Already answered. Look in the pane. |

After an approval has left there is no second one for that request, and no Try Again. Only `busy`, with which Beacon says
that it passed nothing on, sends the same bytes again; when the time ends meanwhile, the sheet says "Couldn't confirm."

## Keys

`State/RootKeys.swift`: two P-256 keys in the Secure Enclave for each computer. One opens what the computer sealed and
never asks anybody. The other signs, needs Face ID each time, and stops working when a face or finger is added
(`.biometryCurrentSet`). The app then says "Face ID changed. Pair again at the computer." and never makes a new key by itself.
iOS's hash of the known faces is stored with the pairing only to tell that case from others; the enclave is what refuses.
A simulator can't make such a key and uses ordinary ones (`SimulatorRootKeys`, not in a build for a phone).

The pairings are in `Root/pairings.json` in the app's support folder: readable while the phone is unlocked, left out of
backups, of no use on another phone. A file that can't be read is not an empty one, and nothing is written over it.

## Setup

Settings → Notifications → the computer's menu → **Approve Root Commands…**. The item is there when Beacon's status
says `root` with one of two words (`RootArch`) and the program for it is published, or when this phone is paired. Nothing else in the app
mentions it.

The app shows the lines to run at the computer and runs nothing itself. All are fixed when the app is built
(`RootProgram`): the download, and `Root/setup.txt` letter for letter with the file's name and SHA-256 in it. On a computer that is
paired already the second one only updates the program, so the third, `pteron-root pair`, follows for that case: a new phone, or
**Pair Again**. On a new computer the second line waits for the phone, and the page is gone before the third matters. No line
holds anything that came from a computer. `RootSetupTests` compares the second with the file.
When its terminal closes, the second line ends and takes its folder in `/root` with it. sudo-rs (Ubuntu 26.04) doesn't pass that on:
there it ends by itself, after 10 minutes without the phone or 5 without the digits.

**For a release of the root program**: `Root/package.sh` writes `Root/dist/setup-<arch>.txt`. Put both hashes into
`RootProgram.hashes` and the version of `Root/Cargo.toml` into `RootProgram.version`; it must not be older than `RootVersion.oldest`,
or every command is refused as too old (`RootSetupTests`). While `hashes` is empty no computer is offered the setup; only the Face ID
text (`NSFaceIDUsageDescription`) names root commands then. All steps in their order: [release.md](release.md), The root program.

**Pairing** (`RootSetup`): one tap on Continue answers one commitment.

1. Ask every two seconds until the computer has committed itself to its offer.
2. Only then make both keys and the random number, and send them. The offer that comes back must be the committed one.
3. Face ID, and the signature over the whole exchange.
4. Eight digits from the exchange, which the person types at the computer.
5. Ask until the sealed word that it is paired opens. It comes once: if an answer got lost and nobody waits there any more,
   the app says so, and the person pairs again.
6. The person says whether the computer says so too. **Yes** stores the pairing, in the place of an earlier one, which was good until
   then.

A break while the messages of steps 2 and 3 are exchanged, or five minutes without an end (counted anew after step 1), ends the attempt.
Another needs a tap, at most five in ten minutes, and makes new keys. Beacon's status says `root` also where the program
can't reach it, so an attempt that nobody answers ends too, and the app points to the computer's terminal.

**Digits of somebody else.** Beacon may put any text into a notification, and may pair a phone of its own with the computer if the
person types that one's digits. So no push shows over the setup, test or not (`PushPresentation`), and the page with the lines says
where the digits come. iOS shows what arrives while the app is not in front, so there only those words help. After an attempt that
failed while the computer could have been paired so, the page says to run `remove` there if it says "Paired with your iPhone".

**A computer added with SSH** works like any other: the messages go through Rex and Beacon, whichever way the phone reaches Rex. But
the push has to name the computer so that the app finds it: by the app's own name for it, which it gives Beacon with its registration
(docs/notifications.md, The name of a computer over SSH), or by Rex's Tailscale address. The notification then reads "A computer asks
for root", since the app's name for it is a random id. Where Beacon has neither, its status has no `root`, so the item isn't there,
and `pteron-sudo` hears at once that no phone can be asked.

A pairing belongs to one computer in the app, and so to the Rex server that the app reaches there. Beacon keeps that server with
the phone and sends the push from it alone. So where the app has a computer twice, the notification opens the one that was paired.

**Between Tailscale and SSH.** A phone that was paired through Tailscale and then comes over SSH is somebody else to Beacon, and what
it was allowed doesn't go over. `pteron-sudo` says "No iPhone can be asked right now." until the phone is paired again. The other
way, from SSH back to Tailscale, Beacon refuses the phone while its registration through SSH is there. Removing the computer added
with SSH from the app, while it can be reached, takes that away. Then pair again. Where it could not be reached, the registration has
to go at the computer: `~/.local/bin/rex-duo-helper forget` lists the
phones with their ids, and `~/.local/bin/rex-duo-helper forget <device id>` removes this one. Then turn the computer's notifications
off and on in the app, and pair again. Turning them off alone isn't enough: Beacon keeps the registration, paused. Without
that, Beacon gives the registration up only once the push service has refused two of its notifications, a
minute or more apart. The phone gets neither of them.

A computer whose notifications are off on this phone is not set up: it would never be asked. Nor is any on a phone without Face ID or
Touch ID, or with it off for the app, since nothing else can approve. The first page says so in the place of Continue, before anything
is run at the computer (`RootSetup.first`).

**Forget…** on the same screen deletes the pairing with both keys, and so does removing the computer from the app. The program stays on the computer until
`sudo /opt/pteron-root/bin/pteron-root remove`.

One phone for each computer: pairing another takes the first one's place.

## A command that hangs

An approved command runs to its end, however long that takes, and nothing else can be asked meanwhile. `pteron-sudo` names it
to whoever asks next, and after ten minutes also how to end it. An update may well take that long, so look first. At the computer:

```sh
sudo systemctl kill -s KILL 'pteron-root@*.service'
```

This ends the command with everything it started, and a request that waits. A package tool stops halfway. On a system with apt, finish
what it began:

```sh
sudo dpkg --configure -a
```

**Settings files that somebody changed.** apt and pacman keep yours and put the new one beside it. dnf keeps yours only if the
package marks the file `noreplace`. Otherwise it puts the new one in place and saves yours as `.rpmsave`.

## Trying it

`-rootDemo <state>` shows every state with made-up commands ([debug-args.md](debug-args.md)). The tests play the computer
(`PteronTests/RootStandIn.swift`). What only a real iPhone shows: the enclave's keys, Face ID's own panel, an added face, a call.
