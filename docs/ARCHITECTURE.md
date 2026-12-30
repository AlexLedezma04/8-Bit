# Architecture

```
src/
  main.zig        wires platform + editor + ui
  platform/       OS/SDL boundary: window, renderer, input, clipboard, dialog, pty
                  SDL-free: event (input types), mailbox, fs, png
  core/           text model: buffer, cursor, edit, undo, newline, search, utf8
  syntax/         highlighting engine; language data lives in assets/grammars
  git/            VCS integration via the git CLI
  terminal/       VT parser + screen grid; pty comes from platform/
  editor/         app state: files, panes and tabs, commands, keymap, view,
                  decoration, config, what is shared by every editor
  ui/
    canvas.zig    what the UI draws on; the renderer implements it
    panel.zig     the interface every panel follows
    projects.zig  the open projects: tabs, switching, quitting, state.zon
    workbench.zig one project's window: places panels, routes input, focus
    theme.zig     the color struct; theme files live in assets/themes
    layout.zig    where the parts of the window are; all sizes come from the cell
    widgets/      reusable controls (list, tabs, prompt, menu, scrollbar, minimap)
    panels/       one view per feature (editor_view, welcome, file_tree, git, terminal, status_bar)
  font/           the built-in fonts (stb_truetype), system ones, the glyph cache
assets/           built-in data files, deflated into the exe (build.zig lists them)
  settings.zon    default settings
  keymap.zon      user key bindings (empty: the defaults are in keymap.zig)
  state.zon       what the app remembers between runs (written by the app)
  themes/         theme data files
  fonts/          JetBrains Mono and Inter, without hinting; Inter cut to Latin (OFL)
  icons/          the app logos, for dark and light backgrounds
  grammars/       one grammar file per language (docs/GRAMMARS.md)
tests/            integration tests (unit tests stay next to the code)
tools/            small build helpers (size_check: `zig build size`,
                  pack: deflates the files of assets/ into the exe)
third_party/      vendored C dependencies (SDL3, stb_truetype)
```

## Building

- `zig build` makes a debug exe in `zig-out/bin`: safety checks and full
  debug info, so about 40 MB. `zig build run` runs it.
- `zig build --release` makes the release exe, optimized for size
  (ReleaseSmall, stripped): about 1.2 MB.
- `zig build size` builds the Linux and Windows release exes, or on a Mac
  the Mac's, and fails if one is over 2 MiB.
- macOS builds need a Mac with Xcode's command line tools, for the SDK.

## Dependency rules

- `platform/` is the only place that touches SDL or OS-specific APIs.
  `event.zig`, `mailbox.zig` and `fs.zig` there are SDL-free and tested.
- `core/`, `syntax/`, `git/`, `terminal/` are SDL-free and unit-testable.
  They may depend on `core/`, never on `editor/` or `ui/`.
- `editor/` owns state and depends on the feature modules. It never calls
  SDL: what only the platform can do (clipboard, dialogs, quit) is returned
  as a `Request`, and `main.zig` carries it out.
- `ui/` renders `editor/` state on a `Canvas` (`ui/canvas.zig`), which
  `platform/renderer.zig` implements. So `ui/` has no SDL and is tested.

## Text model (`core/`)

- `buffer.zig` stores the text as a **gap buffer**: one array with an empty
  gap at the edit position, so typing is cheap. It is the simplest structure
  that is fast for normal editing. Move to a piece table only if the gap
  buffer is measured to be too slow.
- The buffer keeps the start of every line and updates it on each edit.
  Only `\n` ends a line, so LF and CRLF files both work.
- `edit.zig` has `Document`: a buffer, one cursor and the undo history. Every
  text change goes through `Document.apply`, which returns the changed range.
- `undo.zig` only stores changes; `Document` replays them through `apply`.
- One character is one codepoint and one cell. A bad byte is one character.

## Drawing text

- Two fonts, embedded from `assets/fonts`: JetBrains Mono for code (editor,
  gutter, terminal, prompt input) and Inter for the UI. `font/truetype.zig`
  reads them with stb_truetype (C, so the test build links libc too).
