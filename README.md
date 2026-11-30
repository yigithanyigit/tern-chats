# Chats: a Tern sidebar for omp chats on every machine

[![Demo: the Chats sidebar in Tern (90 s, with narration)](demo/poster.png)](demo/chats-for-tern.mp4)

▶ [Watch the 90-second demo](demo/chats-for-tern.mp4)

A left sidebar listing every omp chat on every machine your Tern window is attached to (this
computer and remote hosts), with closed chats, forks as a tree, and a folder browser for new chats.

Each open chat has a dot: purple while it works, amber when it needs you, green when it
finished while you were in another chat, and grey once you have opened it.

Each machine's header shows three meters: cpu · mem · disk, as a dot and a percentage (green, amber
from 80%, red from 92%; mem is red once swap is larger than RAM). They come from the same helper
run as the chat list (a few kernel reads), so they add no load and no extra connection.

Projects group chats across machines: click a chat → Move to project… (or ⌃⌘G on the chat in
front), pick one or make a new one. Projects sit above the machines, in your order; click a
project to fold it, ⋯ to rename, reorder or delete it. A chat keeps its project through restarts
(it is kept by omp session id), and a fork joins its parent's project. Each row in a project names
its machine first ("mac · photon · …"). Plugins get no drag and drop in Tern, so moving is a pick.

Tabs without a chat are listed too, one line each: a terminal by its folder and the command it
runs (amber while it runs, hollow when the shell waits), other panes by title. "⧉ 2" on a row means
its tab holds 2 panes, for example a chat with a document beside it.

Several chats in one tab show as one group: the working chat (else a titled one) is the tab's row
with "⧉ N", and the others sit under it as "same tab". A chat with no title yet says "New chat".

The sidebar is for desktop windows. In the Tern iOS app the plugin does nothing, so the phone keeps
its full screen.

## Install

Needs Tern 0.9.18 or newer (the widget bar; on older Tern use plugin 0.9.x).

1. Install it in Tern: `tern plugin install github.com/yigithanyigit/tern-chats`
   (or clone it and `tern plugin link <path-to>/tern-chats`).
2. Every machine needs `python3`. The helper (`omp-recent`, in this folder) runs from here on this
   computer, and is streamed to remote hosts over ssh, so nothing is installed there.
3. Remote hosts are reached with `ssh <host>`, where `<host>` is the host's name in Tern without
   `user@`. Make that an ssh alias that logs in without a prompt.

## Projects folder

New chats start in a folder you pick. The browser opens at the projects root, which
`omp-recent` finds on each machine: `$OMP_PROJECTS` (several joined with `:`), else the first of
`~/Desktop/projects`, `~/projects`, `~/code`, `~/src` that exists, else your home folder.

## Use

| Do | How |
| --- | --- |
| Open a chat | click it (another machine's chat switches the window to that machine) |
| Chat menu: Rename, Fork, Close, Delete | click the chat you're in |
| Closed chat: Reopen, Fork, Delete | click it |
| New chat | `+` next to a machine, then pick or create a folder |
| Hide / show the sidebar | ⌃⌘B |
| Narrower / wider | ⌃⌘[ / ⌃⌘] |
| Search chats | ⌃⌘C |
| Rename the chat in front | ⌃⌘R |
| Fork the chat in front | ⌃⌘F |
| Calm mode: no animations in the window (fewer redraws, less energy) | ⌃⌘M |
| Delete the chat in front (asks first) | ⌃⌘⌫ |
| Close a chat | ⌘W twice (an empty chat closes at once) |

Delete is permanent: it removes the session file and its saved outputs, after asking twice.

## Fork links for imported chats

omp records the parent of a chat it forked. For chats it didn't fork (for example ones imported
from Claude Code with `omp --from-claude`, where worktree chats belong under the main chat), list
the links in `~/.omp/agent/chats-parents.json` on that machine: `{"<child id>": "<parent id>"}`.
