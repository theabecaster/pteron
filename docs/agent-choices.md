# Answering an agent's request

An agent that waits for a permission, or has a question, can be answered from a sheet or from its
notification, instead of by keys typed into its terminal. The Beacon on the agent's computer reads the
request and gives the answer to the agent. The phone shows the request and sends what the person decided.

The one rule: an answer goes only to exactly the request the person saw, once, never by itself after a
reconnect, and never while any part of the request could not be shown.

## Where it shows

**Answer** is in the Pane Actions menu and in the menu of a waiting agent's row (touch and hold), and a tap on
a request's notification opens the same sheet over the pane. `ServerConnection.offersAnswer` decides, without
asking the computer: the pane's top record says `blocked` and was read on this connection, the pane is a
terminal of that computer itself, and Beacon said that it can answer this agent, or could once the phone is
allowed (`AgentAccess.offers`). An older Beacon says nothing of it, and nothing new shows.

Nothing opens by itself, nothing counts down, and after an answer no next request comes until the person asks.

## The permission

There is one permission per computer, for every agent there, and no setting. The first time, the sheet asks
"Answer Agents From This iPhone?" and says what is read, what a notification then holds, and that Beacon adds an
entry to the settings of Claude Code and Qwen Code. Allow works as Last Answer's does
([last-answer.md](last-answer.md), The permission) and covers last answers too: the phone asks for exactly the names
the question described (`AgentAccess.Offer`). A Beacon that knows last answers only gets the older question and
the older request. What Beacon couldn't change in an agent's settings is said on the sheet.

Settings → Notifications → the computer's menu → **Agent Access…** takes all of it back.

## What can be answered where

| Agent | In the sheet | From a notification |
|---|---|---|
| Codex, Claude Code | permissions and questions | a permission that the notification shows whole |
| Qwen Code | nothing | a command that the notification shows whole; no other tool |
| Pi | nothing: it asks for no permission | nothing |

Qwen Code shows nothing in its pane while Beacon holds its request, so Beacon lets go once the app is in front. A sheet
could then only fail. So Beacon holds only what its notification can answer, and says with `opens` = `pane` in the push that
Show and a tap open the pane, where Qwen Code's own dialog comes up. It holds nothing when no phone can get that
notification with its buttons. The push of a dialog that Beacon let go for what it asks has no Enter, since Enter would
allow it and the push doesn't show what. The agent's row and the watch can't tell such a dialog from any other. `helper_status` doesn't name Qwen Code among
the agents the app can answer, so no menu has **Answer** for it. The app has no rule of its own for its name.

## Reading a request

`AgentChoice` (`State/AgentChoice.swift`) takes what Beacon sends strictly.

- A kind, role or detail the app has no name for, an id of another form, or the same id or words twice:
  the request is for the pane ("Answer this one in the pane.").
- Beacon says it isn't whole, a field is there that the app doesn't know, a character in it can't be seen, or
  there is nothing to show of what would be allowed: it is shown with "Part of this can't be shown here. Answer
  it in the pane." and only its no can be given.
- Beacon's line for what a request does (`summary`) is the headline, with its warnings under it. Without one, or
  with a damaged one, the headline is the request's title.

Codex's request doesn't say when the agent asked for a command to run outside its sandbox (`require_escalated`):
the app server of Codex 0.180.0 leaves it out, and Codex's own prompt doesn't show it either. So the phone can't
warn of it.

Several requests in one pane come oldest first, and only the oldest is shown: it is the one the agent waits with.

## The sheet

`ChoiceSheet` is one scroll view: the line, the warnings, the command or the file and its change, the folder, what
else there is, and last what the agent says about it, marked as the agent's words. The buttons come after all of
it and are not pinned, so a long command has to be scrolled past. Allow Once is the highlighted one, but not beside
a warning: there the no comes first and all look the same. Of the fields the app has no name for, an edit's
`replace_all` is said in words when it is true and left out when it is false; the others are shown as they are. A command breaks at any character and is never
cut (`CodeText`). VoiceOver reads it with its punctuation, and a change's lines as "Removed" and "Added".

`ChoiceLook` (`State/ChoiceLook.swift`) is one look at one request. What the sheet shows is never replaced by another
request; a notification for another one closes the sheet and opens a new one. The buttons take a touch only once
the sheet has stood still for half a second, so a touch meant for what was there before allows nothing.

| What came back | What the sheet does |
|---|---|
| sent | closes, "Sent." |
| this phone sent an answer to it before | "Already answered.", Show Pane |
| ended, and nothing waits in the pane any more | "No longer waiting. Check the pane.", Show Pane |
| ended, and the pane still waits | "Answer this one in the pane.", Show Pane |
| ended, and the pane's status can't be had or read | as unsure |
| unsure | "It may have been answered. Look in the pane.", Show Pane |
| nothing left, or Beacon was busy | "Couldn't reach studio.", Try Again |
| anything else | "Answer this one in the pane.", Show Pane |

Beacon says "ended" of every request it doesn't know, also of one it forgot when it restarted. So the phone reads the
pane's status after that word (`ChoiceEnd.checked`), for the sheet and for a notification's buttons. A pane where nothing
waits doesn't say who answered, so the app doesn't either. A status that is missing or malformed says nothing at all.