- `font/fonts.zig` sizes them like IntelliJ's 13 pixel fonts: at zoom 1 a
  code character is 8 pixels wide and a row 16 high. Code text keeps to that
  cell grid; UI text moves by each character's advance. `fonts.Pen` places
  the characters of a line and `fonts.width` measures one, so the UI can
  lay out labels (`Metrics.labelWidth`) without SDL.
- `Pen` also says where a glyph comes from. In order: the system's color
  emoji font (`font/emoji.zig`), `font/shapes.zig`, the built-in font, a
  system font (`font/fallback.zig`), a symbol that looks alike, the box.
- `font/shapes.zig` computes the characters that fill their cell: box lines,
  blocks, braille, mosaics and the separators of prompts. A font draws them
  for a row height of its own, so they would not meet.
- `font/cache.zig` draws each glyph when it is first shown into a slot of
  one picture, which `platform/renderer.zig` keeps as a texture. A new zoom
  or a full picture starts it again, so text is drawn at its own size and
  stays sharp. `Canvas.drawText` draws code, `Canvas.drawLabel` the UI font.
- The logos (`assets/icons`) are read by `platform/png.zig`. The window
  icon is the plain logo; the welcome screen draws the logo with the name,
  in its own colors: the dark mode one on a dark theme background, else
  the light mode one. The renderer shrinks it to the size drawn
  (`Image.shrink`), once per size, so it stays smooth.
- Color values live only in theme files; `ui/theme.zig` defines the struct.
- The main loop sleeps until an event comes, handles all waiting events, and
  draws one frame only if something changed. Moving the mouse redraws for
  hover colors (`Look.mouse`).

## The editor (`editor/`, `ui/`, `main.zig`)

- **Input.** `platform/input.zig` turns SDL events into the plain events of
  `platform/event.zig`, and `main.zig` hands them to `ui/projects.zig`,
  which hands them to the `ui/workbench.zig` of the project on screen. A key
  goes to the open menu or prompt, else to the focused panel, else it
  is looked up in the `editor/keymap.zig` table and becomes a `Command`.
  Typed text goes to the focused panel too. A key with no name of its own
  (ñ, é) comes as `Key.other`, so its text is never taken for the last key's.
- **Panels.** The sidebar (file tree, git), the editor area and the bottom
  panel (the terminal) follow `ui/panel.zig`: `draw(rect)` and `handle(event)`.
  One area has focus; a click gives focus. The workbench draws and routes
  without knowing what a panel is. The sidebar is shown whenever a folder
  is open; dock tabs share the bar's width. A pane always has a tab: with
  nothing open it holds a hidden blank `placeholder` file, which the next
  file opened replaces. While only that is open (`Editor.empty`) the editor
  area shows what to do next, and the recent folders when no folder is
  open either.
