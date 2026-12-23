<p align="center"><img src="assets/icon.png" width="160" alt="Desk Critter"></p>

# Desk Critter

A small pixel critter that lives in the corner of your Windows desktop while
[Claude Code](https://claude.com/claude-code) works. You can switch to other windows
and still know what Claude is doing:

<p align="center"><img src="assets/demo.gif" width="360" alt="Desk Critter greeting you, reading, searching and editing, asking to run a command, then celebrating when Claude is done"></p>

- **It acts out the work.** It types at a terminal when Claude runs a command, reads a
  page when Claude reads a file, scribbles when Claude edits, and holds a magnifier,
  a globe or a thinking cloud for searches, web lookups and thinking.
- **It pops up when Claude needs you.** For a permission prompt or a question, it hops,
  plays a short chime and shows the choices as buttons. Click one and Claude carries on.
  You don't need to switch back.
- **It tells you when Claude is done.** You get a little fanfare, an "All done!" bubble
  and a button that brings the chat's window forward. Tested with VS Code and the
  Claude desktop app; it also tries Cursor, Windsurf and terminal windows.
- **It tells you which chat it means.** Each bubble names the chat and its project folder.

> Desk Critter is an unofficial community add-on. It is not made by, affiliated with or
> endorsed by Anthropic.

## Requirements

- Windows 10 or 11. Desk Critter uses Windows PowerShell 5.1 and WPF, which come
  with Windows. Nothing else needs installing.
- A recent Claude Code (tested with 2.1.353), in VS Code, the Claude desktop app or a terminal.

## Install

In Claude Code, run:

```
/plugin marketplace add ankit11verma/desk-critter
/plugin install desk-critter@desk-critter
```

The critter appears the next time you start a chat or send a message.

### About the warnings during install

Claude Code shows two warnings when you install Desk Critter:

- **"A hook reads every prompt you send"**: this is how the critter knows a new
  message has started, so it can start its thinking animation. It doesn't keep or
  send your prompts anywhere.
- **"A hook may approve or rewrite every tool call before you're asked"**: this is
  how your clicks in the bubble reach Claude. The critter only approves or denies
  something when you click **Allow**, **Deny** or an answer. Otherwise it passes the
  call through unchanged and Claude Code behaves as usual.

Everything stays on your computer (see [Privacy](#privacy)). The full script is in
[`plugins/desk-critter/scripts`](plugins/desk-critter/scripts) if you want to check.

## Using it

<p align="center"><img src="assets/overview.png" alt="Four moments: the critter scribbling while Claude edits, asking 'Can I run a command?' with Allow and Deny buttons, asking which theme should be the default with answer buttons, and celebrating 'All done!'"></p>

| You see | It means |
|---|---|
| Critter typing, reading or scribbling | Claude is working |
| Critter hopping with a "!" and buttons | Claude wants permission. Click **Allow** or **Deny** |
| Critter hopping with a "?" and buttons | Claude asked you a question. Click an answer |
| Sparkles and "All done!" | Claude finished. Click **Open …** to jump back |
| Closed eyes and z's | Nothing has happened for a couple of minutes |

On every question there is also an **Answer in …** button. It hands the prompt back
to the normal Claude Code screen and brings that window forward.

**Drag** the critter to move it. **Right-click** it for these options:

- **Sounds**: turn the chimes on or off.
- **Start with Windows**: have the critter waiting as soon as you log in.
- **Hide until Claude needs me**: tuck it away; it comes back for the next prompt.
- **Close**: it comes back with your next message.

## Privacy

Everything stays on your computer.

- Claude Code's hooks send their events to the critter over `127.0.0.1` (port 47777).
  The critter listens only on this loopback address. Nothing is sent over the network.
- To show a chat's name, the critter reads that chat's title from the transcript file
  that Claude Code already keeps on your disk.
- To bring the right window forward, it checks which app (VS Code, the Claude app,
  a terminal) started the chat.
- It saves only your settings and an error log, in `%APPDATA%\desk-critter`.

## Good to know

- **One critter for all chats.** If several chats need you at once, their prompts
  queue up and the critter shows them one after another.
- **It's optional at every step.** If the critter is closed or not running, Claude Code
  carries on and asks in its own window as usual. It may show a small hook error notice
  while the critter is away.
- **Port conflict.** If another program already uses port 47777, the critter won't
  start. Look in `%APPDATA%\desk-critter\desk-critter.log` if something seems off.

## Uninstall

```
/plugin uninstall desk-critter@desk-critter
```

If you turned on **Start with Windows**, turn it off from the right-click menu first,
or delete `Desk Critter.lnk` from your Startup folder (`shell:startup`).

## Updating

To get the latest version, run these in a terminal (or use the `/plugin` menu in
Claude Code):

```
claude plugin marketplace update desk-critter
claude plugin update desk-critter@desk-critter
```

The new version runs the next time the critter starts.

## For maintainers: releasing

Claude Code only updates installed copies when the version number changes. After
committing your changes, run:

```
powershell -File tools\release.ps1 1.1.0 -Push
```

This sets the version in both manifests, commits, tags `v1.1.0` and pushes. Add
`-DryRun` to preview the changes first.

## License

[MIT](LICENSE)
