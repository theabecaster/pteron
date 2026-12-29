# Last Answer

Last Answer shows what an agent said last as text that can be read, selected, copied and quoted, instead of
as rows of a terminal. It is read by the Beacon on the agent's computer, only when a person asks, and only
for a phone that was allowed there.

## Where it shows

**Last Answer** is in the Pane Actions menu and in the menu of an agent's row (touch and hold).
`ServerConnection.answerPlace` decides, without asking the computer:

- the computer's Beacon said in its status that it reads this agent's answers: `agents.answers` holds the
  very name in the pane's status record (`claude-code`, `codex`, `pi`, `qwen-code`). An older
  Beacon says nothing, and nothing new shows. On a Rex below API revision 24 the list lacks the agents
  whose session only Rex can tell, and they show nothing new either;
- the pane's top record says `done` and when (`updated_at`). An agent that failed has no answer;
- every agent's state was read on this connection, and the pane is a terminal of that computer itself, not
  one with ssh, tmux or a container in front.

## The permission

The first time on a computer the sheet asks "Read Answers From <computer>?". Allow proves two things to
Beacon: that the person can run commands on that computer, and which phone it is.

1. `HelperSetupCenter.allowAnswers` opens a tab there with `Relay/allow-agents.sh` (on Windows, Beacon
   itself). The sheet shows the tab live while it runs, for two seconds at least; it takes no touches, and
   the sidebar leaves it out, as an install's.
2. It types a new random code into that tab once, when the program there asks for it with the echo off, under
   the installer's own rules (`SetupCode.allows`, `WindowsCodeGate`). The code is in no argument and on no
   screen: the sheet says that it is typed unseen.
3. The phone sends Beacon its public key, sealed with the code (`AgentProof.seal`). The tab closes.

The key is made on the phone for that one Beacon. It is kept in the Keychain beside Beacon's pinned identity
and goes with it. The app has no other key that can sign: the presence key is a shared secret, and the
identity key is Beacon's. Each question is signed with it (`AgentProof.question`), over the ids of the
current connection, the pane, the record and its time. The contract is in Relay/README.md, step 12.

Beacon reads only turns that began after it was allowed, so after Allow the sheet says that the *next* answer
can be shown. Settings → Notifications → the computer's menu → **Agent Access…** takes the permission back.
Where that fails, it says that the phone can still read answers there.

None of it depends on notifications being on: Beacon keeps a paused registration, its permission included, and
answers it. So the app also asks a Beacon it doesn't sign up with what it says of this phone, once the Beacon
proved its pinned key (`PushReconciler.provenRelay`). With the master switch off, or notifications off in iOS,
the computers' rows are away, and **Agent Access** lists the ones to take it back from.

A Beacon that can also have an agent's request answered from the phone asks for both at once: the question is
then "Answer Agents From This iPhone?" ([agent-choices.md](agent-choices.md), The permission).

The two sides are tested against one file, `Relay/fixtures/agents.json`: requests the app's code made, which
Beacon's tests check and answer, and Beacon's statuses, answers and refusals, which the app's tests read.

## Never the wrong answer

`LastAnswer` (`State/LastAnswer.swift`) is one look at one turn: computer, session, pane, record and time.
When an answer arrives it is shown only if

- the pane still says that very report (`ServerConnection.standing`);
- the connection is the one it was asked on;
- the sheet is still open and the app isn't locked.

It is checked again after the text was parsed, and once more right before it is on the screen. What isn't known
then counts as another turn. The time is the report's own, word for word: where an agent says the same result
again, the pane goes on showing the first report, and `ServerConnection.saidAgain` has the newest. If the agent works again while the sheet is up, the text goes
and the sheet says that the agent has moved on. While the connection is away nothing is known, so a text that
is up stays, and one that arrives is not shown.

A Beacon that doesn't know this phone any more (`not_registered`) is signed up with again, as after a test
notification that finds this. That permission is gone, so the sheet offers the pane.

Beacon gives one reason for everything it can't read. The sheet then closes, the pane opens, and a notice says
"The answer can't be read. Open the pane to see it." Only what may work the next time has Try Again.

## The text is kept nowhere

The model holds the only copy, and drops it when the sheet closes, the agent moves on, the computer is removed
or the app locks (`LastAnswers.locked`). It is in no file, snapshot, widget, notification, log or diagnostics,
and doesn't go to the watch. Under Require Face ID the cover hides it before the app switcher's picture. Only
the person's own Copy and Reply take it further.

## Drawing it

- **Markdown.** `AnswerText` has the system read it, off the main thread, and keeps headings, lists, quotes, code,
  tables (a row is a line, with bars between the cells) and emphasis. What it can't read is shown as it came.
  Control characters and the marks that reverse the direction of text are taken out first.
- **Nothing is loaded.** An image is its description and a link to its address. HTML shows as text. Only web
  addresses that `OpenLink` accepts become links. A tap asks first, with the host and the whole address, and
  touching and holding shows the address and no preview. An address of the computer itself (`localhost`) can only be copied.
- **Long answers.** `AnswerLayout` makes the text off the main thread for the theme and text size.
  `AnswerTextView` is a TextKit 2 text view, which lays out only what is near the screen. It does lay out a
  paragraph whole, so one over 2,000 characters is cut into pieces, within a character where that is longer. The added breaks are marked and are
  never copied. Beacon sends 64 KiB at most and says when it left something out; the sheet passes that on.
- **Reply** puts the selection as a quote into the pane's Compose (`ComposeSlots.add`), or only opens Compose.
  The agent in front must be the one that was there when the sheet opened. Nothing is sent by it.

`-answerDemo` ([debug-args.md](debug-args.md)) shows each state with a made-up answer.