- **Scrolling.** The workbench turns wheel steps into whole rows, adding up
  the parts of a step that smooth wheels and touchpads send. On X11, SDL
  reads those from XInput 2.1 scroll valuators (`..._SUPPORTS_SCROLLINFO` in
  SDL's Linux build config). Files and lists show `ui/widgets/scrollbar.zig`
  when they do not fit: lines at the right, and below the text the columns
  of the widest line on screen, unless lines wrap.
- **Minimap.** Left of a file's scrollbar, `ui/widgets/minimap.zig` draws
  the whole file: a bar per word, two pixels a line, fewer when it does not
  fit (lines are skipped, changes never). Its left edge has the changes
  (`File.changes`) and the part on screen is shaded; a press or a drag
  centers the line under the mouse.
- **Resizing.** The sidebar's edge and the terminal's top edge can be
  dragged. Each grip reaches 2 pixels into its dock and 6 out of it, so the
  scrollbars beside it stay free; `Workbench.edgeCursor` gives the resize
  cursor that `main.zig` shows over it.
- **Menus.** A panel opens the one `ui/widgets/menu.zig` on a right click with
  its items and itself as the target; the workbench gives the menu every
  input event while it is open and the target gets the chosen index.
- **Projects.** `ui/projects.zig` keeps a list of projects: a folder with an
  `Editor`, a `Workbench` and a mailbox of its own, so nothing of one can
  reach another. One is on screen; the terminals of the others go on, and
  each project gets its turn when background results are taken. Two or more
  show a row of tabs, and the workbench gets the rest of the window as its
  `area`. A folder is opened by its real path and only once. Every project
  has a folder, unless it is the only one: then it is the welcome screen.
  What an editor cannot do alone it returns as `Request.project`: open a
  folder, show the next project, or go, once its files were asked about.
- **Quitting and closing.** `Editor.askUnsaved` asks about each file with
  unsaved changes, then gives back that the project can go. Quitting does
  this for one project after the other and keeps no list of its own, so a
  Cancel leaves nothing behind. Showing another project while a Save As
  dialog is open drops the quit. A dialog's result has the id of the project
  that asked, which may be hidden or closed by then.
- **Between runs.** `state.zon` has the open folders, the one on screen, the
  recent folders and the sidebar view. It is written when `state_changed` is
  set, and `Projects.start` opens the folders again when no path is given.
- **Files, panes and tabs.** `Editor.files` holds the open files
  (`editor/file.zig`: document, path, time on disk). The editor area is a
  tree of splits (`editor/panes.zig`) whose leaves are panes of tabs. A tab
  is one view of a file with its own cursor and scroll. The active tab uses
  the document's cursor; the other tabs register theirs with
  `Document.follow`, and `apply` moves them on every change.
- **Preview tabs.** `Editor.open` marks a file as a `preview`; the next file
  opened in the pane takes its tab, unless it has unsaved changes. Saving
  keeps it. Diff views, the commit message and new files never replace one.
- **Changes on disk.** When the window gets focus, `Editor.checkDisk` reloads
  files that changed, or asks first when they have unsaved changes.
- **Commands.** `editor/commands.zig` lists every action and runs it with
  `run(editor, command)`. Keys, mouse and dialogs all end up there. A new
  action is one enum value and one case; its tag name is its text name.
- **View.** `editor/view.zig` knows what is on screen: scroll position, line
  wrap, which text position is under a cell. It works in cells and only
  measures lines near the screen, so file size does not matter.
  `ui/panels/editor_view.zig` only draws what the view says is visible.
- **Decorations.** The current line, selection, search matches, git markers,
  diff lines and blame are entries in `Tab.decorations` (`editor/decoration.zig`).
  Features add entries; only the editor view draws them.
- **Background work.** A thread hands a result to the main loop with
  `Mailbox.post` (`platform/mailbox.zig`), which wakes the event wait. The
  main thread takes the item and `Editor.receive` frees it. Dialogs, git
  and terminals use it.
- **Prompts.** A command that needs typed text returns `Request.prompt`;
  the workbench opens the prompt and sends the text back to the editor.
- **Files.** `platform/fs.zig` reads whole files and saves through a
  temporary file and a rename. The buffer keeps the bytes as they are, so
  line endings and the final newline survive a save.
- **Questions.** The flag for unsaved changes comes from the undo history
  (`History.isModified`). Quit and closing a tab ask Save / Don't save /
  Cancel with an `ask` request; the answer comes back to `Editor.answer`.
- **Messages.** What goes wrong is reported through `Editor.notify`; what
  works is not. The status bar shows the last message in place of the git
  branch for 10 seconds, or until a save or a git command works. It also
  shows the language and the terminal button.
- **Sizes.** `ui/layout.zig` derives every size from the cell size, 8x16
  pixels times the zoom (1x to 4x): tab bars are 2.5 rows, list rows, menu
  items and the status bar 1.5 rows.

## Search

- `core/search.zig` is the one matcher: plain text, match case, whole word.
  It reads the two halves of the gap buffer, so nothing is copied.
- `editor/find.zig` keeps the needle, the options and the matches of the
  active file. While the find or replace prompt is open, the matches are
  found again after every change and drawn as decorations.

## Syntax (`syntax/`)

- `grammar.zig` is the shape of a grammar file (see `docs/GRAMMARS.md`) and
  the rule set made from it, with a sorted word list for keyword lookup.
- `syntax.zig` turns a line into styled spans. Each line has a two-byte
  start state: normal, in a block comment or multiline string, plus the
  state of a language inside that string (SQL in PHP, `<script>`), one deep.
  A `Highlighter` per file finds states only down to the lines asked for;
  `Document.apply` notes the first changed line and the states from there
  are found again when needed. It also finds matching brackets, skipping
  strings and comments.
- `language.zig` picks a grammar by file name, extension, then shebang.
  Grammars that share an extension (`.m`, `.pl`, `.v`, `.fs`) are told
  apart by hints found in the first 1 KB of the file.
- Grammars load with the settings into the config arena. `tools/pack.zig`
  packs every file of `assets/grammars/` at build time; `assets.get`
  unpacks the built-in files on first use.
- The editor view draws each run of one style in its theme color.

## Git (`git/`, `editor/git.zig`, `editor/tracking.zig`)

- `git/repo.zig` finds the repository (walks up to `.git`, stopping at
  `GIT_CEILING_DIRECTORIES` like git) and runs the git CLI. Every git feature goes through `repo.run`. The program comes from the
  `git` setting; when it is missing, git features hide and one message says why.
- `git/status.zig`, `git/log.zig` know the commands and read their output:
  `status --porcelain=v1 -z`, `log`, `branch`, `blame --porcelain`.
- The panel's Changes page has three sections: New, Edited and Deleted. A
  file is in one of them, by how it differs from HEAD (`Entry.kind`); a
  renamed file is a deleted and a new one. A check marks what is staged.
- `git/diff.zig` is the one line diff (Myers, at most 1000 edits, else one
  hunk) and the unified diff made from it. Gutter markers and diff views use it.
- `editor/git.zig` runs each git command as a `Job` on a thread of its own;
  the job comes back through the mailbox to `Git.receive`. It keeps the
  status, the history (200 commits a page) and the branches. Each status also
  reads the hash of HEAD, so a commit made in a terminal is noticed too.
- `editor/tracking.zig` is what git knows about one open file: its text at
  HEAD (fetched once), the gutter markers, and blame. `Editor.tick` asks for
  what is missing and makes markers again once the text has rested for
  300 ms. Files over 50,000 lines get no markers. It keeps the hunks the
  markers come from: a click in the gutter of a changed line opens Previous
  Change, Next Change, Show Diff and Revert, which puts the HEAD lines back
  (`Tracking.revert`, Ctrl+Alt+Z) while the markers are of the current text.
  Show Diff (Ctrl+Alt+D) is `Tab.peek`: the HEAD lines drawn over the rows
  under the change, its new lines in green, until the next command, click
  or edit.
- A diff view and the commit message are files with a `role`: a diff view is
  read-only (`Document.read_only`) with its lines as `File.marks`; the commit
  message is committed with Ctrl+Enter and is never "modified".
- A file with changes, from the git panel or Alt+D, is compared in its own
  tab (`Tab.compare`): the left half of the text area draws the text at HEAD,
  its removed and changed lines red, from the old line beside the top line
  (`diff.oldLine`); the right half is the file, editable, its new lines
  green. Both follow the tracking hunks. Deleted files and commits
  are unified diff views, which cannot be edited.
- The sidebar has the file tree and the git panel; each dock switches its
  panels with the tabs widget. Outside a repository the Git tab is hidden.
- Every `Git.refresh` looks for the repository again, so one made, deleted
  or moved while the folder is open is noticed; a lost one also takes the
  gutter markers and blame of open files. `Editor.diskChanged` refreshes git
  and the file tree on focus, and 500 ms after terminal output rests, since
  a command there may have changed files or the repository.

## Terminal (`terminal/`, `platform/pty.zig`, `editor/terminals.zig`)

- `platform/pty.zig` starts the shell in a pseudo-terminal: `/dev/ptmx` and
  fork on Linux and macOS, ConPTY on Windows, one API picked at compile
  time. It needs no SDL, so tests run a real shell.
  A thread reads the output and hands it to a callback. The shell gets every
  signal back at its default, even ones the editor ignores.
- `terminal/vt.zig` is the parser, after the classic DEC state machine. Its
  state carries over between reads, so split UTF-8 and split sequences work.
  Strings other than OSC are read and dropped.
- `terminal/grid.zig` is the screen: cells, cursor, scroll region, alternate
  screen and the scrollback, a ring of lines without their blank ends.
  Resizing cuts or pads lines and never reflows.
- `terminal/keys.zig` turns keys into bytes; typed text comes from text events.
- `terminal/terminal.zig` has `Session`: it maps parser actions to the grid
  and answers status queries. A program that asks for the mouse gets
  mouse reports: the wheel and clicks (mode 1000), drags too (1002), all
  moves too (1003), as SGR with 1006. Without one, or scrolled back, a drag
  selects and the wheel scrolls; with Shift a drag always selects. `Session`
  gets the shell as a `Port` (write, resize), so its tests use a fake one.
  Of the OSC strings only 52 does something: its text comes back from
  `Terminals.receive` and becomes a `copy` request. It is output like any
  other, so only plain text is taken and the clipboard is never sent back.
- `editor/terminals.zig` owns the terminals. The pty thread posts output
  through the mailbox with the terminal's id; output of a closed one is dropped.
  The main loop takes output for 10 ms at most before it draws and reads keys
  again, and a program with too much of it waiting is slowed down.
  A new terminal is named with the smallest number no open one has; the +
  after the terminal tabs opens one.
- `ui/panels/terminal.zig` draws each run of one color with `drawText`. The
  16 colors come from the theme's `terminal` colors; 256 and true colors
  are computed. Keys go to the shell, except a few window commands. The
  terminal icon at the right of the status bar, Alt+T and Ctrl+` show or
  hide it.

## Config (`editor/config.zig`)

- **One loader.** `Loader.load(T, name, base)` reads `name.zon` from the
  user config folder (`platform/fs.zig` `configDir`), else the built-in file
  from `assets/`, and parses it with `std.zon` over `base`: fields the file
  leaves out keep their value. A bad file is reported with `notify` and its
  line, and `base` is kept. `builtin(T, name)` parses a built-in file, which
  must set every field. Feature modules get parsed values, never files.
- A type with `fromZon` is written as that function's argument, so a theme
  color is a hex number.
- **Shared.** `editor/shared.zig` has what is not about one folder: the
  settings, key bindings, grammars, zoom, recent folders, the clock and the
  environment. An editor points to it and keeps no copy. An editor that
  changes something of it sets `config_changed` or `state_changed`, and
  `Projects.settle` does the rest after each event, once for all projects.
- **Settings.** `Shared.reload` loads `settings.zon`, `keymap.zon` and the
  grammars into one arena; `Editor.applyConfig` applies them to the open
  files of every project, which point into it. It runs at start and whenever
  a file in the config folder is saved. `open_settings` opens the user's
  file, made from the built-in one the first time.
- **Themes.** `ui/theme.zig` `load` fills the chosen theme over the built-in
  dark theme. `next_theme` cycles built-in and user themes and writes the
  name into `settings.zon` with `setField`, which keeps the rest of the file.
  The UI loads the theme again when `Shared.version` changes.
- **Keys.** `keymap.zon` is a list of `.{ .key = "ctrl+shift+k", .command = "..." }`.
  `keymap.withUser` puts these before the defaults, so they win.

## Tests

- `zig build test` runs unit tests and the integration tests in `tests/`.
- Every SDL-free folder has a `root.zig` that imports all of its files.
  `src/tests.zig` imports only these roots. A new file only needs one line
  in its folder's `root.zig`; a new integration test needs one line in
  `tests/root.zig`.
- `platform/root.zig` imports only its SDL-free files.
- The test build has no SDL, so a test that reaches SDL code fails to build.
  Keep testable logic out of the SDL files of `platform/`.
- `tests/session.zig` drives the whole window with events and checks what
  is drawn with `canvas.Recorder`, in a real folder that is a git repository.
  Terminals in tests run `/bin/sh` (`cmd.exe` on Windows).