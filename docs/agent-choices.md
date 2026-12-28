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
another tab by then, it doesn't come (`WindowModel.shows`).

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

An app that registers with `push_version` 4 gets three more categories.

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
is one that belongs on the sheet (`Finding.sheetOnly`). Anything else sends nothing, also when Beacon can't be asked or
the time runs out. Any new way to answer that doesn't show Beacon's own text has to go through the same check. In
the background it uses one short connection of its own (`OneShotHelper`), which proves Beacon's pinned key anew, and none
at all to a computer that has stopped answering ([architecture.md](architecture.md), Offline).

What ended well removes the notification. Everything else puts it back without a sound, with the words of the table
above, or "Not sent. Open Pteron to see the request.", and no buttons. A tap then opens the sheet with Beacon's own
text, except where an answer may have arrived or only the pane can take one: that opens the pane. Under Require Face ID nothing
leaves from a notification.

## Testing

`AgentChoiceTests`, `ChoiceLookTests` and `ChoiceNotificationTests` hold the rules above. `-choiceDemo`
([debug-args.md](debug-args.md)) shows each state with a made-up request.

How much of a command the Lock Screen shows has to be measured on a phone: send one notification of category
`AGENT_CHOICE` whose text is numbered lines, to the Lock Screen and expanded, at the standard and at the largest
text size, and count the lines and characters. Beacon's limit for "short enough to show whole" must stay below
the smallest count.

On the simulated iPhone 17 (iOS 27.2) the closed notification showed four lines of the text at the standard size,
about 130 characters, and six short lines at the largest; the rest was cut with an ellipsis. A text at Beacon's
limit of 240 characters and 6 lines is therefore not whole on the Lock Screen until the notification is held
open, which is also where its buttons are. The opened notification has not been measured yet.