A notification asks for its tab first, and showing a tab puts away every sheet. So the notification's sheet comes up once
the tab shows and nothing is on its way off the screen (`AgentChoices.open(_:ask:…)`). When the person has gone to
another tab by then, or another window shows the tab, it doesn't come (`WindowModel.shows`). When the pane has moved
to another tab since, the tab that holds it now shows (`WindowModel.openPane`).
A sheet that is still coming up goes only once it is up: `WindowModel.sheetLeaving` counts it as leaving already, or
the request would come up on it and go with it.

Closing the sheet doesn't take back an answer that is on its way; a notice then says how it ended. When the app
locks, or the computer is removed, the sheet goes and an answer that hasn't left stays here. That holds for every answer
that was on its way when the app locked, also one whose sheet was closed before and after the app is open again:
`ChoiceAnswers` compares `AppLock.locks` as the last thing before it sends.

## Once

`ChoiceAnswers` (`State/ChoiceAnswers.swift`) is the only way an answer leaves, from the sheet and from a
notification. Before it leaves, its random `action_id` is written to `choice-answers.json` in the app's support
folder, with the request's id and nothing of its text or the answer's. What can't be written down isn't sent.

- Certain that nothing arrived: Try Again sends the same answer with the same id, and Beacon takes an id once.
- Not certain (the connection dropped after it left, no reply, the app ended meanwhile): it is over, "may have been
  answered", and no launch, reconnect or button sends anything for that request again.

Every read and every answer is signed with the key the computer's Allow gave the phone (`AgentProof.choices`,
`AgentProof.choiceAnswer`), over the ids of the current connection. The wire is in `Relay/fixtures/choices.json`, which
Beacon's tests make and the app's tests read.

## From the notification

An app that registers with `push_version` 4 gets three more categories, but `AGENT_CHOICE` only from 6 on: an app from
before that checks by an older limit, so Beacon sends it `AGENT_PICK`, and Qwen Code shows its own dialog.

- `AGENT_CHOICE`: the notification shows the request whole. It has **Show**, **Deny** and **Allow Once**, the last two
  only on the unlocked phone. Show is first and does what a tap does ([notifications.md](notifications.md),
  Answering from a notification).
  With `opens` in the payload they open the pane and not the sheet.
- `AGENT_PICK`: any other open request. No buttons; a tap opens the sheet.
- `QUESTION`: the question of one of Rex's own actions. No buttons; a tap opens the pane.

