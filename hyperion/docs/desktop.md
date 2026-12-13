# Hyperion desktop capability — design

**Status:** **M1 built & proven — 2026-07-25.** Implements
[ADR-0008](adr/0008-desktop-shell-cl-native-webview.md) (CL-native, out-of-process OS
webview). `hyperion/desktop:run-app` + the native `hyperion-view/` + the visual Coalton
REPL example (`hyperion/examples/coalton-repl`, engine `cons/coalton-repl`) run end-to-end
in a native WebView2 window on Windows. Launcher build: `build.sh` (Linux/macOS) and
`build.ps1` (Windows — MSVC *or* mingw-w64, native PowerShell, no MSYS2 needed); both take
`--check`/`-Check`, a prerequisite doctor that names what is missing and how to install it.
**All three platforms verified** (Windows 11 / MSVC + mingw-w64, macOS / Apple clang, Ubuntu
26.04 / WebKitGTK 4.1). M2+ (dialogs, cons `desktop` scaffold, updater/installer) below.

**Distribution & self-update** — the pattern that makes a desktop app maintainable (the app
notices a build for its own OS, fetches, verifies, swaps, relaunches) is designed in
[`desktop-distribution-design.md`](desktop-distribution-design.md), decided in
[ADR-0010](adr/0010-desktop-distribution-and-self-update.md): native-runner CI matrix (SBCL
cannot cross-compile), a signed manifest per channel, Ed25519 over artifact *and* manifest,
per-user install locations, stage-and-swap per OS, and an HTMX-native update UI.

## What this is

The capability that turns a Hyperion web app into a **native desktop app** without Tauri
or Electron. A dumped SBCL image runs the Hyperion server **in-process** on 127.0.0.1 and
launches a tiny **out-of-process** native webview pointed at it. The webview is a pure
renderer; all interaction is HTMX-over-HTTP to the local server — which already has full
OS/filesystem access because *it is the native process*.

Desktop is **one UX surface among several** (web, desktop, CLI, native mobile, pure API)
over a single core — see [ADR-0009](adr/0009-api-first-multi-ux.md). So the embedded local
server is the **default, not a hardcode**: a desktop app can equally be a thin client over
a *remote* Hyperion backend (the GitHub-Desktop model) — see Backends below.

```
  ┌─────────────────────────── one dumped SBCL image ───────────────────────────┐
  │  bin/<app>                                                                   │
  │    ├─ Hyperion / server-uv        → serves HTMX on 127.0.0.1:<free port>     │
  │    └─ uiop:launch-program ─────────────────────────────────────────────┐    │
  └────────────────────────────────────────────────────────────────────────┼────┘
                                                                            │ argv: url title w h
                                                       ┌────────────────────▼─────────────────┐
                                                       │ hyperion-view  (own process,        │
                                                       │  own GUI main thread)                  │
                                                       │  WebView2 / WKWebView / WebKitGTK      │
                                                       │  ── HTMX/HTTP ──▶ 127.0.0.1:<port>     │
                                                       └────────────────────────────────────────┘
```

**Why out-of-process** (the crux, per ADR-0008): `webview_run()` must own the GUI main
thread and blocks; in-process it collides with SBCL's main thread and crashes macOS
AppKit calls into `ldb`. Because HTMX means we need **no in-process JS↔native bridge**,
the webview lives in its own process and the hazard disappears.

## System shape (DAG-respecting)

A new **aux ASDF system `hyperion/desktop`** (same pattern as `hyperion/session-db`) so
Hyperion **core stays webview-free** — only apps that want desktop pull the FFI.

- `hyperion/desktop` — depends on `hyperion` + `usocket` + `uiop`. Public API: `run-app`
  + lifecycle. (No CFFI yet — the launcher is a subprocess, not in-image FFI.)
