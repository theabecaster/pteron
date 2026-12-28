# Changes

Changes shows what changed in the Git folder a pane works in, takes comments on lines, and puts the
comments into that pane's Compose. It never sends anything, and it changes nothing in the repository.

## Where it shows

**Changes…** in the Pane Actions menu, after Attach, and in Go to Anything ("git diff review" finds
it too). `ServerConnection.showsChanges` decides, without asking the computer:

- the computer is online, and a Beacon that holds this phone said `changes_possible` in its status.
  So a computer without Beacon, or whose notifications were never set up, has no Changes. One with
  an older Beacon has none until Beacon updated; Settings → Notifications says "Update available";
- the pane is a terminal on the server's own computer, and the program in front doesn't work
  somewhere else (`ProcessNames.isRemoteWrapper`: ssh, tmux, a container).

It is a sheet at every width (`PaneChanges`). It records the keyboard and gives it back, as the file
browser does.

## The list and a file

- Two comparisons: **Uncommitted**, the last commit with the files on disk, and **Since main**, where
  the branch left its base with the files on disk. The second is missing where there is no base.
- A row has the file's name and folder, its counts, a word for what isn't a plain change, and how
  many comments it has. A name that is no text, and a repository inside this one, don't open.
- What the list leaves out is said under it: files over the first 1,000, new files when the ignore
  rules can't be read, changes inside submodules. Then an empty list doesn't say "No uncommitted
  changes" but "No changes in what could be read."
- A file shows its diff in Pteron's font at the terminal's size (`DiffTable`), or a sentence where it has no
  lines: a changed mode, a rename, a file that is empty, binary, large or stored with Git LFS.
- Names and lines go through `VisibleText.clean`: what could hide text or turn it around shows as a
  mark.

Nothing is read again by itself. Pulling down reads the list or the file again, and a file's place
stays at the same line. What was read stays on screen when the connection drops.

## Asking the computer

`ChangesModel` asks through the computer's `ChangesChannel`: one question at a time, the sheets of a
computer in turn. A model's newer question cancels its older one, and closing the sheet cancels the
last: a waiting one leaves the line at once, one that is out keeps its turn for up to 0.7 s
(`grace`), as most are answered by then. Rex can't take a request back, so Beacon may still work on
it: `busy` is tried again for about 6 s, Beacon's own limit. Every question ends within 12 s
(`limit`). An answer to anything but the last request is dropped. Each reply is read off the main thread
into RexKit's `ChangeList` and `FileDiff`.

| Action | Arguments | Answer |
| --- | --- | --- |
| `git_changes` | `session`, `block`, `scope` (`uncommitted`, `branch`); for the next page `offset`, `list` | `root`, `branch`, `base`, `comparison`, `list`, `files`, `total`, `added`, `removed`, `next`, `truncated`, `untracked`, `submodules` |
| `git_diff` | `root`, `comparison`, `scope`, `path`, `old_path` | the file's facts, `patch`, `truncated`, `inexact`, `stamp` |

`comparison` stands for the folder, the commits and the scope. When one of them moved on the answer
is `stale`: the list is read again and the file asked for once more, unless the pane works in another
repository by then: then the file on screen makes way for that sentence, so no comment lands on another
repository's file of the same name. A list page that doesn't follow the one before starts the list again.
`ChangesFailure` lists the codes, `ChangesCopy` what the app says for each.

## Comments

- A tap selects a line; touch and hold, then drag, selects a range inside one hunk. The field under
  the diff takes the text. While it holds text the selection can't move, so a stray tap doesn't put
  a comment on another line. Cut lines and lines that aren't exact take no comment.
- Comments belong to the pane (`ChangesReview`, on its `ComposeSlot`), the folder and the
  comparison. They outlive the sheet, the pane's view and the app, a half-written one too: they are
  on disk with the pane's drafts, under the same rules ([architecture.md](architecture.md), Drafts).
- A saved comment whose text is being changed holds the hand-over back until the change is saved or
  cancelled; if its file left the list, the change is saved and the comment marked. A comment that goes, into Compose or by Delete, takes an open change of it along.
- **After the file changed** a comment moves only when its lines and up to three around them are in
  the new diff once, unchanged, and were there once when it was made (`ReviewComment.refreshed`).
  Anything less marks it changed: it stays out of the message until the user keeps it, under "Lines
  of 1 comment changed". A kept one goes with the lines it was made on and says "changed since".

**Add 3 Comments to Compose** reads every commented file once more first. When one can't be read, or
lines turn out to have changed, nothing goes. Then `ReviewMessage` writes the text, `ComposeIntake`
adds it to the end of the pane's draft, and only once the draft holds it do the comments go and does
Compose open.

**To one agent only.** A comment is for the agent that was in front when its first words were written
(`ChangesReview.Entry.agent`; `FrontProgram.agent`: its process, known by its name or by a status
record with that process and name as its owner). When none was, or it wasn't known, it is for nobody
and can only be copied. Comments go into Compose only when all of them are for the agent in front. The draft
keeps it (`ComposeDraft.recipient`), and Send checks it before any question, after it, and again in
the turn each write of the message leaves ([terminal.md](terminal.md), Compose, One program): with
another program in front, or when that isn't known, nothing is sent and the draft stays. Without the
agent the button is **Copy 3 Comments**, and a line over it says why.

## What protects the computer

Beacon reads the repository (Relay/README.md; `Relay/src/changes.rs`). It works on a private copy of
the index with a config of its own, so that the repository's hooks, filters, external diffs, file
monitor and remotes run nothing. This protects against programs named by a repository. It is no
sandbox: git itself still reads the repository's files, and a flaw in git would be a flaw here. The
code goes from the computer to the phone over Rex's connection, never through the push gateway.

## The diff's drawing

`DiffLayout` computes every line's rows and height off the main thread, so nothing jumps. A plain
line is column arithmetic; others are broken by Core Text, with tab stops by their drawn width.
`DiffTable` is a table with a cell per line. A cell's bitmap is only as wide as its text, very long
lines are drawn in strips, and a cell off screen has none. Goals for 5,000 lines: the layout under
50 ms, no scroll step over 8 ms, under 15 MB.

To look at it without a computer: `-changesDemo` ([debug-args.md](debug-args.md)).