`ask` in the payload is the request's id. A button answers that request on the one computer the notification came
from, never one found by its pane. The words in a notification came through the push gateway, and the phone's
signature covers the id and the answer, not the words. So `AppModel.answerChoice` first asks Beacon for the
request, and `ChoiceNotice` lets the answer go only when Beacon's own text for a notification (`notice`) is the body byte for byte,
the request is whole, exactly one decision has the role that was tapped, and, for Allow, none of the warnings
is one that belongs on the sheet (`Finding.sheetOnly`). Allow Once also needs a phone that showed the notification whole
([below](#what-a-notification-shows-whole)). Anything else sends nothing, also when Beacon can't be asked or
the time runs out. Any new way to answer that doesn't show Beacon's own text has to go through the same check. In
the background it uses one short connection of its own (`OneShotHelper`, over SSH where the computer was added so), which proves Beacon's pinned key anew. It is one
attempt for one tap, also to a computer that had stopped answering ([architecture.md](architecture.md), Offline).

What ended well removes the notification, unless a newer one has its place by then. Everything else puts it back as a banner without a sound, which a Focus holds back, with the words of the table
above, or "Not sent. Open Pteron to see the request.", and no buttons. A tap then opens the sheet with Beacon's own
text, except where an answer may have arrived or only the pane can take one: that opens the pane. Under Require Face ID nothing
leaves from a notification.

A command that waits for root is another thing, with its own category, messages and keys. It is never allowed from a
notification or the watch: [root-commands.md](root-commands.md), The sheet.

## Testing

`AgentChoiceTests`, `ChoiceLookTests` and `ChoiceNotificationTests` hold the rules above. `-choiceDemo`
([debug-args.md](debug-args.md)) shows each state with a made-up request.

## What a notification shows whole

iOS cuts an opened notification at a fixed height. It shows no ellipsis and doesn't scroll, and Allow Once stays in
reach. So a request goes whole into a notification only within a limit that was measured, and the app
looks again when Allow Once is tapped.

**The limit** is the same in Beacon (`ROOMS` in `Relay/src/push.rs`; Relay/README.md, step 13) and in the app
(`NotificationRoom.rooms`). The title has 22 columns and the subtitle 20, so each is one line. The body has to fit both

- 6 lines of 26 columns, for a phone held upright, where a line is narrow, and
- 4 lines of 46 columns, for an iPhone on its side with the keyboard up, where a line is wide and there are few.

Nothing tells which of the two it will be, so the worse one counts. A column is as wide as the widest digit with Bold Text
on, and capitals, m, w, `@`, `%`, `&` and all that isn't ASCII count 2. Lines are counted the way iOS breaks them, and never
too low: at a blank, after `/` and `-`, and each line break begins one. Characters of unknown size (an emoji, a mark over a
letter, a tab, one that is hidden or turns the direction) aren't let through: in the body they rule the notification out,
and in the title and the subtitle `…` stands for them, as it does where one of the two was cut. No word has more than 20
columns, because iOS breaks a longer one at the end of the line and adds a hyphen that isn't in the command. What is
over the limit is `AGENT_PICK`, or for Qwen Code its own dialog. `Relay/fixtures/whole.json` holds the two counts
together: the tests of both read it.

**The app's check** (`NotificationRoom`, asked in `NotificationActions.choose`). Allow Once sends nothing, and the
notification says "Not sent. Open Pteron to see the request.", when

- the text size is larger than the standard one (Large), or isn't known;
- the screen isn't one that is known to have the room. Known are iPhones from 390 × 844 points on, up to 500 wide, iPhone SE
  (375 × 667) and both screens of iPhone Duo. That refuses iPhone 13 mini, a zoomed display that is smaller, an iPad, and
  whatever can't be read. `UIScreen.main` was the Duo's folded screen in every posture on the simulator, and on a real
  Duo that was open: 461 × 678 there, 466 × 678 on the simulator, so both are known. The app can't
  tell which of the two the notification was on, and the limit is what both show;
- the title, the subtitle or the body is over the limit. An older Beacon sent up to 100 columns and 6 lines, and the
  title and the subtitle came through the push gateway unchecked.

It is asked before Beacon is, and again as the last thing before the answer leaves. Deny isn't held back. Where the
check would refuse, the category is registered without Allow Once (`AppDelegate.notificationCategories(allows:)`), at
launch, whenever the text size changes, and as the app comes to the front or leaves it. That is only to spare the
person a button that does nothing: a suspended app may hear late of a new text size, so the check at the tap is what
counts. On the simulator the size was right from the first moment of the action, also in an app that was in the
background when it changed or wasn't running.

**Measured** on simulators with iOS 27.2 at the standard text size, with `simctl push`, opened by a long press on the
banner. While a keyboard is up the banner has the least room. Lines are those of the body that were whole below one of
title and one of subtitle:

| On its side, keyboard up | Lines | Allow Once |
|---|---|---|
| iPhone SE, 375 × 667 | 6 | yes |
| iPhone 13 mini, 375 × 812 | 3, the fourth cut in half | no |
| iPhone 17e, 390 × 844 | 4 | yes |
| iPhone 17, 402 × 874 | 4 | yes |

A line there is 475 points wide. The opened notification was 90, 107 and 116 points high on the last three, so it grows with
the screen, and the 17e is the bound for the iPhones that weren't measured. iPhone Duo on its side showed at
least 7 lines, folded and open; its lines are 271 points wide, the narrowest of all. Upright there was room for more than
6 lines on each of them.

A real iPhone Duo, open, with the keyboard up, Display Zoom at Larger Text by its owner's word, and the text size at M,
showed 13 lines of 32 digits. Folded it wasn't measured: its screen is 5 points narrower than the simulator's, less than
the line that is to spare there.

Not measured: another real phone, its locked Lock Screen, an iPad, Notification Center on the open Duo, Display Zoom on other phones, and Bold
Text at these limits, whose letters were measured in the system font alone.

**On a paired Apple Watch** iOS shows the notification with the same buttons, and tells the app nothing about where one
was tapped. So the check above holds for a tap there too, though it looks only at the iPhone.

- Measured on simulators of the SE 3 (40 mm) and the Ultra 4 (49 mm), at the standard and the largest text size, with
  notifications the paired iPhone mirrored: the text was never cut. An end mark at the end of the text always
  came before the buttons, which follow in the order Show, Deny, Allow Once.
- Only documented by Apple, not tried: a Double Tap runs the first action that isn't destructive. That is Show, and a
  test holds the order and that neither Show nor Deny is destructive.
- Show on the watch opens Pteron's watch app, not the app on the iPhone.
- Not measured: a real watch.

One gap remains, and only for a person who gave Pteron a text size of its own (Settings → Accessibility → Per-App
Settings) that is Large or smaller while the system's is above Large. iOS draws the notification in the system's size, and
the app reads its own, so Allow Once can be offered, and answer, beside a text that was cut. The other way round it is only
refused without need. Measured on a simulator with iOS 27.2, the system at XXXL and the app at L, and the reverse, also in
an app that the action launched: the application, the screens, the scene, a view, `UITraitCollection.current`,
`UIFont.preferredFont` and `UIFontMetrics` all gave the app's own size, and Core Text's interface fonts don't change with
either. So nothing public that was tried tells the app the system's size, or that the two differ. Not measured: what an
extension reads, since `simctl push` starts no notification service extension.

After a change to the limit, or with a new iOS, measure again with the widest characters, the most lines, the longest
title and subtitle, and a mark at the end.

On the simulated iPhone 17 the closed notification showed four lines of the text at the standard size,
about 130 characters, and six short lines at the largest; the rest was cut with an ellipsis. Its buttons show only
once it is opened.