- Native open, save-as and folder dialogs are part of `hyperion/desktop`
  (`src/desktop-dialogs.lisp`, #986). hyperion-view shows them, owned by its window; there is no
  CFFI in the image. See "Native file dialogs (#986)" below. Windows and macOS have them; Linux
  answers `{error: "unavailable"}` until hyperion-view gains its backend.
- Distribution (the auto-updater) is **cons's**, not here — see Open decisions.

## The core API

```lisp
(hyperion/desktop:run-app app
  &key (title "App") (width 1200) (height 800)
       (backend :embedded)                   ; :embedded | (:remote url) | (:hybrid url)
       (port :auto)                          ; :auto → pick a free port; or an integer
       (server (hyperion/server:default-server))
       (shell :webview)                      ; :webview (native) | :browser (dev convenience)
       (request-guard :same-origin)          ; :same-origin | :none -- the CSRF defence (#293)
       (launcher (default-launcher))         ; path to the hyperion-view binary
       on-ready on-close)
```

**CSRF defence (#293).** A desktop app usually has no session, so `hyperion/csrf:wrap-csrf`,
which compares a token held in the session, cannot protect it. Without a defence, any web page
the user visits in a browser could post to the app's local routes. `run-app` therefore puts
`hyperion/csrf:wrap-same-origin` in front of an `:embedded` or `:hybrid` app by default,
once it knows the port:

- A request whose `Host` header is not `127.0.0.1:<port>` is refused, whatever its method.
  This refuses a DNS-rebinding page, which the browser treats as same-origin.
- An unsafe request (anything but GET, HEAD, OPTIONS, TRACE) must carry
  `Sec-Fetch-Site: same-origin` or `none`. A webview that does not send `Sec-Fetch-Site` must
  send `Origin: http://127.0.0.1:<port>` instead.

The app's own pages, forms and HTMX requests pass without any change to the app. A refusal
is a 403 that names the reason, and is logged. `:request-guard :none` installs nothing and
logs a warning; use it only for an app that does its own checking. `(:remote url)` runs no
local server, so the keyword does not apply there.

**Backends — the escape hatch (ADR-0009).** The webview needs a URL; where the server
lives is a mode, not a hardcode:
- **`:embedded`** (default) — start Hyperion in-process on a free port on 127.0.0.1 (steps
  1–3 below); the one-off, offline-capable app.
- **`(:remote url)`** — no local server; point the webview straight at a **remote**
  Hyperion backend (`app` may be `nil`). This is GitHub-Desktop-over-github.com.
- **`(:hybrid url)`** — a local server for local/native features *and* calls out to the
  remote data API. `app` is the local surface; `url` the remote contract.
For `:remote`, the lifecycle skips port/readiness/stop and just launches the shell at `url`.

**Lifecycle** (grounded in the real `hyperion/server:start`, which takes a fixed port on
a background thread and returns a handler — it does not report a bound ephemeral port, so
we choose the port ourselves):

1. Resolve the port: `:auto` → bind a `usocket` listener to port 0, read the assigned
   port, close it, use that number. (Small TOCTOU window; acceptable for a local app.)
2. `handler ← (hyperion/server:start app :port p :host "127.0.0.1" …)` — background thread.
3. **Readiness poll**: `GET http://127.0.0.1:p/` until 200, bounded by a timeout — closes
   the launch race (don't point the webview at a not-yet-listening server).
4. `(when on-ready (funcall on-ready url))`.
5. Launch the shell:
   - `:webview` → `(uiop:launch-program (list launcher url title (princ-to-string width)
     (princ-to-string height)))` — the native window; owns its own main thread/process.
   - `:browser` → open `url` in the default browser (dev/hot-reload convenience).
6. `(uiop:wait-process proc)` — blocks until the window closes.
7. `(when on-close (funcall on-close))`; `(hyperion/server:stop handler)`; return.

A clean quit from inside the app (a menu "Quit") is a `POST /quit` that closes the
webview (or signals the launcher); the same teardown runs.

## The native launcher (built first — M1 decision)

A ~20-line C program linking the `webview/webview` single-header lib (MIT), which wraps
WebView2 (Windows) / WKWebView (macOS) / WebKitGTK (Linux). ~200 KB per OS.

```c
/* hyperion-view.c   argv: url [title] [width] [height] */
#include "webview.h"
#include <stdlib.h>
int main(int argc, char **argv) {
  webview_t w = webview_create(0, NULL);
  webview_set_title(w, argc > 2 ? argv[2] : "App");
  webview_set_size(w, argc > 3 ? atoi(argv[3]) : 1200,
                      argc > 4 ? atoi(argv[4]) : 800, WEBVIEW_HINT_NONE);
  webview_navigate(w, argc > 1 ? argv[1] : "http://127.0.0.1:8080/");
  webview_run(w);            /* owns this process's main thread; returns on window close */
  webview_destroy(w);
  return 0;
}
```

Built once per OS in CI and bundled beside `bin/<app>`; `default-launcher` resolves it
relative to the app binary. On Windows it needs the Edge **WebView2 runtime** (present on
Win11; bootstrap it in the installer for Win10). `:browser` remains available so the REPL
UI can be developed with Hyperion's hot-reload loop before/while the launcher exists — but
per the M1 decision the native window is stood up **first**, not last.

## Native features (thin, HTML-first — mostly M2+)

| Feature | How |
|---|---|
| File open/save/folder | hyperion-view shows the OS dialog, owned by the window, when the page calls `window.hyperionDialog`; the page posts the path to the app's route (#986, below). Windows now; macOS and Linux answer "unavailable" until their changes land. |
| Menus, clipboard, notifications, drag-drop | **In the page** (HTMX / `navigator.clipboard` / `Notification`) — no FFI. |
| System tray, macOS menu bar | Genuinely native per-OS; deferred until an app needs them. |

## cons `desktop` scaffold target (the Tauri app playbook, in CL — M3)

`cons init myapp --template desktop` (a `desktop` target kind, [cons-vision §10](../../cons/docs/cons-vision.md))
emits the shippable skeleton:

- the Hyperion app + a `run-app` main; the **VSCode-style shell as Hyperion generic
  components** (Navigation / Properties / Main / AI-Assistant panels — ties to roadmap §1);
- a **`~/.myapp` schema-versioned config** module (the Tauri app's `config.rs` load→detect→migrate→
  restamp ported to CL; `cons/env` already closes the env loop);
- `hyperion-view/` (the C above + per-OS build recipe);
- `update/` (Ed25519 + `latest.json` publish script) and `installer/` (NSIS/WiX/create-dmg
  + `release.yml`).

## Distribution (M4)

Mirror the Tauri app's proven pipeline in CL: signed artifacts on S3 (`updates/latest.json` +
a permanent `download/<App>-Setup.exe`), tag-driven CI. The updater: fetch `latest.json`
→ compare version → download the signed artifact → **verify Ed25519 (Ironclad)** → atomic
swap (with the Windows locked-exe rename/`MoveFileEx` dance) → relaunch. Installers via
WiX/NSIS/`create-dmg`/`linuxdeploy` from CI — none require Tauri/Electron.

**The window icon travels with the bundle (#74).** An app names its window icon by a path in
its source tree (`run-app :icon`), and in a dumped image that is the build machine's path, so on
anyone else's machine the window had hyperion-view's default icon and nothing said why. Build
with `scripts/build-desktop-app.lisp --window-icon <file>`, giving the format the platform reads
(`.ico` on Windows, `.png` on Linux and macOS). The file is copied into the bundle as
`window-icon.<type>`, and `run-app` passes that copy to hyperion-view before the caller's path
(`hyperion/desktop:bundled-window-icon`). This is separate from `--icon`, which sets only the
`.exe`'s own icon in Explorer, and from `build-dmg.sh --icon`, which sets the `.app`'s icon in
Finder.

**A missing launcher stops the build (#956).** For an app that loads `hyperion/desktop`,
`scripts/build-desktop-app.lisp` copies `hyperion/hyperion-view/hyperion-view(.exe)` into the
bundle, and stops with exit code 3 when it has not been built, naming the command that builds it.
On macOS it does the same for a library the SBCL runtime links against that is not on the build
machine. Pass `--allow-missing-natives` to build without them on purpose: the build warns, goes on,
and its summary line names what is missing.

**Where the window opens (#485).** hyperion-view opens the window centred in the work area of
its monitor, shrunk to fit when the requested size is larger. On macOS the work area is the
screen's visible frame, which leaves out the menu bar and the Dock, and the requested size
includes the title bar. On Linux the work area is the one GDK reports for the monitor, which
leaves out panels and docks. Under a Wayland session the window is shrunk to fit, but the
compositor decides where it goes, because Wayland does not let an application position its own
window. On X11, including an X11 app under XWayland, the window is centred as on the other two.
On Windows, `run-app
:placement-file PATH` also keeps the window's last position, size and maximised state in PATH,
one line written by hyperion-view when a move or resize made by dragging ends, when the window
is maximised or restored, and when it is closed. It opens the window there next time if that
rectangle still lies inside a monitor's work area, allowing for the window's invisible resize
borders, so that a window snapped to half the screen reopens where it was. A monitor that was
unplugged or rearranged, or a file that is not that line, is not an error: the window opens
centred. A move made without dragging and without a change of size, such as Win+Shift+Arrow
between two monitors at the same scaling, is saved only at the next of those events.

When the saved rectangle is on a monitor with a different scaling from the one the window opens
on, hyperion-view does two more things. It converts the invisible borders, which it measures on
the window as created, to that monitor's frame width before checking the fit. And it sets the
rectangle a second time after Windows has rescaled the window, so the window keeps its saved
size. Neither has been measured on two monitors, because CI has one. Put the file in the app's
data directory.

On macOS, `:placement-file PATH` keeps the same line, with the frame in Cocoa points and in
macOS's global screen coordinates (left, bottom, right, top), and a zoomed window records the
frame it had before it was zoomed. hyperion-view rewrites the file after each move, when a
resize made by dragging ends, when the window is zoomed or unzoomed, and when it is closed. It
does not write while the window is minimised or full screen. When the window opens, the saved
frame is moved into the screen whose visible frame it overlaps most: it is shrunk to that
visible frame if it is larger, then moved the shortest distance that puts it inside. So a
window saved partly behind the Dock, or on a display that has since become smaller, opens
whole on that display. A frame that overlaps no screen, for example one saved on a display that
is no longer connected, or a file that is not that line, opens the window centred as above. A
window saved zoomed opens zoomed. Unlike Windows, macOS moves a saved frame into a screen rather
than opening the window centred when it does not fit; whether Windows should do the same is
#926. `hyperion-view --restore-placement PATH X0 Y0 X1 Y1 ...` prints the frame a window would
open at for a given list of visible frames, without opening a window.

On Linux, `:placement-file PATH` keeps the same line, with the window's position and client
size in GDK's logical pixels, y downwards, and a maximised window records the rectangle it had
before it was maximised. hyperion-view rewrites the file when a move or resize has stopped for
300 ms, when the window is maximised or unmaximised, and when it is closed, and not while it is
minimised or full screen. When the window opens, the saved rectangle is moved into the monitor
whose work area it overlaps most, as on macOS. A rectangle that overlaps no monitor, or a file
that is not that line, opens the window centred. A window saved maximised opens maximised.
Under Wayland, only the size and the maximised state are restored. The compositor chooses the
position. The position saved under Wayland is whatever GTK reports there, which is not a
place on the screen (under WSLg it was 26 23, the width of the window's shadow). `hyperion-view
--report-placement WIDTH HEIGHT` names the backend it ran on (`x11` or `wayland`) and says
whether the position was applied. The CI tests use Xvfb, which has no window manager, so they
cannot check maximising. The maximise behaviour was checked by hand under WSLg, on both
backends; the runs are on #485.

**What the bundle holds, by platform (#98).** On Linux the app is one dumped executable,
`<name>`. On macOS and Windows it is three files, because an operating system's code signature
cannot cover a dumped image, whose Lisp core sits where the signature goes:

| Platform | Files | The one that is started |
|---|---|---|
| Linux | `<name>` | `<name>` |
| macOS | `<name>`, `sbcl`, `sbcl.core` in `Contents/MacOS` | `<name>`, a launcher (`scripts/macos-launcher.c`) |
| Windows | `<name>.exe`, `sbcl-runtime.exe`, `sbcl.core` | `<name>.exe`, a launcher (`scripts/windows-launcher.c`) |

The launcher starts the runtime with the heap the build used and passes the app's own
arguments on unchanged. Without it, the runtime would use its default heap and take an
argument such as `--help` for itself. So building a desktop app needs a C compiler on macOS
(`cc`, from the Xcode Command Line Tools) and on Windows (MSVC's `cl.exe`, from the Build Tools
with the C++ workload). `--icon` goes into both `<name>.exe` and `sbcl-runtime.exe`. The
runtime is not named `sbcl.exe`, so that `hyperion/update` can tell an installed app from an
SBCL installation.

**On Windows the launcher checks the core before it starts it (#98).** `<name>.exe` is compiled
with the SHA-256 of the `sbcl.core` built beside it, and it refuses to start a core whose hash
differs: it exits with code 126 and says that the file is not the one the app was built with,
on standard error or, when started without a console, in a message box. This is what makes a
per-user install safe to sign. The install directory can be written by anything running as the
user, and Authenticode covers the executables but not the core, so without the check a replaced
core would run under the app's signature. Because the hash is known only after the core is
dumped, and the dump ends the process that does it, the Windows build runs the dump in a child
process and compiles the launcher after it. Anything that rewrites `sbcl.core` after the build,
for example to patch it, must rebuild the launcher too.

**An update installs the whole new version or none of it (#98, step 3).** Both Windows
installers extract to `<install>.new`, run the staged launcher with
`OURANOS_LAUNCHER_CHECK_ONLY=1` set, which makes the core check and exits 0 or 126 without
starting the app, and then swap the directories by renaming them, keeping the old version as
`<install>.old`. The launcher deletes `<install>.old` after it has started the runtime. An
update that stops part-way leaves the old version whole, and the next one finishes or undoes
the swap first. The steps, and why the rename can fail, are in
[`desktop-distribution-design.md`](desktop-distribution-design.md) §7.

**Honest cost (from ADR-0008):** this glue — updater self-replace, installers, native
FFIs, CI matrix — is the ~90%; the webview is the easy ~10%. **OS code-signing +
notarization** is an unavoidable tax, identical for Tauri/Electron.

## Native file dialogs (#986)

`run-app` starts hyperion-view with `--dialogs` unless it is given `:dialogs nil`. The view then
defines `window.hyperionDialog(request)` in the app's page. REQUEST is
`{kind, title, folder, name, filters}`:

- `kind` is `"open"`, `"open-many"`, `"save"` or `"folder"`.
- `title` is the dialog's title, at most 200 bytes. On macOS it is shown as the panel's message,
  the line of text at its top, because a sheet has no title bar.
- `folder` is the folder it opens in. Without it, Windows uses the folder last used for that kind
  of dialog by this app, and the first time, Documents; macOS uses the folder the panel was last in.
  Which folders are accepted depends on the operating system, and anything else is refused:
  - On Windows, a local drive path: a letter, a colon, then `\` or `/` (`C:\Users`, `c:/data`).
    Windows opens the folder as a shell parsing name, so `\\host\share`, `file://host/share` and
    `\??\UNC\host\share` all reach a network share, and opening one makes Windows send the
    user's credentials to that host.
  - On macOS (#1423), an absolute path with no empty, `.` or `..` component, which is not under
    `/net` or `/Network` (or `/System/Volumes/Data/net` or `/System/Volumes/Data/Network`, the same
    directories). Under those, a path names the server the automounter mounts when the path is
    looked up, which sends the user's credentials to it. Other automounted directories, such as
    `/home`, mount only servers an administrator configured. APFS compares names after Unicode case
    folding, which turns some other characters into ASCII letters (a KELVIN SIGN is `k`, the
    ligature `ﬆ` is `st`), so the names the rule checks, the first component and the ones after
    `/System/Volumes/Data`, are compared without case when they are ASCII and refused when they are
    not. Every directory at those places has an ASCII name, and a folder such as `/Users/José` is
    accepted.
    Before the panel opens, hyperion-view follows any symbolic links in the folder one at a time
    and checks each step with the same rule before looking it up, so a link into `/net` is refused
    too. A folder that is refused there, does not exist or is not a directory leaves the panel
    where it last was, rather than failing the call.
- `name` is the file name a save dialog suggests, with no `/` or `\`.
- `filters` is a list of `[label, "*.ext;*.ext"]`, at most 32; a folder dialog takes none. On
  Windows the user picks one from the dialog's list. macOS panels have no such list: an open panel
  accepts the files any filter accepts, or any file when a filter is `"*"`. A save panel uses the
  first filter's first extension. When that is the usual extension of its file type, such as
  `html`, the panel adds it to a name typed without one and lets the user type another. A panel
  restricted to a type always adds the type's usual extension, so for another spelling, such as
  `htm` or `jpg`, the panel is not restricted, and hyperion-view adds the extension to `name` when
  `name` has none.

The promise resolves to `{path}`, `{paths}` (open-many), `{cancelled: true}` or
`{error: reason}`. Build the request in Lisp with `dialog-request-json`, or the whole button with
`dialog-onclick`, which posts the choice to a route with htmx as the field `path` (or `paths`, a
JSON array):

```lisp
(:button :onclick (desktop:dialog-onclick "/import" :kind :open
                                          :filters '(("Databases" "*.accdb" "*.mdb")))
  "Open a database")
```

**The page receives the path.** These rules keep that path inside the app's own page:

- The function is defined only in the top-level frame, and only while that frame shows the origin
  of the URL the view was started with. An iframe, of any origin, and a page the window navigates
  to on another origin, have neither `hyperionDialog` nor the raw binding underneath it. A script
  that runs at the start of every document enforces this.
- Each launch makes a random token, and only the page's `hyperionDialog` holds it. hyperion-view
  refuses a call that does not carry it, so a script that reaches the binding another way cannot
  open a dialog.
- A call made outside a user action is refused with `{error: "no-user-action"}`, through
  `navigator.userActivation`. WebView2 and WebKit on macOS 13.3 and later have it. A WebKitGTK
  without it relies on the origin rule and the token alone.
- The answer goes only to the app's origin. Each call carries an id, and hyperion-view sends the
  answer with a script that does nothing unless the window still shows the app's origin, and then
  hands it to the function the guard keeps for that id. webview.h's own reply would run in whatever
  page is on top when the dialog closes, so a page on another origin, navigated to meanwhile, could
  receive the path; this binding does not use it.
- One dialog at a time: a second call while one is open gets `{error: "busy"}`. On Windows the
  dialog is started by a message posted to the window, and every answer is sent with
  `webview_eval`. webview.h's dispatch posts thread messages, which a modal loop discards, so a job
  or an answer sent that way could be lost and leave "busy" set. On macOS the panel is started from
  the binding, which runs on the main thread, and answered from its completion handler, also on
  the main thread.
- The origin is taken from the URL as written: a URL with a user name, or with its scheme's default
  port written out (`http://host:80/`), never matches `location.origin`, so its page gets no
  function. `run-app`'s own URL has neither.

An app that shows third-party content in its window should still pass `:dialogs nil`.

On Windows the dialog is `IFileOpenDialog` or `IFileSaveDialog`, shown from the window procedure
rather than inside WebView2's message handler. On macOS (#1423) it is `NSOpenPanel` (open,
open-many, folder) or `NSSavePanel` (save), shown as a sheet on the window with
`beginSheetModalForWindow:completionHandler:`. Linux answers `{error: "unavailable"}` after the
same checks, and `dialogs-available-p` is NIL there, so the page should show a field for a pasted
path instead. Its dialog comes in a separate change.

For tests, `HYPERION_VIEW_FAKE_DIALOG=1` makes every call answer `{path: "fake-path"}` three
seconds later, from a window timer on Windows and the main queue on macOS, with no dialog shown and
no user-action check; hyperion-view says so on stderr. It is honoured only when `GITHUB_ACTIONS` is set too, so a stray variable on a
user's machine cannot put a shipped app into fake mode.

Testing without a window: `hyperion-view --dialog-request TOKEN PARAMS` prints `ok KIND ...` or
`refuse REASON` for a call, and `hyperion-view --dialog-origin URL` prints the origin the function
is offered to. `hyperion/view/tests` runs both on every OS. On macOS, `hyperion-view --dialog-folder
FOLDER` prints `ok DIRECTORY`, the directory a panel asked to open in FOLDER opens in, with its
links followed, or `refuse`, and `hyperion-view --dialog-save-extension EXT` prints `panel` when a
save panel adds EXT itself or `name` when hyperion-view adds it to the request's name. On a GitHub Actions runner the tests also start a real window with
`--dialogs --exit-after 40` and check the frame and origin rules, the token refusal and the
user-action refusal, and, on Windows and macOS, the fake dialog's "busy" and where its answer goes.

## Milestones

- **M1 — Prove the shell. ✓ DONE (2026-07-25).** `hyperion/desktop` aux system +
  `run-app` + free-port + readiness poll; the native `hyperion-view` (built up front,
  proven on Windows/WebView2); the **visual Coalton REPL** as the example app
  (`hyperion/examples/coalton-repl` front-end + `cons/coalton-repl` engine). Runs in a
  native window; validates window + webview + 127.0.0.1 + Hyperion + lifecycle end to end.
- **M2** — native dialogs (Windows done in #986 and macOS in #1423, shown by hyperion-view; Linux
  to come) + single-instance + hardening.
- **M3** — the `cons desktop` scaffold (config, launcher build, shell components).
- **M4** — distribution: Ed25519 S3 updater + installers + release CI.
- **M5** — a writing-assistant app, fresh on the stack (praxeon agents + this capability).

## Open decisions

1. **Updater home** — a reusable **`cons/dist`** (recommended: serves any `bin/<app>`,
   optional system so Ironclad stays out of cons core) vs `hyperion/desktop/update` vs FFI
   to WinSparkle/Sparkle for native update UIs. *(M4.)*
2. **Where file dialogs run** — decided in #986: hyperion-view shows them, in the launcher
   process and owned by its window, not the server process. This also answers the macOS
   concern that a dialog may need the app's main thread. `tinyfiledialogs`, the library this
   decision first named, is not used. *(M2.)*
3. **WebView2 bootstrap on Windows 10** — embed the bootstrapper in the installer vs assume
   the runtime. *(M4.)*

## References

- [ADR-0008](adr/0008-desktop-shell-cl-native-webview.md) — the decision + rejected alternatives.
- `webview/webview` (MIT) — the OS-webview shim.
- The Tauri app playbook, and the Tauri app it describes — the requirements this mirrors in CL:
  `~/.<app>` config, signed-S3 auto-update, NSIS/MSI installer, the panel shell vocabulary.
