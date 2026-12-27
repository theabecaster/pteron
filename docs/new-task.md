# New Task

Starts an agent in a new tab with its first message: a folder, an agent, the message, Start. One
sheet (`NewTaskSheet`, `NewTaskModel`), opened with `WindowModel.showNewTask()`.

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

- **Computer** is always there, a menu where another one can start a task. It opens on the pane's
  own. Where that one can't, or no tab is on screen and several can, it says Choose, and the rows
  under it wait: a task never goes to a computer the person didn't have in view. The menu says how
  busy each one is ([sidebar.md](sidebar.md), Which computer).
- **Folder**: the one the pane on screen works in, waited for 3 s at most. Start waits for it. With
  no answer the row says Choose, since Home Folder could be the wrong one. The menu lists the
  folders tasks started in, then those of the open panes, 8 at most, then Home Folder. The panes
  are asked when the sheet opens (`readFolders`): local shells only, the pane on screen first, then
  the sidebar's order, 24 at most, each once. Nothing is kept on a pane. A chosen folder never
  changes by itself. A folder is written whole until the computer has said where its home folder
  is, then as `~/web-app`.
- **Agent**: the one in the pane on screen, else the one a task used last. The list is the agents
  seen on the computer itself, not through ssh (`Prefs.taskAgents`, room for every kind; Pi and Qwen
  Code by their status or program, never by a title alone), and those one look finds: four
  `list_dir` calls through a local shell pane, matched by exact file name (`AgentLook`). Nothing is
  run. The look belongs to the connection, so a sheet opened again goes on with it, and a listing
  is asked once. What is found shows as it comes; after 5 s the row stops waiting. On cellular it
  looks only when no agent is known.
- **The reads** of both rows share four places per computer (`ServerConnection.taskReads`). One that
  gets no answer keeps its place until the connection ends, so they never pile up, and none starts
  for a sheet that has gone or shows another computer.
- **The message**, with smart quotes and dashes off, as in Compose. ⌘Return starts.
- A line over the keyboard, only when something needs saying: no agent, the message will wait in
  Compose, or why Start didn't work. A failure never shows as a notice behind the sheet.

A swipe closes the sheet only while the message is empty. Cancel drops the message. Anything else
that closes the sheet (a tapped push) keeps it for the next one.

## The start

`ServerConnection.startTask` sends one `session.new_window`, or `session.create` when there is no
session to use, with `cwd`, `command` and, where listed, `interactive`, so the person's shell reads
its startup files and finds what they put on the PATH. Rex gives the program each argument
unchanged. Nothing is typed into a shell. An alias the person has for the agent doesn't apply: an
agent started here asks for permission as it does by default.

- **The folder is listed first** (`checkFolder`), because Rex opens the home folder in place of one
  that is gone. Only a listing that worked lets the start go on. Missing, not a folder and not
  allowed are said in the sheet, and so is that it couldn't be checked: no local shell pane, no
  `list_dir`, no answer in 5 s. A pane that can't be asked any more leaves it to the next, three at
  most. Home Folder needs no check.
- **The session** is the one with a pane in that folder, the one on screen first, else the one on
  screen, else a new one. A quick Start waits for the read of the panes' folders, 5 s at most, and
  Home Folder for where it is.
- **The computer is what it is at the send.** After a reconnect since the tap, or while the creator
  list isn't known to be this connection's (`ServerCapabilities.isCurrent`), nothing is sent. The
  command is made then too, so it fits the system that answers.
- **Once.** Start is off from the tap to the end. A request that left is never repeated. If the
  connection drops first, the sheet stays and says to check the tabs. After 10 s without an answer
  it says so, and Cancel still works.
- **The tab is made without the focus**, so nobody attached to the session is moved. Showing it on the
  phone makes it the active tab, as for any tab.
- **The sheet ends when the tab is there** (`finds` reads the session's view), and the tab shows, unless
  the person closed the sheet or is on another tab by then. A tab on screen that closed meanwhile
  doesn't count as leaving.
- **Created, not shown yet.** With no answer about the made tab, the sheet says that it was created.
  It waits for the connection, or asks again after 2 s and longer, up to 30 s, and opens the tab
  when it is there. It never makes a second one. Close leaves it to itself.
- **A tab that is gone** before it was seen gives the message back: to the sheet, or to the next one.

## The message

| Agent | Command | |
| --- | --- | --- |
| Claude Code | `claude <message>` | Answered after its trust screen (2.1.358) |
| Codex | `codex <message>` | The same (0.177.4) |
| OpenCode | `opencode --prompt <message>` | Sent (1.18.23) |
| Cursor, Gemini CLI, Amp, Aider, Pi, Qwen Code | the program alone | Not proven: the message waits in Compose |

`TaskMessage` prepares it: a leading `-` gets a space before it, so it is no option; a single word
gets a space after it, so it is no command of the program ("update"); control characters other than
line ends and tabs go. It waits in Compose when it is over 16 KB, and on a computer not known to be
a Mac or Linux: on Windows agents often start through a `.cmd` file, where `cmd.exe` reads `%`, `&`
and quotes again.

The space around a message stays as typed, and the limit counts what is added. A blank one can't be
started.

The message is on the program's command line, so other users of that computer can see it in its list
of processes. The app writes it to no log.

## Until the agent has it

From the moment the tab is made, the message is a draft of the new pane's Compose, on disk like any
other ([architecture.md](architecture.md), Drafts). `PendingTasks` follows it, in memory:

1. It is added through `ComposeIntake`, closed, before the pane shows.
2. The first status that isn't idle, live or read, says that the agent has it, and the draft goes: at
   once, or when an open Compose closes, and only if it wasn't edited. Waiting for a sign-in
   (`auth`) doesn't count, since a sign-in screen may drop the message. A message the agent never got
   stays, whatever the agent reports.
3. If the program ends or the pane closes within 15 s of the start and before that, the message is
   in the next New Task on that computer, unless it was sent or edited.

If a trust or sign-in screen drops the message, it is still in Compose. Nothing is sent by itself. An
agent that reports no status leaves its draft there.
