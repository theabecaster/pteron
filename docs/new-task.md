# New Task

Starts an agent in a new tab with its first message: a folder, an agent, the message, Start. One
sheet (`NewTaskSheet`, `NewTaskModel`), opened with `AppModel.showNewTask()`.

## Where it is

It shows only while a connected computer can start one (`ServerConnection.startsTasks`): its
terminal creator lists the options `command` and `cwd` for a new shell on its own host. An older
Rex and the sample computer don't.

- "New Task…" after New Tab in the title menu and the Pane Actions menu (`TabActions`), and in the
  command palette, which has it with no tab open too (`client.tab.new_task`, the app's own action).
- A long press on the sidebar's `+`: New Session and New Task. A tap still makes a session. With
  two computers or more `+` is a menu, and New Task is its last row.
- Under the text of the empty Agents list. The Agents sheet closes first (`DismissalWait`).

## The sheet

- **Computer**, only with two or more that can start a task. It opens on the pane's own.
- **Folder**: the one the pane on screen works in (`ServerConnection.folder(of:in:within:)`, 3 s at
  most). Start waits for it. With no answer the row says Choose, since Home Folder could be the
  wrong one. The menu lists the folders tasks started in, then those of the open panes, 8 at most,
  then Home Folder. The panes are asked when the sheet opens: local shells only, the first 24 in the
  sidebar's order, four at a time. Nothing is kept on a pane. A chosen folder never changes by
  itself.
- **Agent**: the one in the pane on screen, else the one a task used last. The list is the agents
  seen on the computer itself, not through ssh (`Prefs.taskAgents`), and those one look finds: four
  `list_dir` calls through a local shell pane, matched by exact file name, once per connection
  (`lookForAgents`). Nothing is run. On cellular it looks only when no agent is known.
- **The message**, with smart quotes and dashes off, as in Compose. ⌘Return starts.
- A line under it only when something needs saying: no agent, the message will wait in Compose, or
  why Start didn't work. A failure never shows as a notice behind the sheet.

A swipe closes the sheet only while the message is empty. Cancel drops the message. Anything else
that closes the sheet (a tapped push) keeps it for the next one.

## The start

`ServerConnection.startTask` sends one `session.new_window`, or `session.create` when there is no
session to use, with `cwd`, `command` and, where listed, `interactive`, so the person's shell reads
its startup files and finds what they put on the PATH. Rex gives the program each argument
unchanged. Nothing is typed into a shell. An alias the person has for the agent doesn't apply: an
agent started here asks for permission as it does by default.

- **The session** is the one with a pane in that folder, the one on screen first, else the one on
  screen, else a new one.
- **The folder is listed first** (`folderProblem`), because Rex opens the home folder in place of one
  that is gone. Missing, not a folder and not allowed are said in the sheet. Without a local shell
  pane, or without `list_dir`, it isn't checked.
- **Once.** Start is off from the tap to the answer. A request that left is never repeated. If the
  connection drops first, the sheet stays and says to check the tabs. After 10 s without an answer
  it says so, and Cancel still works.

## The message

| Agent | Command | |
| --- | --- | --- |
| Claude Code | `claude <message>` | Answered after its trust screen (2.1.358) |
| Codex | `codex <message>` | The same (0.177.4) |
| OpenCode | `opencode --prompt <message>` | Sent (1.18.23) |
| Cursor, Gemini CLI, Amp, Aider | the program alone | Not proven: the message waits in Compose |

`TaskMessage` prepares it: a leading `-` gets a space before it, so it is no option; a single word
gets a space after it, so it is no command of the program ("update"); control characters other than
line ends and tabs go. It waits in Compose when it is over 16 KB, and on a computer not known to be
a Mac or Linux: on Windows agents often start through a `.cmd` file, where `cmd.exe` reads `%`, `&`
and quotes again.

The message is on the program's command line, so other users of that computer can see it in its list
of processes. The app writes it to no log and saves it nowhere.

## Until the agent has it

`PendingTasks` keeps the message safe, in memory:

1. The new pane's Compose holds it as its draft, closed, before the pane shows.
2. The first status that isn't idle, live or read, says that the agent has it, and the draft goes: at
   once, or when an open Compose closes, and only if it wasn't edited. Waiting for a sign-in
   (`auth`) doesn't count, since a sign-in screen may drop the message.
3. If the program ends or the pane closes within 15 s of the start and before that, the message is
   in the next New Task on that computer.

If a trust or sign-in screen drops the message, it is still in Compose. Nothing is sent by itself. An
agent that reports no status leaves its draft there.
