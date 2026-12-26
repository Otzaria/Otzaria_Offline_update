# AGENTS.md

Contract for AI coding agents working in this repository. Human-facing docs
(README, CHANGELOG, package READMEs) are in Hebrew; this file is in English on
purpose, as the shared agent contract.

**How to read it:** §1–§4 before your first change. The part of §5 that covers
the area you are about to touch — every entry there is a bug that already
happened, and the code looks the way it does because of it. §6 says what has
actually been verified on real hardware. Before **adding** anything here, read
["Editing this file"](#editing-this-file).

| § | |
| --- | --- |
| [1](#1-what-this-software-is-for) | What this software is for — the offline workflow, the data folder |
| [2](#2-repository-layout) | Repository layout — nine packages |
| [3](#3-mandatory-workflow-after-every-change) | Format, analyze, test — required after every change |
| [4](#4-code-style) | Comments, module boundaries, UI components, l10n |
| [5](#5-landmines--do-not-break-these) | Landmines, grouped by area |
| [6](#6-verification-status) | What is verified and what is not |
| [7](#7-communication) | Communication |
| [↓](#editing-this-file) | **Editing this file** — read before you add to it |

---

## Editing this file

This file survives only if every agent that adds to it keeps it short. The rules
below are the format, not a suggestion.

**Where it goes.** §1–§4 stay at overview level; every *detail* belongs in the
§5 subsection for its area (Kotlin contract, mirror, drive state, library, app,
plugins, custom apps, packaging, UI). If nothing fits, add a subsection with its
own `###` heading — never append to the end of the file, and never grow §1 with
material that is really a landmine.

**The entry format**, in this order and nothing else:

1. One **bold** sentence stating the rule.
2. One to three sentences of *why* — the incident, with the concrete number,
   issue number or date that makes it credible.
3. The file, class or symbol names a reader needs to find it.

**Eight lines is the budget for one entry.** If it needs more, the extra belongs
in the package README or the CHANGELOG, and this file links to it. Do not write
a chronological account of how the bug was found.

**§5 is for landmines only.** A rule earns its place when breaking it caused a
real bug, or when a reasonable reviewer would "simplify" it away without knowing
better. Anything merely nice to know goes in the package README.

**Say it once.** A fact lives in exactly one place; point at it with "§5.3"
rather than restating it. Duplication here is how the file doubled in size.

**Update, never accumulate.** When behaviour changes, edit the existing entry —
do not add a second one that contradicts it. Delete the entry when its code is
gone. `git log` keeps the history; this file keeps the current truth.

**Verification claims go in §6's table, honestly.** A row moves out of
"unit-tested only" only after someone actually ran it on real hardware.

**Formatting.** English; wrap at ~79 columns; `backticks` for identifiers, paths
and flags; bold for the rule itself. No emoji beyond the one ⚠️ already there.
Keep the table of contents in sync, and keep the `###` numbering stable — other
docs and agents refer to these section numbers.

---

## 1. What this software is for

Otzaria is a Hebrew sefarim-library reading app. Its book database
(`seforim.db`, ~1GB) gets new releases regularly, and it has plugins that need
updating. Many Otzaria users have **no internet on the machine that runs
Otzaria** — by choice or by policy.

This repository is the updater/launcher for those users:

1. Copy this software onto a USB flash drive ("On-Key").
2. Plug it into a computer **that has internet** and press *download* once. It
   fills a folder **right next to the executable** with library updates, the
   Otzaria installers, the plugin store, and — when there is one — a newer
   launcher.
3. Unplug it, plug it into the **offline** computer, run the launcher again. It
   installs from that folder. No network needed.

**There is exactly one mode: offline.** Otzaria already updates itself over the
network, so this launcher deliberately offers no "just update from the internet"
path. Every check and every install reads the local folder, always — even when
the machine is online. Two clicks touch the network: the download step, and
uploading the error reports the drive collected (§5.10). Background sending
also covers the launcher's **own** problem reports, plugin reports written in
the store, and the smart-search feedback the drive carries (§5.10).

**There are no modes to choose — the home page derives what to do from the
state.** `deriveHomeGuidance` (`launcher_app/lib/src/shell/home_guidance.dart`,
pure Dart, table-tested) turns what is installed here, what is on the drive and
whether a check reached the network into one sentence and one primary button:
update this computer from the drive, download updates to the drive, or "everything
is up to date". A machine that is not connected is a hint there, never an error.
Nothing about it is a stored flag or a question to the user.

| Step | API | Network |
| --- | --- | --- |
| Download library updates + companions | `LibraryManager.downloadToMirror()` | **yes**, heavy |
| Download the Otzaria installers selected by GitHub Latest | `OtzariaManager.downloadToMirror()` | **yes**, heavy |
| Download the plugin store | `PluginsManager.sync()` | **yes**, heavy |
| Download a newer launcher | `LauncherSelfUpdater.downloadToMirror()` | **yes** (tens of MB) |
| Peek the latest library / app / launcher / store | `*.peek*()` on all four managers | **yes**, light — one API call, no asset |
| Check / apply a library update | `LibraryManager.checkForUpdate()` / `.applyUpdate()` | no |
| Check / install the Otzaria app | `OtzariaManager.checkForUpdate()` / `.update()` | no |
| Check / install the launcher itself | `LauncherSelfUpdater.checkForUpdate()` / `.applyUpdate()` | no |
| Read the store / install a plugin | `PluginsManager.load()` / `.directInstall()` | no |
| Collect Otzaria's unsent error reports to the drive | `ErrorReportsController.collect()` | no |
| Upload the collected error reports | `ErrorReportUploader.upload()` | **yes**, light — a click only |
| Send / retry the launcher's own reports | `AppReportService.send()` / `.startAutomaticFlush()` | **yes**, light — background, see §5.10 |
| Collect + upload smart-search feedback | `SearchFeedbackController.synchronize()` | **yes**, light — background, see §5.10 |

The "peek" calls exist only for the optional, one-shot, on-launch "is there
anything new online?" nudge (`AppSession.checkOnline()`,
`AppSettings.autoCheckUpdates`) — metadata only, never an asset, and a failure
(no network) is a normal silent outcome. **All four modules must be in that
call**: the plugin store was missing from it for its whole life, so a new plugin
was announced by nothing while the launcher said "no new updates online".

### The data folder

`AppPaths.resolve()` (`launcher_app`) puts it at
`<dir of the executable>/OtzariaData`, and **there is no setting to change it** —
that is what makes the drive self-contained. If it is not writable (the app was
moved into `Program Files`), the launcher shows `SetupErrorScreen` and refuses to
run rather than falling back to `%APPDATA%`, which would leave the data behind on
the online machine. On Windows it also refuses the system drive
(`AppPathsFailure.systemDrive`, `AppPaths.isOnSystemDrive`): the tool must live
on a portable drive. Any other letter, fixed external disks included, and UNC
paths are allowed; dev runs are exempt because only the stub sets
`OTZARIA_LAUNCHER_STUB`, which is the path checked. The stub refuses first
(see §5.8); the Dart check is defense in depth.

```
mirror/library/     releases.json + assets/                               ← LibraryManager.mirrorDir
mirror/otzaria-mirror-api.json + mirror/api/   GitHub-API-shaped index for Otzaria ← MirrorApiIndexWriter
mirror/companions/  companions.json + Talmud archive, catalog, dictionary ← LibraryManager.companionsMirrorDir
mirror/app/         latest-release.json (Latest per platform) + installers/<tag>/ ← OtzariaAppMirror
mirror/plugins/     catalog.json, download_filter.json + files/<id>/…      ← PluginMirrorStore
mirror/store-app/   latest-release.json + files/<tag>/<store>.exe         ← StoreAppMirror
mirror/launcher/    latest-release.json + files/<tag>/                    ← LauncherUpdateMirror
mirror/defender/    defender.json + files/<arch>/<version>/mpam-*.exe     ← DefenderMirror (opt-in, #305)
otzaria-app/        legacy — installs made before the target was fixed
```

**Otzaria itself is never installed under `OtzariaData/`.** `otzaria-app/` used to
be the default target, so a launcher run from a stick installed Otzaria *onto the
stick* — it vanished when the stick was pulled.
`OtzariaManager.resolveDefaultInstallDir()` now returns the app's normal location
(§5.5) and `OtzariaInstaller.installFromFile` takes a **required** `installDir`,
so there is no launcher-owned default to fall into. The folder stays first in
`_autoDetectDirs` only so existing installs keep updating in place.

### Read-only drive mode (issue #25)

A write-protected drive that **already carries a mirror** runs read-only: someone
locks the stick and hands it around, and the people it reaches only install from
it. `AppPaths` returns `readOnly: true`, `stateDir` moves to
`%LOCALAPPDATA%\OtzariaOfflineUpdate`, and `dataDir` — the mirror — stays on the
drive.

It works because **no install writes to the drive** (best-effort exception: a
smart-search asset failing its sha256, or a library one failing a second full
read, is deleted — except in read-only modes, §5.2):
Inno writes to the machine, the library applier stages next to the existing DB,
plugins go into Otzaria's own folder. Logs and machine state move to `stateDir`.
`AppPaths.seedPreferences` seeds `launcher_settings.json` once. Machine state
is never seeded from the drive. Read-only FAQ customizations use the per-drive
local cache below (§5.3).

**State files live in `<stateDir>/logs/`, not the root.** `AppPaths.stateFileNames`
(`otzaria_install_state`, `library_state`, `custom_apps_announced`,
`plugins_known`, `notices_seen`, `store_app_destination`) moved there to keep
`OtzariaData` clean;
`migrateStateFiles` runs in `main` before anything reads them — skipping it makes
an existing install look new. Use `stateFilesDir`, never the logger's dir (it
falls back to temp). Preferences stay in the root: they travel with the drive.

Everything that writes to the drive is off, with no prompt anywhere: `downloadAll`,
the plugin sync, custom-app add/download, error-report collect/upload, the
search-feedback sync, and self-update (it replaces the exe *on
the drive*). `checkOnline` is skipped too — "there is something new online" with no
way to bring it is nagging. An existing `mirror/` gets its own write probe even
when the root is writable. An empty locked folder is still
`SetupErrorScreen` — nothing to install from means the wrong place.

**Mirror locked, data open (#305).** The write probe is per folder: `mirror/`
(only when it exists) and the folders the launcher writes on an offline PC —
`logs/`, `reports/outbox`, `reports/launcher`, `search-feedback/`. When
`mirror/` is not writable but all of those are, `AppPaths` returns
`readOnly: true` **and** `mirrorLocked: true`: every download gate stays the
`readOnly` one, but error-report and search-feedback collection use
`reportsBlocked` (`readOnly && !mirrorLocked`). `stateDir` stays on the drive,
so logs, locks, state files and reports travel with it. **Preferences are the
exception:** the root is locked, so `AppPaths.prefsDir` (settings, FAQ) is the
machine dir, seeded once from the drive's copy by `seedPreferences`; the drive
copy is never moved or changed, and the online PC keeps using it. A drive
whose data folders are missing or locked too falls back to plain read-only.
`mirrorLocked` reflects `mirror/` itself (root locked + `mirror/` writable
stays plain read-only). The `mirror/` probe retries 3 times (100/200 ms) so a
transient AV/sharing failure has a chance to clear. A locked mirror without a
manifest or a writable local profile stops; it must never fall back to writable
mode. Costs: one probe file in `mirror/` on every normal start.

**Entering `mirrorLocked` migrates records, not whole files.** Under the startup
locks, `seedStateFromMachine` merges the six schemas and moves pending reports.
Atomic checkpoints prevent stale state from returning and allow crash recovery;
failure stops at `SetupErrorScreen` before stores or report flushing start.
Record grouping, conflict policy, clock alignment and legacy locations are in
`launcher_app/README.md` § "תיקיית הנתונים צמודה לתוכנה"; queue rules are in
`error_reports_manager/README.md`. Machine state still follows §5.3.
**The sha256-failed asset delete is off in both read-only states, by flag, not
by the OS:** `LibraryManager(mirrorReadOnly:)` (launcher passes `readOnly`)
makes `LibraryUpdateApplier` and `SemanticSearchAssets` keep the file and its
resume sidecar (§5.2). `reportsBlockedFor` is the one source for "reports off".

---

## 2. Repository layout

Nine Dart/Flutter packages, each with its own `pubspec.yaml`. The root holds
only repo tooling; the update engine is an external package (below).

| Path | Package | Role |
| --- | --- | --- |
| `otzaria_downloads/` | `otzaria_downloads` | Pure Dart. Shared resumable file transfers for app, launcher, store and custom apps, and the one GitHub API transport they use (`githubGet`: headers, timeout, `GithubRateLimitException` with a fail-fast gate). Also the Windows elevation helpers shared by `otzaria_manager`, `custom_apps_manager` and `launcher_app` (`windows_elevation.dart`: token query, the one argument-quoting function, de-elevated launch, `ShellExecuteExW` `runas`). `library_manager` re-exports the same transport through `github_fetch.dart`, sharing its rate-limit gate. |
| `otzaria_l10n/` | `otzaria_l10n` | Pure Dart, **no dependencies at all**. Every user-visible string, Hebrew + English. The updater, managers and launcher depend on it, which is why it cannot use Flutter. See §4. |
| `.` (root, `tool/`, `test/`) | `otzaria_offline_update` | Flutter. Repo tooling only: `tool/coverage.dart` over the eight sub-packages and the logical-hash measuring tools. Nothing depends on it. `tool/download_bench/` is its own small package (download and offline-apply measurements, §5.2). |
| `otzaria_manager/` | `otzaria_manager` | Pure Dart. The **Otzaria app itself**: check, download, silent install, launch. Windows + macOS. |
| `library_manager/` | `library_manager` | Flutter. Wires `seforim_library_updater` into the launcher: locate the real `seforim.db`, check versions, apply to the **live** DB, export/consume the mirror. |
| `plugins_manager/` | `plugins_manager` | Pure Dart. The **offline plugin store**: syncs `otzaria.org/api/plugins` into the mirror, detects what Otzaria has, installs via `otzaria://`. Converted from `Yehuda-Zakesh/Offline-repository-plugin-store` (itself derived from `Otzaria/Otzaria_Website`); details in `plugins_manager/README.md`. |
| `custom_apps_manager/` | `custom_apps_manager` | Pure Dart. **User-added programs**: a record filled in a form (name, GitHub repo *or* local installer, install location, detection rules) so the drive can carry a program that is not Otzaria. Not a plugin system — no runtime, no WebView, no permissions, and **no importing a record from a file**, so every repo and file was chosen by the user. |
| `error_reports_manager/` | `error_reports_manager` | Pure Dart. **Otzaria's unsent book, app and plugin reports**, carried offline → online: read Otzaria's queues in `user_state.db` directly (Otzaria unchanged), port of its `toApiPayload`, a drive outbox, upload to `otzaria.org` in rate-limited batches — **and the launcher's own problem reports** (a port of Otzaria's app reports, routed by `product`), with their queue and crash detection. See §5.10. |
| `launcher_app/` | `launcher_app` | The Flutter desktop app (Windows + macOS) wiring the modules into one window. Depends on the seven sub-packages by relative `path:`, so it must stay their sibling. |

Producer vs. consumer: the Kotlin repo `Otzaria/SeforimLibrary` *produces* the DB
and the patches; this repo only *consumes* them.

**The update engine is `seforim_library_updater` of
`Otzaria/otzaria_library_updater`, pinned in four pubspecs (root,
`library_manager`, `launcher_app`, `tool/download_bench`); move the refs
together.** The upstream 0.9.0 pin preserves the APIs used from the previous
`Yehuda-Zakesh` pin (`cd744641`). Merge
`Otzaria/otzaria_library_updater#42` before releasing these consumers; move
`pubspec.yaml` refs and `pubspec.lock` resolved refs together.
Mirror policy is its `Offline*` classes (`OfflineLibraryUpdateDiscovery` alone
takes `supportedDbSchemaVersion`); the unprefixed names are Otzaria's online
route, so never use them. Engine changes go upstream; Otzaria's consumer side
is `Otzaria/otzaria` `lib/library_update/` (README § "התאמה לעדכון המקוון").

---

## 3. Mandatory workflow after every change

Run these in the package(s) you touched. Not optional, not deferred to CI.

```bash
dart format .

flutter analyze --no-fatal-infos   # root, library_manager, launcher_app
dart analyze                       # all pure-Dart packages, including otzaria_downloads
```

- **Analyze inside each package you changed.** The root `analysis_options.yaml`
  **excludes** the sub-packages, so analyzing from the root covers none of them.
  Every sub-package carries its own file for the same reason — without one the
  analyzer walks up, inherits the root's `exclude:` for that very package, and
  reports "No issues found" while checking nothing. Do not delete those files.
  A **new** package must also be added to that root `exclude:` list — locally the
  package's own `.dart_tool` hides the omission, but a fresh CI checkout fails the
  root job with "Target of URI doesn't exist".
- **Each of the nine includes two things:** its base rule set
  (`flutter_lints` or `lints/recommended`) and the root
  `analysis_options_shared.yaml`, which holds every repo-wide tightening. A rule
  added to one package only silently does not apply to the rest (that is what
  happened to `prefer_single_quotes`); `otzaria_l10n/test/shared_lint_config_test.dart`
  asserts all nine import it. Measure a new rule in **all nine** — one that is
  clean in five and fails in the sixth turns CI red. Note `dart analyze`
  right-aligns severity, so `warning` lines have **no** leading space while `info`
  lines do; a grep assuming indentation misses every warning.
- **Run the tests when logic changed — prefer focused runs**: the test files
  that cover what changed, e.g. `flutter test test/custom_apps_test.dart` (root,
  `library_manager`, `launcher_app`) or `dart test test/x_test.dart` (the
  pure-Dart packages), with `--plain-name` to narrow while iterating. Avoid
  needless repeats: a test that passed is not re-run unless something relevant
  changed since. Still fine, and expected: running a regression test before and
  after a fix, and widening the run when dependencies changed, a failure turned
  up, or the change touches shared code with no clear test file. CI runs the full
  suite on every PR.
- **Real file I/O does not complete inside `testWidgets`** — its fake-async zone
  never resolves `dart:io` futures, so `pumpAndSettle` hangs forever on a spinner
  waiting on disk. Drive such work with `tester.runAsync(...)` *before* pumping;
  see the store tests in `launcher_app/test/screens_test.dart`.
- **`.gitattributes` pins `*.json` to `eol=lf`.**
  `test/patch_tables_contract.json` is compared byte-for-byte against the Kotlin
  side; with `core.autocrlf=true` it arrived as CRLF and the contract test failed
  on every Windows machine.
- **Favor layered tests over manual checks.** `.github/workflows/ci.yml` runs the
  full suite across every package on every PR and every push to `main` — a branch
  without a PR gets no CI, and a newer push to a PR cancels its older run. The
  weekly `cron` was removed 2026-08-11. The Windows coverage runs as four shards
  (`--packages=`; the pure-Dart ones on `setup-dart`, not Flutter), with the
  test runner's default concurrency, and `tests + coverage (total)` merges
  their reports and enforces the thresholds over the eight sub-packages.
- **Publishing is a deliberate click, not a push.** A push to `main` only runs
  `ci.yml`. A release comes from Actions → **Release** → *Run workflow* (`main`
  only): `release.yml` runs the whole of `ci.yml` via `workflow_call`, then its
  `publish` job bumps the launcher's version, commits, tags, and uploads *that
  run's* artifacts — so what ships is exactly what was tested. Before 2026-09-21
  every green push published; it does not any more. See `launcher_app/README.md`
  § "עדכון עצמי".
- **⚠️ Push only to `main`, unless the maintainer explicitly asks otherwise.**
  Commit on `main` and push `main` — do not create feature branches or push
  other branches on your own initiative. A request for a specific branch or a
  PR applies to that task only.
- **Before every release, write the main user-facing changes into
  `launcher_app/assets/יומן שינויים.md`** — short Hebrew bullets
  at the **top of the file, with no heading**. The version number is
  only decided at publish time, so `tool/changelog.sh stamp` (run by
  `set_launcher_version.sh`) adds the `* **0.N**` heading above them, and the
  Release workflow's `guard` job fails when there is nothing unheaded to stamp.
  That file is what "מה חדש" shows, on the "update this tool" page (reached from
  the home page's status bar and from Settings → About).
  **Bug fixes alone require neither a changelog entry nor a question about one.**
  For other changes, ask the maintainer whether they warrant a changelog entry
  before editing that file, and follow their answer. Before release, document the
  main user-facing changes other than bug fixes; the release guard still requires
  unheaded content to stamp. If the maintainer declines to document a required
  change, pause release preparation until the conflict is resolved.
- **`.githooks/pre-commit` runs the same checks locally** on staged packages and
  blocks the commit on failure. Each clone needs
  `git config core.hooksPath .githooks` once. Format and analyze cover the whole
  package; tests cover only test files that changed or name a changed `lib` file
  (the whole package when none does, or `FULL_TESTS=1`). CI runs everything.
- **Report honestly what you ran and what failed.** Do not call a change verified
  when only the analyzer passed.
- **Prove a bug fix with a test that fails before it and passes after**, under the
  reporter's conditions. Never weaken an existing test to make a change pass, and
  read every caller before changing shared code.

---

## 4. Code style

- **Comments are rare and short.** Add one only for a non-obvious *why* or a
  trap that would bring a bug back, at most two lines; the rest goes in the
  commit message. Never record history in a comment ("used to…", "changed
  in…", commented-out code) — git keeps that. The codebase still carries many
  long comments: do not mass-edit them, but shorten one you touch anyway.
- **Fix bugs at the root, minimally.** Investigate first — `git log` on the code,
  read it, name the cause — then prefer removing or reverting the code that caused
  it over adding more. A `try/catch` that silences an error, a null check that
  "shouldn't be needed", a workaround flag, or a fix over ~15 lines means the cause
  has not been found yet.
- Match the surrounding naming and idiom. Follow `flutter_lints`.
- **Keep the module boundaries.** `otzaria_manager` must not depend on Flutter.
  `otzaria_l10n` is the one package everything may depend on — which is why it has
  no dependencies of its own.
- Do not silently widen scope. Fix what was asked, then say what you left out.
- Do not create Markdown files for plans, progress logs or summaries — report those
  in the conversation or the PR. Durable references go into an existing document.

**UI in `launcher_app` follows the design language of Otzaria's Download
Assistant.** One fixed light theme (`AppThemeData.light()`: seed `#2C1B02`,
`Segoe UI`, radius 8, no shadows); there is no dark mode and no colour choice, and
the old `ui.themeMode`/`ui.seedColor` keys are dropped on the next save. The
`ColorScheme` roles plus the `AppPalette` theme extension carry every colour
(hex-checked against the mockup in `test/theme_test.dart`),
`AppTokens`/`AppTextStyles` every size. Window size and placement are the runner's
job and navigation is in-body (both §5.9). Use the shared components (`ActionButton`
with its sizes, `SettingsCard`/`SettingsActionTile`, `AppCard`/`RowsCard`/`AppRow`,
`UiSnack`, the `show*Dialog` helpers, `AppSegmentedControl`, `StatusChip`,
`IconTile`, `SectionLabel`, `AdvancedSection`, `OptionCard`, `FormCheckRow`,
`ResultBadge`, `AppProgressBar`, `TaskFrame`/`StageRow`, `SubPageHeader`,
`EmptyState`, `NoticeBanner`, `PathText`, `RtlIcon`, `RtlTextField`) instead of raw
Material widgets, and keep alpha/hover overrides inside `lib/src/theme/`. The full
rule table is in `launcher_app/README.md`.

**All user-visible text lives in `otzaria_l10n`, never inline.** The launcher ships
in Hebrew and English, defaulting to the system language
(`AppLanguagePreference.system`). Do not write a literal a user can read — not in a
widget, not in an exception message, not in a progress callback. Add a field to
`otzaria_l10n/lib/src/app_strings.dart` and implement it in **both**
`strings_he.dart` and `strings_en.dart`; the analyzer fails if you forget one.
Hebrew is the source, English a free translation of it.

- In widgets: `context.strings.<section>.<field>` (`AppStringsScope`, exported from
  `widgets_exports.dart`). It is an `InheritedWidget` on purpose — a `const` widget
  would otherwise keep the old language on screen until something else rebuilt it —
  and it is installed in `MaterialApp.builder`, *above* the Navigator, so dialogs
  and pushed routes find it.
- Outside widgets: `AppL10n.strings.<section>.<field>`, set by `SettingsController`.
- **`Isolate.run` does not inherit it.** Statics are per-isolate, so a message built
  inside an isolate falls back to Hebrew. Pass `AppL10n.language` in and call
  `AppL10n.use(...)` first thing — see `LibraryUpdateApplier._isolateApplyPatch`
  and `ZstdFileDecompressor`.
- Content from `otzaria.org` (plugin names, descriptions, tags, categories, store
  home texts) is **never** translated — only the chrome around it, plus the
  store-title fallback for an empty field.
- Direction comes from the locale alone (`GlobalWidgetsLocalizations`); never set
  `Directionality` by hand. Exactly one exception, pinned by an allowlist in
  `launcher_app/test/widgets_test.dart`: `UiSnack` (lives in an `Overlay`, reads
  `AppL10n.language.isRtl`). A second is a bug, not a precedent. **Give arrows and chevrons their LTR glyph
  and nothing else** (back = `arrow_left`, forward = `chevron_right`): Fluent
  marks them `matchTextDirection`, so `Icon` already mirrors them under RTL; an
  `isRtl ?` swap or an `RtlIcon` map entry flips them back, which pointed every
  tile chevron the wrong way (`drawnArrow` in `test/test_harness.dart` pins it). On a `Text`, pass `textDirection: TextDirection.ltr`
  only for inherently LTR content (paths, emails, versions, hashes, URLs); never
  pass `TextDirection.rtl` — the locale already sets it.
- **A version, drive, path, file name, tag or URL inside a Hebrew template goes
  through `_ltr()`** in `strings_he.dart` (LRI…PDI). Unisolated, "0.10.5-beta" renders
  as "beta-0.10.5" and "C:" as ":C". `otzaria_l10n/test/ltr_isolation_test.dart`
  scans every template whose parameter is named that way. Sizes keep their own rule
  below.
- **A string that tells the user to press something quotes its exact label.**
  `otzaria_l10n/test/button_quotes_test.dart` checks every Hebrew quote against the
  labels in `strings_he.dart`; a label outside this tool (Windows, Otzaria's own
  settings, a website) goes on its `_external` list. Button labels are action nouns
  ("שליחה", "פתיחת התיקייה", "פתיחת אוצריא"), except "נסה שוב" and "בדוק שוב".
- **Hebrew addresses the user in masculine singular, as Otzaria does** ("לחץ", "בחר",
  "שלך"); impersonal forms ("יש ל…", "אפשר ל…") are fine. The search index is
  "אינדקס החיפוש", Otzaria's own term. The library is "ספריית אוצריא" ("the
  Otzaria library") in every title, label and first mention (maintainer,
  2026-10-26); a later "הספרייה" in the same text is fine.
- **Counts go through `plural(count, one:, two:, many:)`**, never `'$n דקות'`: the
  singular is spelled out ("תוסף אחד") and so is the Hebrew dual ("שתי דקות"). Such a
  field is listed in `_spelledOne` / `_spelledTwoInHebrew` in
  `otzaria_l10n/test/strings_completeness_test.dart`, which otherwise demands the digit.
- **Sizes go through `formatBytes` / `formatRate`** (`services/byte_size.dart`): in
  Hebrew the number and Latin unit sit inside LRI…PDI with a non-breaking space, GB
  with one decimal, MB whole. A size typed into text uses the same form: in Hebrew
  number and unit together in one isolate, in English "1.5 GB". A unit without a
  number is a word ("כמה ג׳יגה־בייט", "tens of megabytes"), never "GB" alone
  (`otzaria_l10n/test/units_format_test.dart`). The log, "copy details" and a manual
  copy from the technical details drop those marks through `withoutBidiMarks`, so a
  search for "403 MB" finds them.
- **Store dates use the website's Hebrew format** (`ט' חשוון ה'תשפ"ז`, English
  "October 20, 2026") through `services/timestamps.dart`. A catalogue date is read
  in UTC like the site (`formatStoreDate`, `formatStoreDateRaw`); an instant recorded
  on this machine ("as of" the sync, "added to the drive") goes through
  `formatStoreLocalDate` — read in UTC it showed yesterday after midnight. Other
  timestamps stay Gregorian (`formatTimestamp`, `formatDate`).

---

## 5. Landmines — do not break these

Each entry was a real bug or a verified finding. Changing the surrounding code
without knowing why it looks that way will regress it.

**The overriding invariant: no check path ever falls back to the network.**
`LibraryManager._resolveSource` returns the local mirror or throws
`LibraryMirrorMissingException` — never `GithubLibraryReleaseClient`.
`OtzariaManager.checkForUpdate` reads `OtzariaAppMirror.load()`, never GitHub. An
earlier version did fall back, and the launcher behaved differently depending on
whether the machine happened to be online — the duality this design removes.

[5.1 Kotlin contract](#51-the-contract-with-the-kotlin-producer) ·
[5.2 Filling the mirror](#52-filling-the-mirror-the-online-machine) ·
[5.3 State on the drive](#53-state-that-travels-on-the-drive) ·
[5.4 Updating the library](#54-updating-the-library-the-offline-machine) ·
[5.5 The Otzaria app](#55-the-otzaria-app-detect-install-version) ·
[5.6 Plugins](#56-plugins) ·
[5.7 Custom apps](#57-custom-apps) ·
[5.8 Packaging & self-update](#58-packaging-distribution-and-self-update) ·
[5.9 UI and platform](#59-ui-and-platform) ·
[5.10 Error reports](#510-error-reports-offline--online)

### 5.1 The contract with the Kotlin producer

**`LogicalContentHasher` and `PatchApplier` are byte-for-byte translations of the
Kotlin logic** (including U+FEFF / BOM handling) and must agree with it exactly.
Change either and every update starts getting rejected. Golden-hash tests guard it.

**An unsupported DB schema is a full-download route, not a failure — and it must be
detected during *planning*.** `kHashTableOrderBySchemaVersion` in
`patch_table_spec.dart` is the single source of truth (`isSupportedSchemaVersion`);
adding a schema is one line. Everything downstream reads it:
`PatchEdge.hasSupportedSchema`, `OfflineLibraryUpdateDiscovery.discover` (drops those
edges but still counts them toward `latestVersion`, so a new release never reads
as "up to date"), `OfflineLibraryUpdatePlanner`, `LibraryMirrorExporter` (keeps the tiny
`.manifest.json` but not the patch files, and a full DB in an unknown schema as a
zero-byte name-only marker that `fullDbAsset` never selects). Do not move the
check back into `PatchApplier`: SeforimLibrary shipped v26 in schema 4, and a
rejection inside `apply` meant the launcher had already replaced a live v23 DB
with the mirror's v21 one — the user ended up on v22.

**A plan whose final version is not higher than the local one is `blocked`, with a
reason** — never an "update" that installs an older library (`followUpDelta` counts
toward that final version). Skipped only when `hasLocalVersionMeta` is false, where
there is no trustworthy local version and every DB is an improvement. A transient
read error (locked DB, hot journal, read-only folder) is not "no version": it
surfaces as `LocalDbUnreadableException` and the check fails instead of planning.

**Two version axes, never one constant.** `patch_meta.schema_version` is the
**patch.db format** version, not the logical DB schema. They travelled together
until DB schema 5 shipped in patch format 4, so `kSupportedDbSchemaVersion` (8) and
`kSupportedPatchFormatVersion` (4) are separate constants with separate predicates
(`isSupportedSchemaVersion` / `isSupportedPatchFormatVersion`) and separate filters. Collapsing them makes `PatchApplier` silently accept a format
it cannot apply. `patchFormatVersion` stays **optional** in the manifest even where
the producer always writes it: a manifest that fails to parse disappears from the
graph, and with it the version it leads to, so the offline machine reads "up to
date" forever. One download rejected at preflight is the cheaper failure — a
deliberate divergence from upstream, which fails closed.

**A producer schema this client lacks silently turns every patch into a full
download.** DB schema 6 (v31, `line_content` + `zstd_dict`) shipped while the
map stopped at 5: the 120MB v31→v32 patch was filtered at discovery and the
mirror pulled the 1.85GB full DB (2026-10-11). Port new schemas from
`Otzaria/otzaria_library_updater` the day the producer ships them, and verify
the frozen order against a real DB's `toContentHash` (`tool/compute_hash.dart`).
A `fullRebase` manifest is a barrier, never a step (`PatchEdge.isApplicable`).

**Adding a schema is one line in the map — plus the frozen list.** Freeze the
previous order as `kHashTableOrderSchemaN` before extending `kHashTableOrder`, and
keep `test/patch_tables_contract.json` byte-identical to the copy in
`Otzaria/otzaria_library_updater` (whose CI compares it against the producer). The
golden-hash tests pin schemas 2 and 3 by absolute value; if a frozen list drifts,
every historical patch fails preflight.

**`FastSha256` runs the hash through the OS crypto library, and that is not
negotiable.** `package:crypto` is pure Dart at ~50MB/s against ~1,225MB/s native
(CNG on Windows, CommonCrypto on macOS; everything else, including Linux CI, falls
back), and the logical hash reads the whole ~7.4GB DB per patch. Same algorithm,
identical digest — the Kotlin contract covers the **byte stream**, not the SHA
implementation — and a load-time self-test silences the native path if it ever
disagrees, since a wrong implementation would reject *every* update. Do not
"simplify" it back into `sha256.startChunkedConversion`, and do not change what is
fed into it.

**Every `FastSha256` caller must `dispose()` in a `finally`.** The native sink owns
memory the Dart GC knows nothing about — which is why `start` returns
`FastSha256Sink`, not a bare `ByteConversionSink`. `close()` disposes on the
success path; the `finally` covers a cancelled download, a network failure or an
SQLite error mid-scan, each of which otherwise leaks a 1MB buffer plus a CNG hash
object for the life of the process. Adding to a closed sink throws (like
`package:crypto`); without that guard it wrote into freed memory.

**The logical hash is verified once per chain, not per patch — and
`<db>.unverified` is what makes that safe.** The hash covers the whole DB, so
matching the *last* step's `toContentHash` proves every step before it; verifying
each step re-read 7.4GB per patch. `PatchApplier.apply` still defaults to
`verifyToHash: true` (upstream parity) and `LibraryUpdateApplier.applyDelta` turns
it off for every step but the last. Each unverified step must write its marker
**before** applying and fail if it cannot. A remaining marker requires
`verifyFromHash: true` even after rollback or if its contents cannot be parsed.

**Companions stage beside the DB's last patch but commit only after it.**
`applyDelta` calls `onFinalStepStart` before the last patch's isolate and
`ConcurrentCompanions` starts the install there; its progress and warnings
are held until `join`, and its `beforeCommit` awaits the DB outcome. On DB
failure `abandon` drops the staged files and the held warnings, so new and old
files never mix. Only when `_companionOverlapFits` proves the space; the
decision is logged. Keep `saveDeliveredCompanions` after the join.

**The next patch is fetched and extracted while the current one is applied.**
`_prefetchNext` starts only when free space is proven for both staged patches,
and its step re-checks `db + next`. Its progress and error wait for its own
step; any exit from the loop aborts it, **waits** for it and deletes the file
(a dropped error is logged). A crash leaves files only in
`.seforim-update-tmp`, cleaned by `recoverIfNeeded` and at `applyDelta` start;
keep `OfflineLibraryDbRecoveryService` out of that dir during a step.

**The last step verifies only the tables the chain changed (maintainer
decision); the rest are never verified.** It cut a third of the apply (#281).
`chainVerifyManifest` marks every table not identical across all the chain's
maps, or whose rows an earlier step changed; a chain broken by
`toContentHash`/`fromContentHash` or a step without table maps verifies the
whole DB. The skipped tables rest on a trusted start (`.unverified` →
`verifyFromHash`). Logged as `final verification (partial)`;
`verify_table_bytes.json` is its progress hint.

**The hash verification is never removed, never optional and never a setting.**
It is the only thing that stops a wrong database silently. A change that drops
the check in one place must add it in another, or mark the DB as needing a full
download; the partial final check above is the one sanctioned narrowing.
`PRAGMA synchronous` is untouched for the same reason.

**The verification pass is row reads through FFI — not SHA (2%) and not encoding
(0%).** Measured on the real DB: `link` takes 45s for 184MB (4 MB/s), so the time
goes on the *number of cells*, not the volume. The type bytes are therefore packed
into one integer per row (3 bits per column, 20 columns per int64, decoded in
Dart), which bought 28.3% of the pass with a byte-identical stream. Any further
gain must reduce FFI calls or rows read, not computation — and it needs a
whole-row read API `package:sqlite3` does not have (`||` is a text operator and
truncates at 0x00; `unhex(hex(a)||hex(b))` doubles the volume).

**Do not add an index to speed up the hasher's `ORDER BY`.** The unindexed sort
orders are `version_line(charCount, content, …)` and
`link_anchor(charEnd, charStart, label, …)`; an index must contain its sort
columns, and `content` alone is 749MB. The cheap variant (leading column only,
~25MB) is worth ~15s out of 168s while making every patch apply slower, being
rebuilt after every full download, and mutating a file Otzaria also opens. If it
is ever wanted it belongs in Otzaria's own `CREATE INDEX IF NOT EXISTS` list,
which `MyDatabase.withPath` re-runs on every open — a one-line request to them,
not a change here.

**Parallelising the hash read is blocked by the transaction, not the algorithm.**
`verifyToHash` runs inside the apply's open transaction, and an isolate with its
own connection cannot see uncommitted data. Moving the verification after `COMMIT`
would unlock it and give up the `ROLLBACK` that is the whole value of verifying.

**Measure on the real DB, in alternating rounds, before optimising anything
here.** Three of six planned optimisations rested on assumptions the measurement
disproved (the encoding was free, the sort columns were not the assumed ones,
`quick_check` was not redundant). Two traps cost a wrong answer each: a first pass
over a cold-cache DB reads ~6× slower and looks conclusive, and a benchmark that
computes byte volume inside the SHA step scans twice and reports SHA as 15× slower
than it is. A `PRAGMA` sweep was also run and is **not** usable — the machine
throttled mid-run. The only pragmas adopted are upstream's, ported as-is:
`PatchApplier` runs the apply with `cache_size` 256MiB and drops to 64MiB around
each hash scan (it also sizes the hash's sort memory), with `temp_store = FILE`
because the `sqlite3` build defaults to memory.

**Blocking work must go to an isolate.** `LogicalContentHasher.compute` and
`PatchApplier.apply` are synchronous and can take tens of seconds. Wrap them in
`Isolate.run`, and have the closure call a **top-level** function taking only
primitives: a closure touching an instance field implicitly captures `this` (and
any live `HttpClient`) and throws `Illegal argument in isolate message: object is
unsendable`. This already caused one crash and one feature rollback.

**A UNIQUE-constraint collision in a patch is not our bug — but being stuck is.**
Ten columns are `UNIQUE` in the SeforimLibrary schema (`tocText.text`,
`author.name`, `source.name`, `topic.name`, `pub_place.name`, `pub_date.date`,
`generation.name`, `connection_type.name`, `book_version(bookId,versionTitle)`,
`alt_toc_structure(bookId,key)`) while `kPatchTablesInFkOrder` knows only the PK,
so `_runUpserts` emits `ON CONFLICT(<pk>)`, which misses a value that moved between
ids — and upserts run before deletes. The producer refuses to publish such a patch
(`assertNoSecondaryUniqueCollisions`); when one shipped anyway (issue #19, v18→v20)
the applier blew up mid-transaction. Do not fix this in the engine: it is
byte-identical to upstream and to the Kotlin applier, the same patch fails
Otzaria's own online update, and a DB that disagreed would fail `verifyToHash`
anyway. What we own is the exit — the message names the table and says a full
download is needed, and `LibraryUpdatePlan.fullDownloadFallback` carries the
mirror's full DB alongside every delta plan so
`applyUpdate(useFullDownloadFallback: true)` can recover. Never automatic: ~1.5GB
copied plus ~5.5GB extracted is the user's decision.

### 5.2 Filling the mirror (the online machine)

**`downloadAll` runs only the components that have something to bring.** It used to
run all three every time, so two new plugins also re-ran the app and library
downloads — minutes of progress bars for nothing. A component is skipped when
`provenUpToDateOnline` (`controllers/online_check.dart`) says the light check
*proved* there is nothing new: checked, no error, no update. Before deciding,
`AppSession._refreshStaleOnlineChecks` re-runs, in parallel, the check of every
selected component that `onlineCheckNeedsRefresh` calls stale (never ran, failed,
or older than `onlineCheckMaxAge`, 15 minutes): a morning check must not skip an
app released at noon. The library is never skipped in personal-update mode,
where the target comes from the recorded DB version. The skip is named on the
"drive is ready" task screen; a silent one produced the "why did it not
download the plugins" confusion. After the app succeeds, in "always" or a forced click,
`refreshOnlineSemantic` re-peeks it, and smart search joins the run unless the
library is then blocked (`host.isBlocked`, `blocksComponent`).

**A download that finds nothing to run opens no result screen — and is never
silent.** A stale "new online" used to end in a task screen saying "nothing was
downloaded". The flow calls `downloadFoundNothing`, and `AppSession.foundNothing`
makes the home say so in every primary: "checked again" when a check just ran,
otherwise "nothing new" — each with the time of the latest successful check of a
selected component. Cleared by a check, the next download or a settings change.

**"Everything is up to date" needs every selected component's own check.**
`online` is true when any check succeeded — the launcher's own one included —
so a failed library check read as "up to date". `onlineProofOf`: all selected
succeeded (stale too) → up to date; all failed → offline "installed here", not
a failure; some failed while connected → `checkFailed`. `checkOnline` keeps the
previous answer, a failure included, until the new one (clearing it flashed
"connected, up to date" offline). Smart search counts only in "always"
(`onlineAnswerError`); Shabbat is unchecked, not failed.

**The home's download sizes are upper bounds known before the click.** Counting
every patch showed 4.8GB for a 2.5GB download (v32), so `mirrorDownloadBytesBound`
applies the exporter's rules that need no manifest (rules in `library_manager`
README); it must never fall below the real download, and an older full DB the
exporter may reuse means `null`. App: `OtzariaModuleController.onlineDownloadBytes`;
plugins have none. No bound means no number — never `probeMirrorDownloadBytes`
before a click: it runs the real export planning.

**Filtered networks get their own messages and NetFree's CA.** A filter answers
418 (or 403) and a NetFree MITM breaks TLS; both read as a bare "status 418" or a
handshake dump. `otzaria_downloads` maps them to `NetworkBlockedException` /
`NetworkCertificateException` (`githubGet` maps 418 only, since its callers read
403 themselves; `downloadFile` maps 418 only, since a 403 there is usually an
expired signed URL; `OtzariaReleaseClient` maps both), and `main.dart`
loads `assets/ca/*.pem` (copied from Otzaria) into
`SecurityContext.defaultContext` — the one context every client in the UI
isolate uses, `library_manager`'s included — before the first frame.

**The library's light check covers the companions, not just the DB version.**
They download only inside the library download, which `skipLibrary` skipped whenever
the mirror's DB matched the latest online — so a drive that once missed the Talmud
never got it, and `companions=[]` on the offline machine hid it (issue #33).
`CompanionAssetsMirror.peekPending` → `LibraryModuleController.onlinePendingCompanions`
feeds `hasOnlineUpdate`; its failure blocks the skip via `onlineProofError`.

**A companion that failed is hidden from the home, never proven.** Still pending
after a finished library download, it kept the home offering a download that failed
again each time. `failedCompanions` leaves it out of `hasOnlineUpdate` until "check
now" (in memory: once per launch), but `libraryDownloadPending` keeps it in the skip
proof, so any real download retries it. `downloadNeedsRetry` is deliberately not
suppressed: a failed DB download is finished by downloading again.

**Smart search alone is not an update unless the user chose "always".** A declined
one kept the home offering a download that brought nothing, on every launch.
`AppSettings.semanticDownload` (Settings, or "don't show again" under the question —
hidden while safer mode is locked) → `semanticPreference`. In "ask" only
`onlineSemanticOffer` shows (its click passes `forceSemantic`, no question; the
question comes only beside a real download). "Never" skips the peek
(`semanticChecked = false`, not "up to date"). Vectors not published yet
(`onlineSemanticNotPublished`: a 404 on the release or no vectors manifest;
other HTTP statuses stay failures) are no offer, no failure (#244).

**The download runs as a task screen, and its wording must match the undo.**
`ShellTasks` (`shell/shell_tasks.dart`) is the host's UI side: the smart-search
question (`confirmSemanticSearch` returns `null` for "back" — nothing is captured,
saved or downloaded), progress, "cancelled", "drive is ready" and an in-window
failure (`classifyDownloadFailure`: network/filter/Shabbat/no space are calm, the
rest red; a rejected certificate is "filter", not "no internet" — retry alone will
not help, and the no-space message is matched against every language's template). A
cancel keeps the components that finished, so the screen names them
(`DownloadTask.kept`) or, when none did, says "the drive is as before". Ctrl+R/F5
and report offers also check `tasks.anyRunning`; do **not** fold it into
`longTaskRunning`. A running download has "back to home" (`ShellTasks.hideDownload`):
`ShellTasks` holds one download and one "update here" (which takes the front), so
an install can start beside it. "Open the page" from a finished update over a
finished download parks the result (`ShellTasks.leaveTask`, `downloadParked`)
instead of raising it and blocking the move; home offers it back
(`HomeViewModel.downloadResultWaiting`). Home shows an install or library update
running beside a hidden download, with the download on its own button
(`downloadBehind`) — not a priority that hides one of them.

**Permission to act is per resource, never `longTaskRunning`.** That flag is
"something is running" — for close, sleep and self-update; used as a permission it
blocked uploading reports during a plugin sync and installing Otzaria during a
library download (#148). `AppSession.mirrorBeingWritten` (pending components;
everything while preparing or sweeping) → `installsBlockedByDownload`,
`appInstallBlocked`, `libraryApplyBlocked`, `plugin*BlockedElsewhere`,
`reportsCollectBlocked`/`reportsUploadBlocked`, `downloadBlocked`; the flow asks
`blocksComponent` once its plan is known and again for a component that joins
late (§5.2 `downloadAll`). "Update here" re-reads them right before
it starts (`UpdateHereFlow.run(blocked:)`). Flags only gate buttons; the plugin
mirror is also claimed in `PluginsModuleController` itself, both ways: `sync`
refuses while a delivery, a delivery run (`deliverUpdates`, also between its
spaced deliveries), a saved copy, an export (`isReadingMirror`) or "update all" runs;
the download's own sync is then a plain component failure (`syncRefusal`, not the
store's error card). The readers
refuse while a sync runs or the session says the mirror is being
written (`mirrorWrittenElsewhere`, `syncBlockedElsewhere`). A delivery also refuses
during an export, and an export during a delivery run, so "update here" holds its
plugin stage while either runs, and "update all" waits for a run still going. The check is at the
call, so a file dialog that was open while the state changed cannot slip past it. A second
`deliver` of a plugin already being delivered joins that delivery (`_delivering` maps id to
its future): a set lost the claim when the first ended, and Otzaria got the file twice.

**Cancelling a download reverts only the components in progress.** "Cancel" (behind
the warning dialog) appears only while a download runs, and
`MirrorDownloadFlow.requestCancel` rides the `isCancelled` callback every layer
already takes, so it lands mid-asset. Components that finished stay, and so do the
online answers measured against them (`refreshAfterCancelledDownload(reverted:)`).
`MirrorDownloadUndo` snapshots every root of `AppSession.downloadMirrorDirs`
(per component) before the first byte; on cancel it reverts the roots of every
component that returned after the cancel — library and plugins run together —
(`revert(roots:)`): it deletes created files,
restores any rewritten `.json` manifest (a new `releases.json` over deleted assets
is a mirror pointing at nothing) and the `.resume`/`.segments` download state by
content, and truncates a resumed partial asset (and its `.seg-N` ranges) back to
its previous length so it stays resumable. Do **not** simplify this into deleting the
mirror — the ~1.5GB DB from an earlier run is exactly what must survive a cancel.
`mirror/apps` and `mirror/launcher` are deliberately outside the snapshot.
A root in which a captured file went missing is left in its new state: components
prune only after writing their manifest, so the old one would name deleted files.
Consumed `.seg-N` ranges keep their asset and current sidecars together when the
resume token still matches; truncating the assembled asset would discard old bytes.
If its identity cannot be checked, keep the current root rather than restore an old
manifest. A deleted `.segments` is restored only for assets whose ranges survived.
`rejected-split-archives.json` (`LibraryMirrorExporter.rejectedSplitsFileName`) at a
root is never deleted or restored, even in a root that did not exist at capture: it
records a verdict, not a download, and losing it re-downloads ~2GB of known-bad parts.
The exporter reads it best-effort — an unreadable record counts as empty.

**The mirror keeps the last ten releases, not the whole patch history**
(`LibraryMirrorExporter.recentReleases` / `defaultHistoryDepth`). The full history
reached several gigabytes. Ten releases cover a machine that updates occasionally;
anything older falls back to the full-DB route, always present in the mirror.

**"What's new" notes live in `mirror/library/changes/<tag>.md`, never under
`assets/`.** The exporter's `_pruneStaleAssets` and `MirrorJunkSweeper` delete
anything there that `releases.json` does not name, so notes there would vanish
on every download. `LibraryChangesNotes.syncMirror` fetches them after the
export (asset list only; 404 = not uploaded yet, retried next run) and never
fails the download; after an apply they go to Otzaria's
`pending_library_changes` (issue Otzaria/otzaria#1966).

**The mirror API index (`mirror/otzaria-mirror-api.json` + `mirror/api/`)
must never outlive the data it describes.** Otzaria updates its library from it
(`otzaria://library/update-from-mirror`), and the exporter rewrites assets
before `releases.json`, so a stale one offers files that changed under it.
`LibraryManager` deletes it before any export; `MirrorApiIndexWriter` writes it
last, deletes it on failure and records `library/releases.json`'s sha256 for
`isCurrent`, which the hand-off must call. See `library_manager/README.md`.

**Known limits of the mirror index, documented and not fixed.** A file over the
FAT32 4GB limit cannot be on the drive, so only what exists is published (a
split `.part-NNN` set is how a large segment fits). Only `plans[0]` of
`semantic.json` is published. Otzaria reads at most 300 releases of a list; the
writer writes them all. The hand-off stays centred on a pending DB update.

**Who installs the smart-search vectors is decided by the app's own
capabilities, never by a guess.** `semanticByOtzaria` is true only when just the
vectors are behind, an older installed set of the drive's family exists, consent
is granted and the capabilities file of *this exact build* declares
`semanticFromMirror >= 1`. Only a *completed* hand-off (DB update only, never
vectors alone) leaves them to Otzaria: no apply, and a note that it will try
(`semanticByOtzariaNote`). Every other path installs as before. The hand-off
needs `ensureMirrorApiIndexCurrent`, else the tool applies the update itself.

**What goes into the mirror is decided by how long the update will take on the
*offline* machine, not by which files are smaller.** A patch pays a full-database
hash scan **per chain** on top of the apply; the full route is one decompress.
v27 (September 2026) forced this: the library rewrote the DB end to end, its
patches came out at ~500MB each, and the mirror — which prefers keeping an existing
full DB — pulled **2.15GB** of them instead of a fresh 1.31GB full DB. The user paid
twice: an hour of downloading, then **64 minutes** of applying against ~2 minutes
for a swap. `ApplyTimeEstimate` (calibrated on measured runs) now estimates both
routes, and `LibraryMirrorExporter._dropSlowPatches` keeps a patch out when
applying **that one edge** already costs more than swapping the whole database;
whatever the drop turns into a dead end goes with it (`_dropUselessPatches`), old
full DB included.

- **It is a range, not "whichever is faster".** The patch route may be somewhat
  slower, because it saves ~1.3GB of download; it loses only when it is both more
  than twice as slow **and** at least ten minutes slower. Do not simplify back to a
  size comparison — an 8.5MB patch and a 585MB one start from the same fixed cost,
  which is what a size rule cannot see.
  **The ten minutes are widened by a download credit** (on the exporter side only —
  once both files are on the drive the download is sunk, so `OfflineLibraryUpdatePlanner`
  passes none): `isOutOfRange(..., savedDownloadBytes:)` adds
  `downloadSecondsPerMb` (0.5, ~2MB/s aggregate from GitHub) for every byte the
  patch route saves against the full DB (full size minus the patch route, floored at
  0). The v31→v32 patch (114MiB vs a 1.85GB full DB) used to survive by 24s, so a
  patch 4% larger was dropped and the user downloaded 1.73GB; with the credit
  patches up to ~250MiB stay. No saving means no credit — v27 (patches summing to
  2.15GB against a 1.31GB full DB) is still dropped, and so is an edge at or below
  the chosen carrier (`_dropSlowPatches(noCreditUpTo:)`): that DB ships anyway, and
  crediting it re-downloaded a dropped patch whenever an older carrier was reused.
  The fixed hash-scan cost (`stepFixedSeconds`) is paid **once per chain**,
  matching the applier (source hash only on the first step, target hash only on the
  last); intermediate steps pay a small `stepIntermediateSeconds` (60s — an
  estimate, not measured).
- **The verdict must be re-derivable, not remembered.** The first version measured
  only the cheapest single step into the latest version, so the decision survived in
  nothing but the deleted files; a month later an ordinary patch landed at the end
  of the chain, the measurement came back "in range", and the 585MB edge — with ten
  releases hanging below it — was downloaded again. Measuring the edge itself keeps
  a rejected edge rejected, with no state between runs and nothing to go stale.
- **A full mirror carries only edges the offline planner would pick.** Per-edge
  rules with a download credit kept edges that no machine ever uses: once the
  full DB is on the drive the planner compares without credit and by whole
  chain. On v37 that was 332MiB of 2.4GB (v32–v34 always took the full DB).
  It lives in the engine (`LibraryMirrorExporter._dropUnpickedPatches`,
  `Otzaria/otzaria_library_updater#45`): it prunes nothing if that would change
  any plan, the discovery result, or if a manifest failed. We keep no copy of it.
  The pre-click bound must include the unpruned fallback: local manifests cannot
  guarantee that the later online fetch succeeds (`mirrorDownloadBytesBound`).
  Personal and readable-schema downloads never prune.
- **Drop a mirror jump only when verified steps preserve its offline routes.**
  Overlapping v42 patches cost about 1.4 GB for a 252 MB update (#386).
  `MirrorReleasesClient` checks actual manifest compatibility, DB content hashes
  and planner outcomes for each full DB. Jumps readable on older schemas than
  the routes being compared stay. Ambiguous, personal and limited exports keep
  their jumps.
  The cheap size bound covers the unfiltered case. The exact probe shares the
  export filter and each export reuses its validated manifests.

**"Personal update" is the one setting that changes what a download brings.**
`AppSettings.personalUpdateMode` → `LibraryManager.personalUpdateMode` →
`LibraryMirrorExporter.export(fromVersion:)`: only the patches from the user's own
DB version upwards, and **no full DB** (`personalReleases`). Patch arcs that start
below that version are filtered here, in `MirrorReleasesClient`, since the engine
is not changed from this repo (#327). Personal mode exists because
carrying ~1.5GB to update a machine already at v20 is what users objected to (forum
post 33695). Four things hold it together:

- **Default off; asked once per drive.** Without the full DB the drive cannot
  serve a machine that has no Otzaria, and `fullDownloadFallback` is `null`.
  The first-run question (§5.9) or Settings sets it; `personalModeAsked`
  travels with the drive, and a drive already in the mode counts as answered.
- **A routine check never records the version.** `captureLocalDbVersion()`
  runs on a click, on "only my computer" answered where Otzaria is installed
  and the online check failed, or once via the drive's one-shot
  `personalAutoRegisterPending` (`AppSession.registerPendingMachine` after the
  startup check or "check now": same test, nobody registered; cleared by it or
  by "remove"). With no online check the home offers the button instead. Else
  the **online** machine's newer Otzaria would aim the download at v22 while
  the target sat at v20.
- **One record per machine, and the lowest wins**
  (`LibraryStateStore.knownDbVersions`, keyed by `currentMachineKey()`). Someone who
  clicks on two machines gets a download serving both; `applyUpdate` raises that
  machine's entry so a machine that catches up stops dragging the floor down.
  Recording replaces only this machine's own entries (its key, its legacy hostname
  key, and the old `host|<db path>` keys); another account on the same host keeps
  its record, because each account is its own library. Each write also stamps every
  entry's last-seen time in `knownDbVersionsSeen` (a separate map, so older launchers
  still read `knownDbVersions` as plain ints; an entry with no stamp is stamped when
  first seen). An entry not refreshed for 180 days (hostname-form keys, which orphan
  easily) or 365 days (machine-id keys) is ignored by `lowestKnownDbVersion` and
  pruned on the next write, so an orphan stops pinning the floor; a machine that
  sat idle that long re-registers with the button. Settings lists them
  (`knownDbVersionsNames`, a separate map) with "remove".
  **The stamps are a logical clock, never compared with the local clock.** Offline
  machines have no time sync and their clocks are often years off (dead CMOS
  battery), so a reader measures age against the newest stamp in the file, and a
  writer stamps `max(newest stamp, its own previous stamp + time elapsed on its own
  clock)`. The elapsed time comes from its previous local time in
  `knownDbVersionsLocalTime`, is clamped to 0..`maxClockStep` (30 days), and a writer
  with no previous record of its own takes the newest stamp as is. A constant clock
  offset therefore cancels out: a lagging clock never writes itself an expired stamp,
  and a fast clock never expires everyone else's records.
- **A machine that never registered is not a failed update.** The mirror is built
  for the registered machines' versions, so the *online* one — which only
  downloaded — has no route and the planner returns `blocked`; shown as a red
  "no continuous delta route", that is exactly what users reported as a broken
  library update. `LibraryModuleController` asks
  `LibraryManager.isRegisteredForPersonalUpdate()` first and reports
  `LibraryModuleStatus.personalTargetElsewhere` — an explanation with a way out,
  not an error. A registered machine still gets the real error.
- **"Nothing newer" does not touch the mirror.** `export` returns `false` and skips
  the manifest write *and* `_pruneStaleAssets` — otherwise an up-to-date machine
  would delete a perfectly good mirror.

**The apply-time rule runs in personal mode too, and it is the one thing that puts
a full DB there.** Skipping the full DB is the mode's entire saving, but skipping it
when the user's own chain costs far more — or when no chain reaches the latest
version — leaves them with the more expensive update. `export` runs the identical
decision with `fromVersion` set, so the route measured is **the user's actual
chain, every step of it**, instead of the per-edge verdict a mirror hands an unknown
machine; when it loses, the full DB is downloaded and the patches dropped. Hence a
release shipping **only** a full DB is no longer invisible to personal mode (it used
to be filtered out while the mode reported "up to date"), and the "turn personal
update off and download again" message now fires only at a real dead end. Its
home bound (`personalDownloadBytesBound`) is the patches alone only when held,
appliable manifests prove they win; otherwise the larger of the two routes.

**Download only a library a usable Otzaria installer on the drive reads.**
The exporter's schema limit covers full DBs, not patches (2026-10), so filter
both before export. Keep a newer mirror only when its complete route still
serves the installer with the asset identities the exporter would use.
Vectors follow the offline planner's content; ambiguity stays unknown, and
saved decisions expire with the installer, online list or mirror.
`ReadableReleasesClient`, `LibraryManager`; details: `library_manager/README.md`.

**Only the patches are per-release; `seforim.db.zst` is downloaded once**, from the
highest version carrying one — the only full-DB asset `OfflineLibraryUpdateDiscovery` ever
selects offline, so a copy per release meant ~7.5GB nothing would read. After a
successful download, anything under `assets/` missing from the new manifest is
deleted (`_pruneStaleAssets`); the `.resume` sidecars of assets that *are* in it
survive, since they let a re-run skip a completed download.

**Every successful download ends with one sweep of the whole mirror**
(`MirrorJunkSweeper`, called from `AppSession.downloadAll`). Each component already
prunes itself, but only inside a download that brought it something: a skipped
component, or an `export` that returned `false`, prunes nothing — which is how a
drive ended up carrying full DBs of v20 *and* v21, and 5GB after a version bump.
A manifest that cannot be read means skipping that area, an empty keep-set being
"delete everything"; the sweep does not run after a failed download (assets the
manifest does not know yet); and `mirror/apps` and `otzaria-app/` are never
touched. It is silent by design — the freed bytes go to the log only. It is not
awaited, but the next `downloadAll` and every launcher download wait for it
(`MirrorDownloadFlow.pendingSweep`): a launcher tag directory not yet named in
`latest-release.json` is junk to it — re-checked after the mirror check, since a
sweep can start while it waits. The other way round holds too: the sweep is
skipped while anyone else uses the mirror (`MirrorDownloadHost.mirrorInUse`: a
launcher download, "update here", an install here, a plugin sync, export or any
delivery). That is
what lets the two downloads run together.

**A re-run does not re-hash an asset it already proved.** Skipping the download
is not skipping the check: on the `alreadyComplete` path `downloadToFile` read
~1.5GB off the flash drive to verify `expectedSha256` — a minute per press of
*download*. The sidecar's third line carries `sha256|size|mtime`, written when
a verification passes; a complete asset whose mark still matches skips the
hash. Do **not** make it "the file is there, trust it": the skip decision
(`_isCompleteOnDisk`) is size-only on purpose; the mark makes it safe.
Verification must stay on the **online** machine, the only place a corrupt
asset can be re-fetched. The offline install deletes a drive file failing its
sha256 — smart search at once (2026-11-03), `LibraryUpdateApplier` after a
second full read (#249: one bad USB read must not cost 1.5GB) — since the
online check (`_mirrorDownloadIncomplete`) is size-only and only a missing file
starts the download; a read-only drive keeps it.

**The Otzaria installer cache keeps the same mark.** `ensureAssetCached` read the
whole cached installer on every online sync; a `<asset>.verified` sidecar
(`sha256|size|mtime`, written after a passing download or hash) now skips it, and
a changed size or mtime re-hashes, and `MirrorJunkSweeper` keeps it. The
install-time check still reads the file: the offline machine has no other way
to catch a corrupt drive.
`OtzariaInstaller.sha256OfFile` is the hash hook (pure Dart in tests, native
`Sha256Stream` in an isolate from the launcher's `main`).

**Downloads are parallel *across files*; *within* a file only where the server
honours `Range`.** Issue #17 asked for a download accelerator, but GitHub's release
CDN (`release-assets.githubusercontent.com`, an Azure Blob SAS behind a proxy)
**strips `Range`**: it answers `200` with the full body to every `Range` — and
`x-ms-range` — while still advertising `Accept-Ranges: bytes` (verified five ways,
August 2026). On 2026-10-29, behind NetFree, it answered `206` to every client and
range, so this varies by network and time — probe, never assume. What the CDN
*does* throttle is each connection separately: ~0.7MB/s on one against ~2.1MB/s
aggregate on four. `PatchDownloader` splits a file of 64MB or more into ranges
only after a probe gets `206`, and falls back to one connection on `200`; its
`<dest>.segments`/`.seg-N` side files are unfinished download state, removed
on success. **Keep every `.lock` file and its parent directories**, even outside
the manifest: the downloader holds a SQLite lock on that inode, and unlinking it
lets another writer bypass the lock. `MirrorJunkSweeper`, `MirrorDownloadUndo`
and semantic generation pruning preserve them without restoring their contents.
Every downloader on the shared scheduler takes at most `connectionsPerFile`
(`download_connections.dart`), the exporter's share of its eight-connection cap.

**Do not raise connections or switch to curl on the #149 evidence; a slow
write target gets one.** #149 was not reproduced (cause unproven). A ranged
download writes each range to `.seg-N`, then appends (1.5x/1.75x bytes) — the
bottleneck on a USB stick (~3MB/s). `connectionsForDir`
(`download_connections.dart`) probes ~1.5s (`driveWriteSpeed`, cached) only on
a Windows `DRIVE_REMOVABLE` drive; under 10MiB/s or a failed probe gives one
connection. Only valid split state of that asset preserves its split; orphan
state or another asset's state does not. Probe completion awaits file closure.
See `otzaria_downloads/README.md`.

`DownloadScheduler` (`seforim_library_updater`, exported) is that pool, and it
is a **shared semaphore on purpose**: `LibraryManager` hands the same instance to
`LibraryMirrorExporter` and `CompanionAssetsMirror` and runs them concurrently (the
~509MB of companions used to queue behind the ~1.55GB DB), so the two stages
together never run more than four files at once. The smart-search sync
(`SemanticSearchAssets.sync`) runs after both on the same instance, models and
vector parts biggest-first, deducts files already complete in the generation
through `slot(existingBytes:)` before its `announce()`, and reports into an outer
`slot()` reserved **before** either exporter starts. Until smart search plans,
the total stays unknown; adding its slot later caused 100% → 70% (#156).
An export that returns "up to date" without reporting gets a zero total, as does
smart search skipped before planning. `plugins_manager` cannot depend on
`seforim_library_updater` (pure Dart vs. Flutter) and carries its own 40-line
`runPooled`; keep them in step conceptually, without a cross-package dependency. Three
load-bearing consequences:

- **The biggest asset starts first** (`jobs.sort` by size, descending) — with the
  ~1.55GB DB last, every other connection idles while it runs alone.
- **The byte counter is one aggregate** (`ByteProgressAggregator`), since in
  parallel there is no "current file". Each download gets a `slot()` that only moves
  **up**: an already-complete asset reports its full size and then re-hashes from
  zero on the same sink, which without the high-water mark dropped the bar.
  `LibraryModuleController` must therefore **not** null the byte fields on
  `onStage` — that blanks a bar which is in fact advancing.
- **The target is known before the first byte.** Both aggregators plan their total
  up front and `announce()` it, and bytes already complete on disk are deducted
  through `slot(existingBytes:)` — not by `markExisting` when the job reaches the
  queue, which in four-way parallelism is minutes in. That is why
  `CompanionAssetsMirror.sync` resolves all three assets (`_plan*`) before it
  downloads any. Without it the total appeared late and moved, and
  `downloadProgress` measured in assets meanwhile: two rulers, swapping mid-
  download. It is **volume only** — `null` while the byte total is unknown or
  zero, never an asset count: a count that reached 90% was carried into the
  bar after the bytes arrived, and the screen showed files, not volume.
  Verification bytes are **not** download bytes — `onVerifyProgress` feeds
  the stage text (`exportVerifying`), never the meter.
- **Home and the download screen read one meter.** Each computed its own
  number (one component vs. weighted overall), so they disagreed. `AppShell`
  owns one `DownloadOverallMeter` per `ShellTasks.downloadRunId` (not per
  build: a peak would carry into the next download) and passes it to
  `DownloadTaskView` and `HomeTaskProgress.downloadOverall`. Plugins still
  report a file count (`syncProgress`); they have no byte progress yet.
- **A failed task stops new ones but still awaits the running ones** before
  rethrowing; a download left running in the background keeps writing into the
  mirror after `MirrorDownloadUndo` has cleaned it.

**The app downloads first; then library and plugins run together**
(`MirrorDownloadFlow._downloadAll`, `Future.wait` over their own roots). Both read
the installer the app step brings — the library's readable schema, the plugins'
compatible versions — so the app cannot join them. A full drive stops what has not
started yet (the store app after plugins), never what already runs; a throw still
awaits the other branch. The progress screen shows `runningComponents` together.
`OtzariaAppMirror.sync` downloads the Latest installers serially.

**Downloads to a removable drive are written behind, by one sticky writer**
(`WriteBehindPool` in `otzaria_downloads`, entered through
`AppSession._throughDriveWrites`). HTTPS chunks average ~5KB and each switch
between files costs a slow stick about a second: the same 417MiB took 182–187s
direct and 124–140s through the pool. Do not preallocate the file or download
one file at a time instead — both measured worse. Only `File.open` is wrapped.
Cancel and close call `abandonPending`: sticky until the next run
(`resumeWrites`), it drops every queued byte with no exemption for a handle
already closing, fails later opens, and makes deletes of wrapped paths no-ops —
the engine deletes a file whose close failed, losing the on-drive prefix.
`confirmClose` shows a closing layer and logs dropped bytes and stage times.
Details: `otzaria_downloads/README.md`.

**A split full DB downloads its parts to local scratch, and what a cancel
leaves there is its resume point.** The join used to read ~2GB back off the
stick and rewrite it (512MB DB: 605.8s → 305.7s, 1024 → 512MB written).
`choosePartsScratchDir` picks `<temp>/OtzariaOfflineUpdate/library-parts` only
for a removable mirror with 3GiB free *after* `WriteBehindPool.maxPendingBytes`
(its spill shares that disk). Scratch is outside `MirrorDownloadUndo`'s roots,
so a cancel keeps the parts; `sweepStalePartsScratch` (start) deletes entries
idle for a week.

**Heavy work runs at below-normal CPU priority, never in background mode.**
Downloads, hashing and zstd made the whole computer sluggish (#281).
`PROCESS_MODE_BACKGROUND_BEGIN` trims the working set to ~32MB, which a
multi-GB SQLite apply turns into constant page faults, so `BackgroundPriority`
uses `BELOW_NORMAL_PRIORITY_CLASS`, one lease from `AppSession`. Windows passes
that class to a child, so every launch of a program the user keeps goes through
`aroundChildStart` (`otzaria_downloads`), which lifts it; route new launches too.

**Defender full packages download only for a newer base or engine.**
Microsoft republishes ~220 MB files 1–5 times daily, while bases roll every
2–6 weeks (#305, measured 2026-12-12). `DefenderMirror.sync` waits for
`defenderRefreshDays`, using the full package's base/engine for small deltas;
a full-package response freezes deltas until the next full download.
`DefenderVerifier` checks MZ and offline `WinVerifyTrust` before execution;
success requires a registry re-read. `isDue` waits for metadata (§5.9).

### 5.3 State that travels on the drive

State files live in `OtzariaData/`, i.e. on the drive, so anything recorded on one
machine arrives on every machine the drive reaches. The rule: **a fact about a
machine is keyed by that machine; a fact about the program is not.**

**`otzaria_install_state.json` is never trusted as-is.** `checkForUpdate` used to
accept it verbatim, which is why the launcher announced "Otzaria is up to date" on
two machines that had none (issue #19) and `launch()` ran a path that did not exist.
`OtzariaManager._verifyStoredState` checks that `launchPath` still exists *here* — a
**file** on Windows, an `.app` **directory** on macOS, hence
`FileSystemEntity.typeSync` and not `File.existsSync` — and re-reads the version off
the executable. The file is **not** deleted: it may be valid on the machine the
drive returns to.

**An absolute path in `library_state.json` is per-machine.** `customDbPath` was one
global record, so a drive that installed a library under the account `user` arrived
at the next machine still pointing at `C:\Users\user\AppData\Roaming\otzaria\books`;
a standard account cannot create a folder under `C:\Users`, so
`applyFullDownload`'s `createSync(recursive: true)` failed and the only way out was
picking a location by hand (issue #23). `LibraryStateStore` keys it under
`currentMachineKey()` — a machine digest **and** the account name, since two
accounts are two `%APPDATA%` roots. The digest is a truncated SHA-256 of
`MachineGuid` (Windows) or `/etc/machine-id` (Linux) together with the hostname,
and of `IOPlatformUUID` alone on macOS. The hostname is left out on macOS because
it hands out DHCP hostnames, and a key that changes orphans the old record; it is
kept in on Windows and Linux because machines cloned from one image without sysprep
share `MachineGuid` / `machine-id`, and often the account name too, so the id alone
would merge a whole lab into one record. When no id can be read the key falls
back to the hostname. Records under the legacy `hostname|account` key are still read
and are moved to the new key on the next write — only while the hostname is
unchanged; a legacy record whose hostname already changed is left to the
`knownDbVersionsSeen` expiry (§ "lowest wins" above). A legacy global record is honoured
only when it is absolute *for this platform*, its parent exists here, and it is not
inside the drive's data folder — `LibraryStateStore` gets that folder as `dataDir`
explicitly, because the state file itself lives in `<dataDir>/logs`, so its parent
is not the data folder. This repairs drives in the field without discarding the
choice on the machine that wrote it.

**The applied release tag is per machine too** (`appliedReleases`, keyed the same
way — see §5.4). The legacy global field is ignored on read and deleted on write.

**The data folder is not configurable, and that is load-bearing.** `AppPaths`
resolves it next to the executable and `AppSettings` has **no path fields at all**.
Adding one back (an "advanced" data-dir setting, a USB target picker, an
`otzariaInstallPath`) breaks the premise that the drive carries everything.
`AppPaths.stateDir` is not a way around it: not user-visible, differs from `dataDir`
only when the drive refuses writes, and the mirror never moves off the drive.

**On macOS the folder goes next to the `.app` bundle, not inside `Contents/MacOS`**
(`AppPaths.executableRoot` climbs out of the bundle) — a folder inside the bundle is
invisible in Finder **and** is destroyed by the self-update, which replaces the whole
bundle. `LauncherInstallLayout._resolveMacOS` and `LauncherSelfInstaller` both assume
it. When the drive refuses writes, the machine-local state dir is
`~/Library/Application Support/`; `XDG_DATA_HOME` and `~/.local` are a Linux
convention and hide it from a Mac user.

**Save each locked drive's FAQ and source digest together in one local file.**
With one machine-wide copy, switching drives could erase a local edit. A
separate digest write could fail while the copy succeeded, causing the same
loss on restart. Hash the valid source contents instead of trusting FAT32
timestamps (#289). `FaqStore` uses `logs/faq/`, keyed by volume and relative
path when possible.

### 5.4 Updating the library (the offline machine)

**Smart search must be installed into Otzaria's active model and vector set.**
Staging in `semantic-import` left a manual install step (2026-10-06).
The model goes beside the DB; the vector root is `dirname(key-library-path)`,
which differs from the DB's parent when a library folder name is set.
`SemanticSearchAssets`, `LibraryManager.resolveSemanticVectorsRoot`, and
`OtzariaSettingsWriter.finishSemanticInstall` install and enable the data.

**Verify every source file before changing the live smart-search installation.**
Deferring verification in #286 left model files after a corrupt base and
applied the first delta before rejecting a later one. For a compressed base on
a removable drive, `SemanticSearchAssets` can verify while copying to local
scratch, so the ~1.8GB archive is read from the drive once. With insufficient
scratch space it verifies and installs directly from the drive.

**Smart search follows a model catalogue, not a generation table; never
default an unproven state to "installed" or "up to date".**
Round2 data was reported "up to date" for a QA491 app (2026-11-03). The model
comes from `mirror/semantic/semantic-model-catalog.json`: a higher `revision`
replaces it only after the sync it drives succeeded. `SemanticSearchAssets.assess`
answers. `cleanSemanticLegacyLeftovers` runs only once the drive holds that
model; its other guards are in `library_manager/README.md`.

**A drive holds one smart-search base for the catalogue's recommended model.**
A drive reached 5.2GB of a 1.8GB feature (#265) by downloading a base per
generation and capability. There is no fleet or delta chain now: one windows
base per library tag, and `pruneOldGenerations` keeps only the current tag. With no
release for the library tag, the newest older one is used; its tag is the vectors'.
`semantic_catalog_download_test.dart`.

**Which vectors a drive carries follows the catalogue at each carried
Otzaria release's build commit, never a switch or a version number.**
A `-keyed-` prefix there means that Otzaria's engine installs the set itself
from `otzaria-mirror-api.json`: this tool downloads and lists it, and never
puts `.oxv` vectors into such an app (`KeyedVectorsMirror`). The old set goes only
when no carried app reads it, and before the new one only if that is what makes
room. A failed lookup (503, 403, a filter's page, or its 404 for the raw host: only
the API's 404 means "no catalogue") is unknown, never "the old set": it moves
nothing and is reported. Engine rules: `test/support/engine_mirror_reader.dart`.

**A markerless model folder may be repaired only when its pinned identity
and file names are recognized.**
Issue #136 (2026-10-28) got stuck before repair because a known partial model
lacked the launcher's marker. Require the configured `model.json` SHA and
only regular files with known model names; never extend this to vectors.
`SemanticSearchAssets._ensureOwnedDirectory`, `semantic_catalog_download_test.dart`.

**Smart-search consent is a dialog on "update this computer", once per
machine.** As a home notice it went unnoticed (maintainer, 2026-10). Unanswered
smart search alone is a library "here" item (`semanticOnlyHere`), else it never
asks; `UpdateHereFlow.run` asks first with Otzaria installed; the after-app
library stage asks (`_askConsent`) if smart search only became pending then,
even a first install. "Back" records nothing; an answer (or a server-blocked
key) goes to `NoticesSeenStore` in `stateFilesDir`, written after
`_ensureClosed`, then `checkForUpdate(fresh: true)`. Settings only enables:
Otzaria's `revoke()` also purges its queue. Not behind safer mode: no launcher
setting changes.

**The offline machine picks the fastest route it has, and that route can be the full
database.** `OfflineLibraryUpdatePlanner` used to take the delta chain whenever it reached
at least as high as the full route — but by then both assets sit on the drive, so
the only thing left to compare is how long the user waits. On the *same* target
version the `ApplyTimeEstimate` range decides and a far-slower chain loses
(`planFullDbFasterThanPatches` says so on screen); a chain reaching *higher* still
wins — freshness before speed — and with no full DB in the mirror there is nothing to
compare, so the chain stands. A local DB that is not on the mirrored chain lands on
`LibraryUpdatePlanKind.blocked` with a reason (`_fullOrBlocked` → `planNoFullDbEither`).

**DB location is discovered, not assumed — and Otzaria's own setting wins.**
`LibraryDbLocator` checks, in order: **Otzaria's settings** (`key-library-path` +
`key-library-folder-name` from its `app_preferences` Hive box, exactly like
`DatabaseConstants.getDatabasePath`), then its `library_database_path.txt` and
the `libraryDbPath` of `otzaria_capabilities.json`; only then a path we saved
ourselves (it used to come first, so a library moved inside Otzaria kept
updating the stale copy) — unless the user picked it explicitly in OU
(`saveCustomDbPath(explicit: true)`), which goes first, also for
`resolveInstallDbPath`; a library bundled by a legacy FULL install; `%APPDATA%\otzaria\books\`,
`%ProgramData%\otzaria\books\` (Windows) or
`~/Library/Application Support/otzaria/books/` and the system-wide equivalent
(macOS); finally `C:\אוצריא\`. Nothing found → `null`, and the UI must ask. Do not
hardcode a path — a previous confident claim about the "real" location was wrong,
and skipping Otzaria's setting silently updated the wrong file for anyone who had
moved their library. **The Hive box is read from a copy in a temp dir**
(`OtzariaSettingsReader`): opening it in place creates a lock file inside Otzaria's
folder and clashes with a running Otzaria; any failure returns `null` and the search
continues. Every box access queues on the static `runExclusively`, whose futures are
made in `Zone.root`: one born in a test's fake-time zone hung every later read in the
isolate (2026-10-30, the self-update test waiting on search feedback).

**Otzaria does not look in its own default — a fresh install must be written into
its settings.** `DatabaseConstants.getDatabasePath` falls back to `'.'` when
`key-library-path` is empty; `getDefaultLibraryPath` is only used by *its* own
download screen. A library we installed at the platform default was therefore
invisible to it (forum post 39342). `OtzariaSettingsWriter.pointLibraryAt` writes
the library location only after a **fresh** install: the box is
opened in place (there is no other way), `key-library-path` is set to the DB's
folder with an empty `key-library-folder-name` — exactly what `EmptyLibraryBloc`
writes — when the setting is empty, **or** when it points at a reachable folder
that holds no `seforim.db` (Otzaria wrote its own default while a long install
was running). A value that points at an existing library, a relative path, or a
folder whose parent is missing (unplugged drive) is the user's choice and is
never overwritten. A failure makes `_pointOtzariaAtFreshDb` return a reason:
`applyUpdate` passes it to `onLibraryLocationFailure` (logged by the launcher),
then calls `onLibraryLocationNotSet`, and the UI tells the user to point Otzaria
at the folder. Reading stays copy-only — do not turn the reader into an in-place open.
The writer also records smart-search consent only after its explicit dialog;
the same Hive safeguards below apply (`grantSearchFeedbackConsent`).
Five things make that in-place open safe, and each one is a bug that the review
of this feature caught before it shipped:

- **`crashRecovery: false`.** Hive's default is to "recover" a box it cannot
  parse by **truncating the file in place**, before a single byte of ours is
  written — on the user's live settings. The reader does not care (it works on a
  copy); here it would silently discard everything Otzaria ever saved. A box that
  does not open cleanly must throw and we give up.
- **Otzaria must be closed**, re-checked with `OtzariaProcessGuard` immediately
  before the write, not just at the start of the long update. Opening in place
  takes an exclusive lock on `app_preferences.lock` inside Otzaria's folder, and
  a failed attempt rewrites — on macOS, deletes — the lock file of a running
  Otzaria.
- **Verify `box.path`.** `Hive.openBox` resolves an already-open box **by name
  alone** and ignores the `path` argument, so a box left open on another root
  hands you the wrong install to write to.
- **One `putAll`, not two `put`s.** A crash between them leaves a new
  `key-library-path` beside a stale `key-library-folder-name`, i.e. a DB path
  that does not exist.
- **The settings root is `otzariaSettingsRoot`, never `otzariaDataRoots.first`.**
  With `%APPDATA%` missing, the first read root is `%ProgramData%` — a place
  Otzaria never reads settings from, so the write would vanish and still report
  success.

**An admin install defaults to `%ProgramData%`, not `%APPDATA%`.**
`LibraryDbLocator.isSystemInstall` mirrors `AppPaths.isWindowsSystemInstall`
(`system_install.marker` next to the exe, or an exe under `Program Files`;
portable never counts) and flips the order of the two Windows defaults. Getting
this wrong installs into a folder Otzaria does not search, with no warning —
`isKnownToOtzaria` considers both defaults known.

**A fresh install lands in those same places — never in the launcher's own folder.**
`resolveInstallDbPath()` answers "where does a *new* library go": the user's own
choice if there is one (**even when the file does not exist yet** — in a fresh
install that path is the *target*, so `resolveDbPath`'s existence check would be
wrong), otherwise Otzaria's setting, otherwise the platform default.
`checkForUpdate` used to point at `<dataDir>/library/seforim.db`, which for a
launcher on a USB drive installed the ~5.5GB library **onto the drive**; `<dataDir>`
survives only as the last-resort fallback. `isKnownToOtzaria(dbPath)` is the inverse
question — will Otzaria find this file by itself? A `false` makes `LibraryScreen`
demand explicit confirmation: any location is allowed, but only after a dialog
saying the user must point Otzaria's own library-location setting at it.

**Portable Otzaria moves everything.** A `portable.marker` next to Otzaria's
executable puts its whole data root in `otzaria_data` beside it. Detecting that needs
Otzaria's launch path, which is why `AppSession.checkAll()` runs the app module's check
**before** the library module's, sequentially.

**Never install a DB schema the installed Otzaria cannot read.** Otzaria reads
schema 6 only from 0.9.98; the mirror carries both, and OU picked the newest.
`ReadableSchemaRoute` limits the full DB and the delta edges to
`OtzariaCapabilities.resolveReadableDbSchema` (C1 `readableDbSchemaVersion`
unless its `exePath` is another exe, else the app-version table); nothing
compatible is `blocked` with "update Otzaria first", and `AutoInstallFlow` installs the app before the library.

**An apply holds Otzaria's single-instance mutexes (Windows).** Otzaria checks
`OtzariaAppSingleInstance` — a portable copy `OtzariaAppSingleInstance-<FNV-1a
64 of its lower-cased data root>` — before touching the DB and exits, so its
recovery cannot clear our `.applying` mid-apply. We hold both names
(`OtzariaInstanceLock.mutexNamesFor`; vectors shared with `main.cpp`), and
"launch Otzaria" is disabled meanwhile. Not a SQLite lock: `PatchApplier` opens
its own connection.

**Tests never see the real Otzaria data roots.** A test once installed a
dictionary into the developer's real `%APPDATA%\otzaria\books`, and launcher tests
read its real `otzaria_capabilities.json`. `LibraryDbLocator`,
`InstalledPluginsScanner` and `OtzariaManager` each have `sandboxForTests`: the
default environment points into a temp dir and any touch of a real root throws.
`flutter_test_config.dart` (`library_manager`, `launcher_app`) calls those the
package reaches; pure-Dart tests call `sandboxRealDataRoot()` in `main`.

**There is no backup of `seforim.db`, and no setting for one.**
`OfflineLibraryDbRecoveryService` writes a marker (`<db>.applying`) and nothing else. A
second ~1GB copy doubles what the drive must hold while adding no real safety: the
delta route is one SQLite transaction that rolls itself back, and the full route
extracts to `<db>.new`, verifies it (`quick_check` + version), and only then swaps.
Do not reintroduce a copy-before-apply step or a `backupsToKeep` setting.

**The full-download route streams; it must never decompress in memory again.** It
used to hold ~1.1GB as a `Uint8List`, plus a second copy when that was sent to an
isolate to be written. It is now download → file, `ZstdFileDecompressor` →
`<db>.new`, then rename. Its read and write buffers are 2MiB (libzstd's ~128KB
defaults cost tens of thousands of awaited file round-trips on a multi-GB DB);
the stream and both digests are independent of buffer size, and cancellation is
checked once per buffer.

**`PRAGMA quick_check` on that route stays, and it is not redundant.** It costs a
measured 111s, and "the sha256 of the compressed asset already proves it" is
false: there is **no** sha256 on the extracted ~7.4GB. Only patches carry
`uncompressedSha256`; a full-DB release ships no manifest at all, just
`ReleaseAsset.digest` of the compressed file — and `_sha256FromDigest` returns
`null` when even that is missing or not in `sha256:` form. So `quick_check` is the
only end-to-end check on the file as written, catching exactly what libzstd cannot:
a disk-write fault. Otzaria's own `applyFullDownload` does the same thing. Buying
the 111s back means asking `Otzaria/SeforimLibrary` to publish
`uncompressedSha256` for the full-DB asset (native sha256 over 7.4GB is ~5s, and
it also catches a single changed byte) — a producer-side request, not a change
here.

**Only `<` counts as a size mismatch after extraction.** The bytes written are
compared against the zstd frame's declared size, which guards the file *as it
landed on disk* (an antivirus that truncated it, a removable filesystem that lied
about success). It must not be `!=`: `contentSizeOf` reads the first frame only,
so a multi-frame archive legitimately produces more. A test pins the distinction.

**The swap is two renames, not delete-then-rename.** `<db>` → `<db>.old`,
`<db>.new` → `<db>`, then delete `<db>.old`. A rename costs nothing and needs no
extra space, and it removes the window in which *no* database exists — an
interrupted `deleteSync` + `renameSync` left the user with no library and an orphaned
`<db>.new` the locator could not find, since it only looks for `seforim.db`. If the
second rename fails the first is rolled back. For the same reason `-wal` / `-shm`
are deleted only *after* the swap: they belong to the old DB, and deleting them
earlier would discard committed transactions from a hot journal if the swap failed.
**The process guard runs again immediately before the swap** — the download and
decompression take many minutes, and on macOS `unlink` on an open file succeeds.

**A DB update can ship without a version bump.** SeforimLibrary sometimes
re-publishes a corrected `seforim.db.zst` under the same `db_version`, which the
version comparison reads as "up to date". `OfflineLibraryUpdatePlanner` therefore also
compares the applied release tag (`LibraryStateStore.loadAppliedRelease()`) — but
only when that tag is *known*: a DB not installed by this launcher has none, and
guessing would offer a ~1GB download on every launch. Two traps, both once live:

- The tag must be `OfflineLibraryDiscoveryResult.latestContentTag`, the newest release —
  **not** `fullDbReleaseTag`, the release that happens to carry `seforim.db.zst`. A
  patches-only release is the newest while the full DB stays on an older tag, so
  recording the carrier told every up-to-date machine "the content changed" and
  offered ~1.4GB — printed as *"the DB will be updated from version 22 to version 22"*.
- The record is **per machine and carries the `db_version` it was written for**. A
  global tag travelled with the drive, so one machine's tag was compared against
  another machine's DB, and a DB that Otzaria updated by itself kept a tag from a
  version it no longer held.

**The library update is not just `seforim.db`.** Otzaria refreshes three companion
files from the network on every update (`CompanionAssetsService`): the Talmud Bavli
PDFs, the otzar-HB catalog and the fuzzy-search dictionary. An offline machine has no
network, so they ride in `mirror/companions/` and `CompanionAssetsInstaller` writes
them right after the DB — same targets, same version markers, same best-effort
semantics (one failing item never fails the others or the DB update that succeeded).
Sources and markers are tabulated in `library_manager/README.md`.

**A version marker is not the content it stands for — and the completeness check
must never err towards "incomplete".** The Talmud predicate asked only for
`תלמוד בבלי/.version`, so a folder left holding one PDF of the whole Shas read as
up to date forever (issue #33). It now also weighs the folder, against our
`.version.contents` spec or, lacking one, a deliberately crude floor. Erring the
other way is worse than the bug it fixes: "incomplete" means offering a ~450MB
re-extract on every launch. Both rules and their traps are in
`library_manager/README.md`; `CompanionAssetsInstaller._talmudContentsComplete`.

**The Talmud staging copy overlaps its flushes and commits after the last one.**
Flushing each of thousands of PDFs one after another dominated the stage, so
`copyCompanionFiles` keeps 8 in flight. `commitCompanionInstall` still runs only
after the call returns, i.e. with every staged file flushed and closed; the first
failure stops new starts and the running ones clean up before it is rethrown.
An old subdirectory file at a path the archive rewrites is not copied first.
Each companion and smart-search sub-stage logs `שלב התקנה: … נמשך Ns` through
`installTimingSink`, which the launcher points at `AppLogger`.

**A DB updated from outside leaves Otzaria's search index stale, and the fix is a
deep link — not a file.** Otzaria re-indexes exactly the books `PatchApplier` reports
in `booksTouched` (or runs `ReconcileIndex` after a full download); neither runs when
*we* write the DB, and startup indexing only adds *new* books, so search in a changed
book returns old content. We asked the developers to read a file; what they shipped
instead (`dev`, `78f395f3`, [issue #734](https://github.com/Otzaria/otzaria/issues/734)) is
**`otzaria://library/reindex`** — parameterless, reloads the catalogue and runs
`StartIndexing` + `ReconcileIndex` even when their "auto index update" setting is off.
Three things about our half:

- **`.otzaria-external-update.json` is also our pending marker.** Otzaria reads
  it too (contract C5): `booksTouched` after a delta, `fullReconcile: true` and
  no `booksTouched` after a full DB. `applyUpdate` writes it next to the DB, it survives restarts,
  `pendingReindexRequest()` reads it, and `clearReindexRequest()` deletes it **only
  after the request was delivered** — clearing it on the *offer* or on a failed
  launch leaves the index on old content with nobody aware. Hence
  `onLaunchUriDelivered` fires after `launch()` returns.
- **The link is handed to the detected executable as an argument**
  (`otzaria.exe <url>`, `open -a` on macOS), not to the OS protocol handler — a
  portable install never registers the scheme. A running instance receives it through
  Otzaria's single-instance forwarding. `OtzariaModuleController` takes an injectable
  `OtzariaLauncher`: without that seam, any test touching `launch()` starts the real
  Otzaria on the machine running the suite.
- **Every normal "launch Otzaria" carries a pending request along** — a user who
  opens Otzaria from a desktop shortcut never delivers it, and that gap is the
  accepted cost of a link-based fix. Closing it from our side is not an option:
  `booksDone` and the tantivy index are Otzaria's internal structures, and writing
  into them from outside bypasses its mechanism exactly as unpacking an
  `.otzplugin` by hand bypasses the plugin registry.

**A DB update handed to Otzaria (`library/update-from-mirror`) is Otzaria's
until a final line: no apply, download, or close of Otzaria meanwhile.** It
writes `completed` before its own re-indexing ends, so nothing closes Otzaria
after it (companions and smart search wait for the next run) and no
`.otzaria-external-update.json` is written; a missing line is never success.
Non-final `source_released` frees the drive (`deriveDriveNotice`) until a
later `waiting_for_user`. The pending request survives a closed tool
(`LibraryHandoffStore`). `updateViaOtzaria`, `UpdateHereFlow._handOff`.

### 5.5 The Otzaria app: detect, install, version

**Only GitHub Latest is an Otzaria update target.**
`OtzariaReleaseClient.fetchLatestRelease` requests `/releases/latest`; a plain
release elsewhere in the list is not eligible. There is one installer per
platform/architecture and no user-selectable channel. App mirror schema 3 and
launcher mirror schema 2 record `source: github-latest` per platform. Older
metadata must be refreshed online before it can install; reading it preserves
all files. Offline installation uses that last verified selection without network.

**Version strings need normalizing before comparison.** An installed build reports
`0.9.96` while the tag is `0.9.96+736`; `OtzariaUpdateCheckResult` strips a leading
`v` and everything after `+`. Without it every launch saw a phantom update and
re-downloaded ~73MB.

**A build suffix alone is not an update.** Compare numeric application versions,
including hotfixes, while ignoring `+build` for the installation offer. Keep the
full tag for cached files, hashes, release notes and architecture selection.
An installed version newer than the mirrored target is never downgraded.

**The FULL package is gone; a first install runs the app wizard, then the
library.** `otzaria-<ver>-windows-full.exe` duplicated the ~1.5GB library
already on the drive, for one saved click. `UpdateHereFlow`
(`flows/update_here_flow.dart`) installs both when `otzaria.currentVersion ==
null && library.isFreshInstall`, never plugins. An update runs library, app,
plugins; a library awaiting the app (`awaitsOtzariaUpdate`) runs after it,
behind a fresh recheck. While a download holds the app, home and flow leave
it out and the library stage is `skipped` with `libraryAwaitsApp`.

- **"Try again" reruns the request that failed, not what home shows now.** The
  task keeps its `UpdateHereRequest` (items, `reinstallApp`, `fullLibrary`) and
  `AppSession.retryUpdateHere` → `UpdateHereFlow.retry` runs that request. The
  exception: after the post-wizard library recheck failed (`recheckLibrary`),
  retry skips the app and only rechecks the library. Wiring the button to
  home's `hereItems` turned a failed full-library or reinstall run into a
  partial update, or into a button that did nothing.

- **App first, never the library first.** Where the DB goes follows what the
  wizard chose: a portable install keeps it beside the exe, an ordinary one
  under `%APPDATA%`. Before the wizard there is no exe for `LibraryDbLocator`
  to hang the portable-marker branch on, so the target would be a guess — and
  whoever picked "portable" would get 1.5GB where Otzaria never looks. Hence
  the `library.checkForUpdate()` between the two halves. A system-wide install
  cannot arise here: `otzaria.iss` sets `PrivilegesRequired=lowest` with
  overrides allowed from the command line only.
- **Otzaria is closed automatically after the wizard.** Its finish page ships a
  checked "launch Otzaria" box, and `/NOLAUNCH=1` cannot clear it — that
  `[Run]` entry has no `Check:`, while `ShouldLaunchAppAfterSilentInstall`
  gates only the silent one on `WizardSilent`. A running Otzaria locks
  `seforim.db`, so `OtzariaProcessCloser` asks it to quit (`taskkill` without
  `/F`); safe precisely here, because it opened two seconds ago with nothing to
  save. The task's "close Otzaria" step appears only if it survives.
- **A stale FULL file on an old drive is swept.** `OtzariaAppMirror.staleFullPackages()`
  finds it, `sync()` deletes it, and `check.hasStaleFullPackage` forces the app module
  to run even when the online check proved nothing is new — otherwise "nothing to
  download" would skip the module and leave 2GB there forever.
- It never solved issue #21 either: it carried only the ~2MB WebView2 *bootstrapper*,
  which downloads the runtime from the internet. See §5.8 for what #21 actually needs.

**A user install opens Otzaria's wizard and preserves its known scope.**
For an installed 0.9.88+, `/CURRENTUSER` or `/ALLUSERS` prevents `InitializeSetup`
from relaunching silently and closing the requested wizard (#177). Older installs
keep its scope detection; a fresh install gets `/CURRENTUSER` only when elevated.
`/LOG=`, `/NOLAUNCH=1` and an existing `/DIR=` preserve the wizard's choices.
`/VERYSILENT` once hid the folder and shortcut pages; never restore it or
override the user's shortcut choice with `/MERGETASKS`.
`OtzariaManager.update(useWizard: true)`, `OtzariaInstaller.installWithWizard`.

**`/DIR=` is different and *is* passed when an install already exists.** Inno's
`/DIR` only sets the *default* on the destination page (hidden anyway on an update),
so the new version lands in the existing folder instead of beside it, and the user can
still change it when the page shows. Inno's own `UsePreviousAppDir` is not enough — it
needs Setup's uninstall record, which a portable or manually-adopted install lacks.
The dir we passed also **outranks detection** when deciding what got installed; only
if no executable is there does detection answer.

**Auto-install stays silent** (`AutoInstallFlow.run` passes `useWizard: false`): a
wizard waiting for a click is not "install by itself". `/MERGETASKS=desktopicon` goes
only with a *fresh* silent install (`installDir == null`): `otzaria.iss` sets
`UsePreviousTasks=no`, so sending it on every update recreated a shortcut the user
had deleted.

**A silent update must keep the install's scope.** Under `WizardSilent`,
`otzaria.iss` returns from `InitializeSetup` before any scope detection, and its
`[InstallDelete]` removes `portable.marker` unless `/PORTABLE` was passed and
`system_install.marker` unless it runs in admin mode. So
`OtzariaInstaller.windowsInstallScopeOf` reads the install folder: `portable.marker`
adds `/PORTABLE` (and drops `/MERGETASKS`); `system_install.marker`, or a folder under
Program Files, adds `/ALLUSERS`, which makes Inno itself ask for UAC (a refusal, 1223,
is `OtzariaInstallCancelled`). Without them a portable install silently became a
regular one (Otzaria's data moved to `%APPDATA%`), and an all-users one either failed
on every launch or lost its marker. A **portable** install is updated through the
silent path even on a user click: with `/PORTABLE` the wizard replaces `/DIR` with
`{userdocs}\OtzariaPortable` (`ApplyInstallModeChoice`), and without it the wizard
turns the folder into a regular install.

**Exit 1 from the wizard is not proof of anything.** `InitializeSetup` returns False
both after relaunching itself (elevated, or silent for a 0.9.88+ upgrade) and after the
user refused UAC. So after exit 1 the exe that was in `installDir` counts as the update
only once it changed (version, size or timestamp); an untouched exe, including a
reinstall of the same build, ends as `OtzariaWizardStillOpen`, never as "installed".
The relaunched setup is the same `{srcexe}`, so after exit 1 the installer waits for
a process with that image path to exit (`RunningOtzariaLocator.waitForImageToExit`,
up to `relaunchedSetupTimeout`, stoppable from the app screen; matched by image name,
so another user's elevated setup still counts) and shows `setupContinuesElsewhere`; it used to give
up after 20s while the silent upgrade was still running. Older installers do not
forward `/NOLAUNCH`, so Otzaria may open afterwards — the following recheck sees it.
Switching mode on the wizard's "how to install" page relaunches and closes the wizard
with exit **2**, like a cancel; so exit 2 with a setup still running is a relaunch (#2677).

**An elevated launcher must not run Otzaria elevated or turn a per-user install
into an all-users one.** Elevated, `otzaria.iss` relaunches an upgrade with
`/ALLUSERS`, and `Process.start` gave Otzaria the admin token. So per-user scopes
always pass `/CURRENTUSER`, `OtzariaLauncher` starts Otzaria with the shell's token
(`WindowsElevation.launchUnelevated`, `CreateProcessWithTokenW`, falling back to a
plain start), and the install dialog warns when elevated as another user, whose
profile (`HKCU`, `%LOCALAPPDATA%`) is the one detection and Inno would use.

**A silent install must pass `/NOLAUNCH=1`, and the library goes first.**
`otzaria.iss` carries a *second* `[Run]` entry firing **only** under `WizardSilent`,
compensating for the finish-page one that `skipifsilent` drops — so a silent install
opened Otzaria, which locks `seforim.db`, which blocked the library update right
after it (`OtzariaIsRunningException`). The flag is the iss's own kill switch, and it
gates **only** that entry: the finish-page one has no `Check:`, so an install run with
the wizard launches Otzaria whatever we pass. `AutoInstallFlow.run` therefore runs
the **library before** the installer and re-probes with `refreshProcessState()` before
each of its two actions — `_otzariaIsRunning` is a value captured earlier, and the
periodic refresh only runs while Otzaria is already open.

**A skipped auto-install is announced.** Otzaria being open blocks both paths, and the
skip used to be silent — which reads as a setting that does not work.
`AutoInstallFlow.run` returns `skippedWhileRunning`, which `_autoInstallIfEnabled` keeps
in `AppSession.autoInstallSkipped`: the lead of the home page's "Otzaria is open right
now" banner, shown while Otzaria is open and the drive has something to install here.
The banner has no button — the hero's "update here" opens the task, whose
"close Otzaria" step closes it only on the user's click; declining stops the steps
after it. A startup snackbar disappears before it is read.

**Auto-install only ever *updates*; a first install is never automatic.** Both paths
are gated (`!isFreshInstall` for the library, `currentVersion != null` for the app) and
the combined first install is not in `AutoInstallFlow` at all — it opens a wizard
and waits for Otzaria to close, so it is a user click only. The reason is the *target*:
a first install has no certain one. `LibraryDbLocator` finds a moved library only
through Otzaria's `app_preferences.hive`, and `OtzariaSettingsReader` returns `null` on
**any** failure — an unreadable box and "never moved it" are the same answer. That
guess then becomes `saveCustomDbPath` in `_finishDbUpdate`, i.e. recorded as the user's
own choice and checked *before* Otzaria's settings from then on. So one unreadable box
meant ~5.5GB written where Otzaria does not look and a launcher permanently locked onto
the wrong path. The home page's hero already offers the button, which is where that
decision belongs.

**Cancelling the wizard is not a failure.** `OtzariaInstallCancelled` (Inno exit 2/5,
plus 1223 = UAC refused) and `OtzariaWizardStillOpen` (the process returned before the
install is on disk — routine when Inno elevates and hands off to an elevated child)
surface as `OtzariaModuleController.lastInstallNotice` (and `lastInstallResult`):
a quiet note in the home hero (`HomeViewModel.appSetupNotice`), a calm "did not
finish" task screen from "update here".
Never route them through `errorMessage`: painting the user's own choice red makes
people think the program broke.

**On macOS, refuse to install while Otzaria is running.** The install is a
whole-bundle swap followed by deleting the previous bundle, and `unlink` succeeds on
files a process holds open — so a running Otzaria kept running without its resources
and crashed on the next thing it loaded. `OtzariaManager._refuseIfRunningOnMac` blocks
`update` on that platform only; on Windows Inno decides what to do with a locked file.

**macOS `.app` extraction uses `ditto`, not `unzip`.** Otzaria's macOS build is ad-hoc
signed; `unzip` / `package:archive` destroy the symlinks and xattrs, and therefore the
signature, and macOS refuses to run it.

**"Otzaria is running" = its mutex *or* an `otzaria.exe` process, probed off the
UI isolate.** `RunningOtzariaLocator.probe` runs in `Isolate.run`: `OpenMutexW` on
`OtzariaAppSingleInstance` (contract C7) plus, always, one
`CreateToolhelp32Snapshot` scan by image *name* — portable builds, Otzaria before
0.9.96 and other users' or elevated processes hold no mutex we can see or hide
their path. Paths are only enrichment. `tasklist` cost ~300ms per call. A total
failure is logged (`lastProbeFailure`) and **blocks** in `OtzariaProcessGuard`
(which keeps `pgrep -x` on macOS). Resolve `GetLastError` before `OpenMutexW` —
its lazy lookup clobbers the error. `OtzariaInstanceLock.acquire` (§5.4) points
`OtzariaSelfLock.isHeldByThisProcess` at its own lease count, or every guard
inside an apply took OU's mutex for Otzaria and threw `OtzariaIsRunningException`.

**The Windows uninstall registry beats every guess.** `WindowsInstallRegistry` reads
`InstallLocation` from the Inno entries under `…\CurrentVersion\Uninstall` (HKCU, then
HKLM 64- and 32-bit), so an install in a folder nobody guessed is found *with Otzaria
closed*. Only the **directory** comes from there; the version is still read from the
exe, because `DisplayVersion` records what the installer wrote, not what is on disk
now. The scan costs ~200ms, so it runs off the UI isolate and only when nothing is
known yet.

**Only the uninstall key name or `DisplayName` identifies an entry in that
registry.** Matching on `InstallLocation` too let any third-party program in a path merely mentioning
"otzaria" into `_autoDetectDirs`, where `sharedDir: false` means no further identity
check. Both real Inno entries write a `DisplayName` ("אוצריא גירסה …"), verified on a
real machine. `UninstallString` is only a fallback for the *directory*, and must be
parsed as a command line, not a path: `MsiExec.exe /X{GUID}` through `p.dirname` yields
a **relative** string, because `package:path` treats the `/switch` as a path segment.

**Where a fresh Windows install goes is the installer's call, not ours.**
`installFromFile` passes `/DIR=` only when updating an install we already know
about; for a fresh one it passes none and finds the result through detection.
`otzaria.iss` (in `Otzaria/otzaria`, not `Sivan22/otzaria`) sets
`DefaultDirName={code:GetDefaultInstallDir}`: the previous install (registry,
`C:\אוצריא`, `{autopf}\אוצריא`, `{autopf}\Otzaria`), else `{autopf}\Otzaria`. A
copied default drifts, so `_windowsRealDefaultDirs` is a **detection** list only
and `resolveDefaultInstallDir()` a Windows *display* value (and the real macOS
target). Detection first matches the Inno uninstall key
`{EEC4F712-CD05-4D15-A753-509E840A51A5}_is1`, then `DisplayName`
(`WindowsInstallRegistry.otzariaInstallDirs`, in `Isolate.run`, memoized per
`checkForUpdate`). The install dir is not where the DB lives
(`%APPDATA%\otzaria\`); `adoptInstallDir` covers anything else.

**Never return the first `.exe` in the install folder.** `crashpad_handler.exe` ships
next to `otzaria.exe`, sorts before it, *and* carries its own version resource
(0.15.4) — so reporting the first match produced a confident, completely wrong
"installed version" plus a `launchPath` that ran the crash handler. A name match
(`OtzariaAppLocator.mentionsOtzaria`) wins outright; known Flutter helper exes are
excluded; anything else is only a fallback, kept so a rename of the app's exe does not
break detection.

**A name match must never match the launcher itself.** The Windows stub is
`עדכוני אוצריא.exe`, whose name *contains* `אוצריא` — so the rule above made the
launcher adopt itself the moment a scanned directory contained it (realistic for
`C:\אוצריא` and `%LocalAppData%\Programs\Otzaria`), read its own version resource as
"the installed Otzaria", and re-run itself on `launch()`. **The same file travels
under a second name:** GitHub strips non-ASCII from asset names, erasing an all-Hebrew
name down to `default.exe` (what `V1` and `v0.1.1` published), so the `publish` job
uploads it as `Otzaria-Updates.exe`. Names are excluded by prefix
(`OtzariaAppLocator.isOurOwnExe`, plus a `Platform.resolvedExecutable` check)
and are tie-breakers in `LauncherInstallLayout`: a copy named "… (1)" or
"-0.29" was adopted as Otzaria and became the install target. A stored state
pointing at one is dropped (`_verifyStoredState`). This is the file-scan twin
of the `pgrep -f` hazard.

**…and on macOS the same rule is about the bundle.** `PRODUCT_NAME` is
`Otzaria Launcher`, so `Otzaria Launcher.app` contains "otzaria" and
`nameLooksLikeOtzaria` says yes — while `/Applications` is both an auto-detect
directory and where you get an app by dragging it. `_findMacAppBundle` skips any
bundle `isOurOwnExe` matches **and** any bundle `Platform.resolvedExecutable` sits
inside (on Windows it is the same file; here the executable is buried in
`Contents/MacOS`).

**The Windows exe scan is breadth-first and depth-capped**
(`defaultWindowsMaxDepth`), like the macOS one: `Directory.list(recursive: true)` has
no defined order, so a nested exe could beat the one at the install root and the answer
differed between machines; and `C:\אוצריא` is *both* an auto-detect install dir and a
common `seforim.db` location, so an unbounded scan walked a ~1GB books tree on every
`checkForUpdate()`.

**The mirrors are read with a platform filter, because the drive travels.** A drive
filled on Windows carries an Inno `.exe`, and a macOS launcher would hand it to `ditto`
or `Process.run` it and fail with something that explains nothing.
`OtzariaAppMirror.load` drops an entry whose `installerKind.targetPlatform` is not this
one, and `LauncherUpdateMirror.load` drops an asset failing
`LauncherReleaseClient.matchesPlatform` — both then read as "no mirror, run the
download", which the UI already knows how to say. `OtzariaAppMirror` takes
`OtzariaTargetPlatform?` and uses `detectOrNull`: the tests run on Linux in CI, where
`detect` throws. One drive may be filled from both a Windows and a Mac, so both
`latest-release.json` files keep a `platforms` map with an entry per platform beside
the top-level entry (the syncing platform's, for older launchers): `sync` preserves the
other platforms' entries, and sync's prune plus `MirrorJunkSweeper` keep every file any
platform references.

**Windows installers travel for both architectures; ARM64 is never downgraded
to x64.** The drive moves between PCs, so a Windows sync also mirrors each
Latest's `windows_arm64.exe` under `platforms.windows_arm64` (top-level entries
stay x64 for older launchers), and records releases without one in
`missingAssetTags`. On an ARM64 machine (`WindowsArch.machine`, IsWow64Process2 —
the env vars lie under x64 emulation) `OtzariaManager._mirrorFor` prefers ARM64
and falls back to x64 only when the installed exe is not ARM64 (PE header).

### 5.6 Plugins

**Install-state matching uses `manifestId`, not the catalog `id`.**
`/api/plugins` gives the website's id; installed folders use the manifest id.
`manifestId` comes from website `pluginUid`, or a downloaded archive's
`manifest.json` (`PluginManifestReader`, BOM-stripped). Comparing catalog ids
makes every plugin look uninstalled; neither identity means `unknown`.
Reports use the separate website-only `pluginUid`, falling back to catalog `id`:
an inferred manifest id cannot resolve the developer on a legacy website record.

**Every downloaded build is checked against the build it was fetched for**
(`PluginBuildCheck`): a wrong manifest id or a `sha256` mismatch rejects the file. A
different manifest *version* is only logged (`PluginSyncOutcome.versionMismatches`):
site admins can change the listed version without a new file. A site that publishes
`sha256` also gets version-pinned URLs (`?version=`), and a mirrored file recorded
without a hash is hashed during sync and re-downloaded on mismatch — otherwise the
install-time check (the same one, from the drive) would refuse it forever.

**Otzaria has two on-disk layouts, and `InstalledPluginsScanner` must read both.**
Older installs use `installed/<manifest.id>/current/`; newer ones
`installed/<manifest.id>/.release-<hash>/` with no `current`. Reading only `current/`
left every recently installed plugin out of the map, so the store showed it as never
installed and the "only what is not installed" toggle did not hide it. `current` wins
when both exist; among several `.release-` dirs the most recently written is active.
That directory walk is only the **fallback**: when Otzaria's own registry
(`plugin_installation` in `plugins_host.db`, found like `user_state.db` via
`locateUserStateDb(fileName:)`) is readable, it is the answer, opened read-only in an
isolate. Directories outlive what Otzaria considers installed — an old release whose
delete failed, a staged `.release-` from an interrupted install, a plugin whose
uninstall removed the row but not the folder — and the walk reported all of them.
App-range checks use `compareAppVersions` (every segment, suffix stripped at the
first `+`/`-`), exactly like Otzaria's `compareCoreVersions` since Otzaria 9ea7bf7f:
a hotfix `0.9.98.1` is above `maxAppVersion` `0.9.98` and meets `minAppVersion`
`0.9.98.1`. Truncating to three parts again would install a plugin Otzaria rejects.

**The mirror carries the plugin build that will *run*, not the newest one published.**
Every build declares `compatibleWith` (minimum Otzaria version) and `maxAppVersion`,
and `/api/plugins` returns the whole `versions[]` history.
`plugins_manager/lib/src/services/plugin_compatibility.dart` follows the site's
`src/lib/pluginCompatibility.js` rule — pick the **highest build whose range contains
the app version** — but compares app versions like Otzaria (core only, see above). Before this the sync always fetched the live build, so an offline
machine got plugins that would not load — 8 of the 37 plugins on the site required a
newer Otzaria than the latest stable when this was written.

- **The drive's own app versions decide what is downloaded.**
  `PluginsManager.sync(appVersions:)` gets the Latest release verified on the drive
  and whatever Otzaria is installed here, and fetches a build for
  each; the launcher passes them from `OtzariaModuleController`. An **empty** list
  means "nothing to filter against" and falls back to the live build, which is what a
  drive with no app mirror gets.
- **One file per build**, `files/<pluginId>/plugin-<version>.otzplugin`, with
  `StorePlugin.localFiles` a `version -> file` map. Every sync stamps the builds it
  targets with `targetedAt`. A build this sync does not target is kept while it is
  still published and some sync targeted it within
  `PluginMirrorSync.untargetedBuildRetention` (60 days). Two machines on different
  Otzaria versions must not prune each other's builds on every sync.
  `supersededBuildRetention` (7 days since last target, #335) applies only after
  downloads, when a verified higher build that covers the whole range will remain
  in the mirror; a catalog entry alone cannot replace an offline file.
  Past the applicable window (or with no stamp) `pruneUnusedFiles` deletes it.
  Never prune on cancellation; a failed download keeps the older build.
- **`versions[]` is stored in `catalog.json`.** The resolution must run on the offline
  machine against the Otzaria installed *there* — one drive serves several machines.
  The site's `?appVersion=` would bake one machine's answer into the mirror, so it is
  deliberately unused.
- **None of this is visible to the user** — the store simply shows the version that
  will be installed. The exception is `PluginInstallStatus.incompatible`: with no
  compatible build the install button is disabled, and a disabled button with no word
  reads as a fault. Those plugins go into `PluginSyncOutcome.incompatible`, written
  **to the log only**, so "why is that plugin not on the drive" can be answered.

**The download filter lives on the drive, and a filtered plugin keeps its
catalog record.** The drive moves between online PCs (#345): no active filter =
no `download_filter.json` = today's behaviour. Sync, peek and apply all use
`PluginDownloadFilter.decide`; a new plugin is `undecided`, not downloaded until
chosen. `filteredOut` records (no files) are hidden by the store and export.
Apply deletes files, so it and every filter read share the catalog lock (an open
read fails the delete on Windows), it refuses a changed `confirmedRemovals`, and
`isApplyingFilter` sits in every session download/exit gate.

**A sync plans before it starts, and its counter shows only real work.**
`PluginMirrorSync._plan` decides per plugin what is missing (metadata comparison +
file-existence checks, no network), and only those enter the loop — so
`PluginSyncProgress.total` is "how many are being downloaded", not the size of the
store. `PluginSyncOutcome` carries `fetched`/`skipped`/`failed`, because the catalog
alone reads the same whether nothing needed downloading or everything failed; `failed`
is also what keeps `PluginsModuleController.onlineStatus` honest.

**A sync downloads only what changed — images included.** The `.otzplugin` was always
skipped on a version match, but every image and screenshot of *every* plugin was
re-fetched each sync "because they are small" — over a whole store, that is the store
downloaded again for one plugin that moved. `catalog.json` records where each asset
came from (`remoteImageUrl`, `remoteScreenshotUrls`), and an asset is fetched only when
that URL changed, when `updatedAt` moved (the site can swap an image under the same
URL), or when the file is missing. Screenshots are all-or-nothing — their names are
`screenshot-<index>`, so a changed list must re-fetch the whole series or the contents
shift between indices.

**An empty recorded URL means "old catalog", not "changed"** (`_sameSource`). A mirror
written before those fields existed has none of them, and treating that as a difference
re-downloaded every image on the first sync after the upgrade. The comparison falls
back to `updatedAt` plus the file being on disk, and the URL is written into the
catalog even when nothing is downloaded, so the migration closes itself.

**The store's *structure* sync must never be fatal.** Since the site's redesign
(managed categories, curated "featured" plugins, editable home texts),
`PluginMirrorSync` also fetches `/api/plugins/store-home` and
`/api/plugins/categories/<slug>`. Only `/api/plugins` itself may throw — if the
structure calls fail, the sync emits a `warning` and keeps the categories the mirror
already has. Wiping them would silently degrade an offline machine that had them.

**Installation is protocol-only:** `otzaria://plugin/install-local?path=`. Do **not**
extract the `.otzplugin` ZIP into Otzaria's folders ourselves — Otzaria keeps an
internal registry beyond the `installed/` directory, and a manual unpack bypasses it.
`install-local` reads from disk and needs no network; the older `install?url=` does and
is deliberately unused. Otzaria always gets a copy in the handoff folder
(`PluginDirectInstaller.deliverablePath`), never the mirror file: it reads after
`deliver` returns, and a sync could replace or prune that file by then. The folder
is under the long TEMP path, since the results file is matched by exact path.

**A plugin archive's `.otztrust` sidecar travels with it everywhere.** An
offline Otzaria learns which plugins are verified only from the site's signed
`trustToken`, written as `<archive>.otztrust` by `syncTrustSidecars` (also on a
token-only change), kept by `pruneUnusedFiles`, and copied by
`deliverablePath`, `saveCopy` and `StoreAppExporter`. A trust change alone is
an online update (`PluginOnlinePeek.trustChanged`), or the drive never gets it.
No boolean `isVerified` in the catalog (old site) = no tabs and no dots.

**Install completion comes from Otzaria's result file when it writes one, else
from polling.** With `pluginInstallResults >= 1` in
`otzaria_capabilities.json`, `plugin_install_results.jsonl` is matched by the
exact handed-off path and `at` >= the handoff, so a cancel is reported at once;
older Otzaria has only the 5-minute rescan and a cancel looks like a timeout.
Past `installWatchTimeout` the wait continues while Otzaria is open, up to 30
minutes (`installWatchMaxWait`). Only the first window keeps the card "sent"
and the sleep inhibition; after it the card is actionable again (resend).

**Everything about plugins hangs off the launch path the launcher already detected**
(`OtzariaModuleController.launchPath`). Two consequences, both load-bearing for a
**portable** Otzaria:

- `InstalledPluginsScanner` derives the plugins folder from it —
  `<exeDir>/otzaria_data/plugins` when `portable.marker` sits next to the executable
  **or that data folder already exists** (deliberately wider than `LibraryDbLocator`,
  which demands the marker), otherwise `%APPDATA%\otzaria\plugins`. There is no
  system-wide candidate: Otzaria keeps plugins under its user data root only
  (`AppPaths.getPluginsRootPath`). The marker and data-folder names are duplicated in
  `plugins_manager` and `library_manager`;
  `launcher_app/test/portable_paths_test.dart` verifies they never drift.
- `PluginDirectInstaller` hands the `otzaria://…` URL straight to that executable as
  its first argument — exactly what the registry handler would do. A portable install
  never registers the scheme, so going through the OS was a guaranteed "make sure
  Otzaria is installed" failure. Without a known path the OS handler is the fallback.

Because the launch path is known only after `OtzariaManager.checkForUpdate`,
`AppSession.checkAll()` re-scans installed plugins right after it
(`refreshInstalled`), and so does the manual "pick the install folder" flow. Dropping
those calls leaves the store showing a scan of the wrong folder until the next launch.

**The standalone store app's `Data\` is our plugin mirror with one path edit, not a
repack.** `Otzaria/otzaria-plugin-store` is a JS port of this very package — same
`PluginMirrorStore`, same `StorePlugin.toJson` — so `catalog.json` is identical on
both sides. The only difference is where the files sit: ours at
`<mirror>/plugins/files/<id>/…` (catalog paths `files/<id>/…`), its at
`Data\plugins\<id>\…` (paths `<id>/…`). `StoreAppExporter` copies each asset and
rewrites its path relative to `filesDir`; an asset that resolves outside it is
**dropped, not sanitized** (a corrupt catalog is the only way it gets there). The
catalog is written **last**, so an interrupted copy never leaves a store describing
plugins whose files are missing.

**Only the basic `.exe` is mirrored — never the `bundle` tag.** That release carries
109MB of plugins we already have on the drive, one version staler.
`isStoreAppReleaseTag` (`^v?\d+$`) rejects `bundle` outright and
`isBasicAppAsset` rejects `*-Full.exe`.

**The store program has its own peek and its own skip, separate from the catalog's.**
`PluginsManager.syncStoreApp` takes the release `peekStoreApp` already found and
does nothing without one, so a download with nothing new never reaches GitHub at
all. The two cannot share a flag: the catalog comes from otzaria.org and the
program from GitHub, so one being unreachable says nothing about the other, and
`skipPlugins` (dozens of site calls) must not be decided by a 600KB file.
`hasCatalogOnlineUpdate` drives `skipPlugins`, `hasStoreAppOnlineUpdate` drives
`skipStoreApp`, and `hasOnlineUpdate` is the union — the home page reads the
union, or a new store-program version would not even show the download button.
A failed store-app download is a log line, never a failed download run.

**The exported `.exe` is verified after the copy *and* again at the end.** It is an
unsigned 600KB binary landing in a user folder, so antivirus can delete it after
`File.copy` returned success — and the export then announced "the store was copied"
over a folder holding only `Data\`, with "launch" doing nothing.
`StoreAppExporter._verifyApp` checks presence and size at both points and names the
likely cause. For the same reason `_launch` **awaits** `Process.start`: it returns a
`Future`, a missing file fails inside it rather than throwing synchronously, so the
`try` caught nothing and the error vanished as an unhandled async error.

**Measured, not theorised — and do not try to hide the file from the scanner.**
On 2026-09-22 Defender flagged `Otzaria-Plugin-Store.exe` as
`Trojan:Win32/Wacatac.B!ml` and deleted it one second after the download, from the
mirror *and* the destination; the verdict then cleared by itself once automatic
sample submission had it re-scored. Storing it under a neutral extension was tried
and **measured not to help** — the scan is on content. The levers are all upstream
(code signing in `Otzaria/otzaria-plugin-store`, a false-positive report to
Microsoft, and dropping the self-copy in `overlay.h` that makes it look like a
dropper). What this repo does is tell the truth about the state:
`StoreAppMirror.wasRemoved` separates "never downloaded" from "downloaded and
deleted", because only the first is fixed by downloading again.

**"New plugin" notices are once per machine, and an empty catalog is not a
baseline.** `KnownPluginsStore` (`plugins_known.json`, keyed by hostname like
`AnnouncedAppsStore`) keeps two lists: what the store has marked "new" (a chip on
the card, recorded as seen on entering the store) and what the home page has
mentioned — one list would let the home banner swallow the store's mark. The
home banner ("N new plugins on the drive") stays until the store is visited;
its click opens the store with the "new" filter selected (`showNewPlugins`),
and entering records them (`AppSession.markPluginsVisited`). The first
*non-empty* load only records the catalog as known; recording on an empty one would
make the first sync announce the whole store. Updates are never a popup: a count on
the plugins tile and a bar at the top of the store with "update all" (one delivery at a
time, `pluginUpdateDeliverySpacing` apart). `PluginsModuleController.newPlugins`,
`newPluginsForHome`, `AppSession.newPluginsForHome`, `PluginMeta(isNew:)`.

**A plugin that needs an external service brings its installers on the drive,
for the host OS only.** The site marks it `hasService` and lists installers
per OS/arch at `/api/service-plugins/<id>`. `PluginServiceSync` (after the
plugin sync, never fatal) fetches only `Platform.operatingSystem`'s files into
`plugins/services/<id>/`, outside `files/` so `pruneUnusedFiles` ignores them
(maintainer decision 2026-12-08: a Windows-filled drive has no macOS installer).
Each installer has a site-supplied SHA-256. Verify it during download and
before opening the explicitly confirmed installer (or ZIP archive). Detection is the site's probe
`127.0.0.1:<port>/.well-known/otzaria-service`, which works offline.
`PluginServiceMirror`, `PluginServiceDetector`, `PluginServiceInstaller`,
`screens/plugins/plugin_service_dialog.dart`.

### 5.7 Custom apps

**A custom app learns how to detect itself.** The form cannot ask "where will this
install" or "what is the exe called" — on the online machine, where the record is
created, the program is not installed. `InstallLearner` snapshots the uninstall
registry *before* running the installer and looks for the key that was born. Six
load-bearing details:

- **A re-install does not create a new key**, and that is the common case. The first
  version required a newly-born key, so it learned nothing precisely for the users who
  already had the program working (verified on real hardware against `KleiKodesh`).
  The pick runs in three tiers — a key that was **born**, a key that **changed** while
  we installed, then an **existing** key whose name matches. The last two require a
  name match, since browsers and system updaters rewrite entries in the background;
  and any name match beats a nameless guess, so the "single fresh entry" fallback runs
  *last*, or a companion entry dragged along by the installer would be adopted over
  the program's own updated entry. The name match runs both ways (`KleiKodesh` is a
  prefix of the repo hint `kleikodeshproject`), but the reverse direction counts only
  as a prefix covering more than half the hint, or `Git` would match `digital`.
- **Exit code 0 does not mean the install finished.** Inno's `setup.exe` extracts a
  temp copy and launches a second process (certainly when it elevates), so the entry
  can be written after the process we ran returned. Hence a **bounded re-poll** (60s,
  backing off from 500ms to 4s, because the scan itself costs ~200ms). Only a **born
  key whose name matches** ends the poll at once; a changed key, an existing key or a
  nameless single fresh key is held for a **settle window** (10s) first, or an
  already-installed program whose name overlaps would win the first poll before the
  late-registering installer writes its own key. The held candidate is re-picked
  on every poll, never carried over: a second fresh key with no name match disproves
  the single-fresh guess, and the poll then gives up rather than adopt it. A scan that
  throws mid-poll learns nothing: the held candidate has not settled yet. "No entry
  appeared" is normal — a portable program registers none.
- **A wrong learned pattern heals only on unambiguous evidence (#203).** `learn`
  requires one distinct app across all hint matches in born/changed entries, plus
  its full name: descriptor, repo, or installer product stem (trailing noise removed).
  No born/changed entry may support the saved pattern; an update alone is insufficient.
  Unchanged entries and failed snapshots (`before` empty) are never evidence; no polls.
  With a saved `exeName`, defer the whole repair unless the registry directory's
  exe lookup returns normally; a half-repair would prevent retrying. A null result
  clears the saved exe; a missing/throwing lookup keeps all old rules.
- **The learned directory is never written to the record.** `descriptor.json` travels
  on the drive, so an absolute path in it is exactly the `otzaria_install_state.json`
  disease (§5.3). It goes to the per-host `locations.json` — for free, because
  `install` calls `detectInstalled` on the freshly-learned record. Only `exeName` and
  `registryDisplayName` — facts about the program, not the machine — reach the record.
- **`registryDisplayName` is a pattern, never the raw `DisplayName`.**
  `MyApp 1.4.2 (x64)` is two bugs at once: parens and dots are regex metacharacters,
  and the embedded version stops matching the moment the program updates.
  `RegistryDisplayNamePattern` cuts the tail from the version on, escapes the rest,
  anchors at the start and adds a lookahead so `Git` does not swallow `GitHub
  Desktop` — the trap `GithubAssetPattern` exists for. Compile through
  `RegistryDisplayNamePattern.compile`, never a bare `RegExp(...)`: a
  `FormatException` inside detection is swallowed upstream, and the result was a
  program reporting "not installed" forever.
- **Both registry seams are needed together.** `installDirs()` throws the
  `DisplayName` away and filters out an entry whose directory does not exist — for a
  before/after diff that entry *is* the evidence. `entries()` keeps both plus the key
  name, the stable identity. `UninstallEntriesLookup` learns the pattern;
  `UninstallDirLookup` turns it into detection. With only one wired, the record
  updates and the app still reports "not installed".

**An installer runs only when this machine trusted that exact content.**
Copying `apps/<id>/` is how a program is handed over, so a record from
elsewhere ran its installer unasked, and a missing `sha256` skipped
verification. Trust lives **on the machine** (`custom_apps_trust.json` in
`AppPaths.machineStateDir`), never on the drive — a drive could carry its own
— keyed by id + installer sha256 + a hash of name/source/install
(`CustomAppTrustStore.keyFor`). A file this machine attached or downloaded is
trusted automatically; anything else asks once (`installPreflight`).

**Never pick the first `.exe` when learning either.** The learned exe name goes
through `OtzariaAppLocator.findIn(nameMatches:)` — the same verified scanner with an
injected name predicate. The form's suggestion used to take the first `.exe` from
`listSync()`: undefined order, no `unins*` exclusion, no Flutter-helper exclusion. In a
real Flutter app folder that returns `crashpad_handler.exe` (§5.5).

**The record carries file *names*, never paths — icons and screenshots
included.** `AppDescriptor.iconFile`/`screenshotFiles` name files inside
`apps/<id>/media/`, and the full path is rebuilt at runtime (`CustomAppMedia`).
An absolute path in a file that travels on the drive is the
`otzaria_install_state.json` disease (§5.3). The names also arrive from another
machine, so `safeFileName` (shared with the installer `fileName` in
`installer.json`) rejects anything that is not one path component as stored:
empty, a separator or a colon, leading or trailing whitespace, or a trailing dot —
the same boundary `AppDescriptorId` draws for the folder name. These fields are
optional additions, so `schemaVersion` deliberately stayed 1, exactly as
`install.portable` did.

**Media is rewritten whole, through a staging directory.** Screenshot names are
their order (`screenshot-1`, `screenshot-2`…), so swapping two images that
already sit in `media/` would overwrite one halfway through.
`CustomAppMedia.save` copies everything into `media/.staging` first, clears the
folder and only then moves them in — which is also why a missing source file
fails *before* anything existing is deleted. `CustomAppsManager.saveMedia`
starts from `descriptor.withoutMedia()`, since `copyWith` cannot clear a field
and a removed icon otherwise stayed recorded, pointing at a deleted file.

**The display order is one central `apps/order.json`, never a field on the
record.** `descriptor.json` travels alone — copying one `apps/<id>/` folder is
how a user hands a program to a friend — and a position written inside it
collides the moment such a folder arrives. `CustomAppOrderStore.sort` ranks by
that list and drops anything unlisted to the end sorted by name, so a copied-in
folder joins without disturbing the order; an id left behind by a removed app is
skipped. `List.sort` is not stable, hence the explicit name tiebreak.

**A category is deleted from the apps too, not only from the list.**
`CustomAppsManager.removeCategory` strips the slug from every descriptor;
without it a record kept pointing at a category that no longer exists. The UI
survives such a slug anyway — `CustomAppsController.uncategorizedApps` counts
only *known* slugs, so an app assigned on another machine to a category this
drive does not have is shown rather than hidden. The slug itself never reaches
the user: a Hebrew category name leaves nothing latin, so it falls back to
`category`, `category-2` (`CustomAppCategory.slugFor`).

**The icon fills itself, and `autoIcon` is what keeps it from coming back.**
`CustomAppsController.fillMissingIcons` extracts the icon of the installed exe —
or, on the online machine where the program is not installed, of the installer
on the drive, which carries the same icon — for every app that has none. Four
things hold it together: it runs on entering the screen, not at launch (GDI
work in an isolate, `writeExeIconPng`); a failed attempt is remembered for the
run (`_iconAttempts`), since an exe with no icon fails every time; it passes the
existing screenshots back to `saveMedia`, which rewrites *all* media and would
otherwise delete them; and `readOnly` stops it, because it writes to the drive.
`AppDescriptor.autoIcon` is set to false only when the user **removed** an icon
in the form — without it the removed icon reappeared on the next visit.

**Every store icon is a `StoreIcon`: a fixed square (64 in a card, 96 on a detail
page) with the image inside at `BoxFit.contain`.** `BoxFit.cover` crops a square
icon in a wide frame — the old report "the icon escapes the frame" — and a frame
whose size follows the card width left the icon adrift in an empty band. The square
never changes with the window, so neither can happen. Without an image it shows the
app's placeholder icon (custom apps) or the Otzaria logo (plugins, as on the site).

**Custom apps are managed only from Settings.** The "Other programs" page (its home
tile appears only when there are apps) is for using them: download, check online,
install, launch. Adding, editing, removing, categories and order live on
`CustomAppsManagePage`, opened from Settings → Other programs → Manage as
`CustomAppsManageRoute` — a page inside the body, behind the same safer-mode gate as
Settings. The add/edit form stays a dialog. On a read-only drive the Manage row is
disabled with the reason, since every management action writes to the drive.

**`CustomAppsScreen` listens to its own controller, like `PluginsScreen`.**
The open category lives there; relying only on `AppShell` meant category taps
rebuilt nothing. The screen is still built lazily on its first visit, which marks
pending programs as seen (`markAnnounced`); a real update stays highlighted until
applied, and a missing program is offered for installation. There is no pending
dialog.

### 5.8 Packaging, distribution and self-update

**There is no Windows installer — the distribution is one self-extracting exe.**
`inno_bundle` and its config were removed in `748accf`; Flutter for Windows cannot
produce a true single-file exe anyway. Both `ci.yml` and `build-exe.yml` run
`flutter build windows --release` then `launcher_app/windows_stub/package.ps1`, whose
output is `launcher_app/build/עדכוני אוצריא.exe` (uploaded via a `build/*.exe` glob,
not by its Hebrew name). Do not reintroduce an installer step without adding the
dependency back first — that mismatch kept CI red from July 24 to August 6, 2026.

**Builds are reproducible: every package commits its `pubspec.lock`, and CI
resolves with `--enforce-lockfile`.** CI used to resolve fresh on every run, so
the same commit could ship different dependencies. Flutter (`flutter-version`),
the Dart SDK (`setup-dart` `sdk:`) and every action (commit SHA) are pinned in
`.github/workflows/`; bump the toolchain and regenerate the locks together, and
never change a lock without its `pubspec.yaml` in an unrelated change.
`flutter create --platforms=windows` overwrites `pubspec.lock` and `.metadata`
even with `--no-pub` (CI run 38382790213), so the Windows jobs `git checkout`
both before `pub get --enforce-lockfile` and fail on any lock diff after it.

**The distributed exe carries the whole file pile inside it.** `launcher_app.exe`
cannot ship alone: `flutter_windows.dll` is a load-time import and `data/` is resolved
relative to the exe's directory. So what ships is a tiny C stub
(`launcher_app/windows_stub/stub.c`) holding the entire Release folder as an `RCDATA`
resource: on first run it extracts to `app-files\` **beside itself** and
`CreateProcessW`s `app-files\launcher_app.exe`; later runs see `app-files\.ready` and
just launch. Five load-bearing details:

- It lives **outside** `windows/`, because CI runs
  `flutter create --platforms=windows .` and overwrites that directory.
- It is compiled **`/MT`**, because a stub outside `app-files` cannot see the
  `vcruntime140.dll` that travels *inside* it.
- Extraction goes next to the exe and **never to `%TEMP%`** — `OtzariaData/` lands
  inside `app-files/` (that is what `Platform.resolvedExecutable` yields, so
  `app_paths.dart` needed no change) and holds ~1GB a temp dir would discard.
- The completion guard is the `.ready` marker, not the presence of
  `launcher_app.exe`, so an interrupted extraction is never mistaken for a finished
  one.
- Its first-run window is hand-painted GDI in the launcher's palette; the colors
  are **copied by hand** from `AppPalette.light`/the seeded `ColorScheme` into
  `stub.c` — change one, change both. Debug-only `STUB_SLOW_DEMO` slows it
  down for screenshots; the shipped build never defines it.
- Its inline Hebrew strings — the first-run window and its three message boxes
  (the failure, "extract me first", "not from the system drive") — are the
  **only** user-visible strings in this repo outside `otzaria_l10n`; C cannot
  depend on a Dart package.
- **It refuses to run from under `%TEMP%`** (a temp that is a drive root
  does not count; a folder merely named `*.zip` elsewhere is fine)
  (`IsTemporaryLocation`; Dart twin `AppPaths.isTemporaryLocation` →
  `AppPathsFailure.runningFromTemp`). Explorer runs an exe opened in a zip from
  `%TEMP%\Temp1_<name>.zip\`, and everything downloaded there was discarded.
- **It refuses to run from the system drive** (`IsOnSystemDrive` vs
  `%SystemDrive%`; UNC allowed; Dart twin `AppPaths.isOnSystemDrive` →
  `AppPathsFailure.systemDrive`), before `PrepareLog`, so nothing is extracted
  there. `stub_contract_test.dart` pins that order.
- **It recovers a self-update cut between its two renames.** `_replaceFile`
  writes the real exe name to `.launcher-update.target` before the first
  rename (users rename the exe, e.g. `Otzaria-Updates (1).exe`); run as
  `.launcher-previous.exe` / `.launcher-update.exe` while that name is
  missing, the stub renames the previous one back to it
  (`RecoverInterruptedUpdate`), and `cleanupLeftovers` never deletes it.

**Every unsigned payload `.exe`/`.dll` is marked run-from-swap (`0x0C00`).**
`app-files\` sits on the drive, so its code was paged in from it on demand; a
1GB write to a SanDisk Cruzer froze the window for up to 14s, marked: 16ms max,
same write speed (2026-11-09). Windows honours it only on removable or network
drives — the log's `--- image` line says which. Never mark the stub (it would load its
whole payload). `package.ps1`, `StartupDiagnostics.runFromSwapFlags`.

**`package.ps1` must pack the payload before it compiles the stub.** `stub.rc` embeds
`windows_stub/build/payload.otz`, so `rc.exe` needs that file to exist;
`build_stub.ps1` throws if it does not. **Extraction happens inside the stub process**,
through Windows' Compression API (`cabinet.dll`, LZMS) over a container format
`pack_payload.ps1` writes and `stub.c` reads — the two must agree, and
`stub_contract_test.dart` pins the magic and the algorithm. It used to shell out to
`tar.exe` over a zip in `%TEMP%`, which broke extraction in the field: `tar.exe` only
exists from Windows 10 1803, and its ANSI command line mangled a Hebrew path on a drive
without 8.3 names. Do not reintroduce an external process here. Full rationale table in
`launcher_app/README.md`.

**The Visual C++ CRT rides in the payload — Flutter does not put it there.**
`launcher_app.exe`, `window_manager_plugin.dll`,
`screen_retriever_windows_plugin.dll`, `zstandard_windows_plugin.dll` and
`sqlite3_flutter_libs_plugin.dll` carry **load-time** imports on `MSVCP140.dll` /
`VCRUNTIME140.dll` / `VCRUNTIME140_1.dll`, and `flutter build windows --release`
copies none of them. Until this was added, the shipped exe required the machine to
already have the VC++ 2015–2022 Redistributable — wrong in exactly our case, since the
launcher runs on the **online** computer, which is not the one where Otzaria (whose
installer brings the CRT) is installed. `package.ps1` copies `Microsoft.VC*.CRT` out of
the VS redist directory (resolved with `vswhere`, highest toolset, sorted as
`[version]` so `14.44` beats `14.9`) into the staged `app-files\`, and **throws** when
any of the three is absent — the loud failure is the point, since the old behaviour was
a build that succeeded and a program that did not start.

**This does nothing for issue #21, and the resemblance is a trap.** #21 asks the drive
to carry *Otzaria's* dependencies. The CRT bundled above is the **launcher's own** and
is invisible to Otzaria: Windows resolves a load-time import from the directory of the
*importing* executable, so DLLs in `app-files\` are reachable by `launcher_app.exe`
alone. A `dumpbin /dependents` scan over all 18 payload binaries confirms the launcher
needs nothing beyond the OS.

**Issue #21 is now WebView2 and nothing else — and it is deliberately not served.** A
`dumpbin /dependents` scan over an installed Otzaria (Sept 2026) resolves every import
to an app-local file or an OS DLL: Otzaria already ships its whole CRT beside
`otzaria.exe` (`msvcp140*`, `vcruntime140*`, `concrt140`, `vccorlib140`), so the VC++
redistributable is not missing anywhere. The only external component left is the
**WebView2 Runtime**, loaded lazily via COM for the plugin system — Otzaria itself
starts fine without it. Carrying it offline means the Evergreen Standalone Installer,
measured at **212,745,424 bytes**, detected through `pv` under
`EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}` and installed with
`/silent /install`; the Fixed Version is larger still and the 2MB bootstrapper needs
the network. 203MB on every drive to serve Windows 10 machines that lack it was judged
not worth it. Do not "finally fix #21" by adding it without asking.

**The launcher updates itself by replacing that stub — and `OtzariaData/` lives
*inside* the folder it re-extracts.** `lib/src/self_update/` downloads a newer packaged
exe into `mirror/launcher/`, copies it over the stub (two renames, rollback on failure
— the `seforim.db` pattern), and re-launches with `--after-update=<pid>`.

- **The stub never deletes anything.** It extracts *over* the existing `app-files\`, so
  `app-files\OtzariaData\` — settings, the ~1GB mirror, the managed Otzaria install —
  is untouched. A "clean install" wiping `app-files` first would delete exactly what
  the drive exists to carry. Cost: files removed in a newer version linger. They are
  inert, and that is the deliberate trade.
- **`.ready` holds the payload version, and that is what triggers a re-extract.** As an
  empty marker, a replaced exe would have skipped extraction and run the *old*
  `launcher_app.exe` forever; an empty marker from an older stub does not match, which
  is what makes the first self-update work at all.
- **The version comes from `pubspec.yaml` only.** `build_stub.ps1` generates
  `windows_stub/build/version.h` from it (`PAYLOAD_VERSION_A`,
  `PAYLOAD_VERSION_COMMAS`); `launcherVersion` in `launcher_version.dart` must match
  numerically, and a test asserts it. A tag disagreeing with those two would ship a
  launcher that reports the old number and offers itself the same update forever, so
  nothing sets them by hand: `tool/set_launcher_version.sh` writes both, and CI runs it
  in the build jobs *and* in `publish` with the same value, before tagging — but only
  in a release run (`release.yml` calls `ci.yml` with `release: true`). A push or PR
  build keeps the `pubspec.yaml` version, so a tester's exe never claims the number of
  the release that has not shipped yet (it would then never be offered that release).
  Every CI Windows build also sets `PAYLOAD_BUILD_ID` to the commit, like
  `build-exe.yml`, so its `.ready` marker differs from an installed build of the same
  version and the stub re-extracts.
- **Versions have two parts (`0.2` → `0.3`); only the second moves.** `pubspec.yaml`
  holds `0.2.0` because pub rejects anything that is not MAJOR.MINOR.PATCH — that
  trailing `.0` never reaches the user or `launcherVersion`. Hence `PayloadCheck`
  compares numerically, not as strings.
- **⚠️ The git tag stays three-part (`v0.2.0`) even though the version shown is `0.2`.**
  Every launcher in the field rejects a tag that is not `vX.Y.Z` exactly
  (`LauncherVersion.isReleaseTag` in the *released* build, not this tree), so a `v0.2`
  release is invisible to all of them — it happened once, and the fix was to tag
  `vX.Y.0`. `LauncherRelease.version` drops the trailing `.0` for display.
- **Only the repository's Latest with a strict `vX.Y.Z` tag counts.**
  A manually published release outside Latest must never become a self-update.
  `LauncherReleaseClient.fetchLatestStable` validates the single API object;
  it never scans the list for a higher or alternative version.
- **The stub waits for the old process before extracting** — `launcher_app.exe` and
  `flutter_windows.dll` are locked while it runs. Hence `--after-update=<pid>` and
  `WaitForProcessExit`. If extraction fails anyway *and* a launcher exists on disk, the
  stub runs it instead of erroring: the marker still holds the old version, so the next
  launch retries. The error box is only for "nothing to run at all".
- **`Platform.resolvedExecutable` is the wrong file** — it points into `app-files\`,
  while what must be replaced is the stub beside it. The stub passes its own path in
  `OTZARIA_LAUNCHER_STUB`, and `LauncherInstallLayout` falls back to "the single `.exe`
  next to `app-files`" for older stubs. `launcher_app/test/stub_contract_test.dart`
  pins every shared name (`app-files`, the env var, the flag, the packaged exe name)
  across `stub.c`, `package.ps1` and the Dart side — they have no compile-time link,
  like the `processNamesFor` pair.
- **Replacing the exe is refused while a long task runs.** `LauncherSelfInstaller` ends
  in `exit(0)`, so an install pressed during a mirror download killed the process
  mid-asset: `MirrorDownloadUndo` never ran and partial assets stayed next to an
  already-rewritten manifest. `AppSession.longTaskRunning` (download, library `updating`,
  Otzaria `installing`, a custom-app install/learning/download, the store-app export)
  disables the card's button, and `AppSession.exitWouldInterrupt` (that plus a launcher
  download — it may outlive the mirror download beside it — and error-report
  collect/upload; background search feedback is stopped first via
  `settleBackgroundWork`, §5.10) guards `installLauncherUpdate` itself — the button
  is not enough, since `downloadLauncherUpdate` offers the install straight after a
  download. The guard runs again **after** the confirmation dialog, because the startup
  auto-install can begin while it is open. While the exe is being copied from the drive
  or the UAC answer is awaited (`AppSession.exitPending`: `isInstalling` or
  `_elevationPending`, part of `longTaskRunning`) the shell is wrapped in
  `AbsorbPointer`/`ExcludeFocus`, `downloadAll` refuses, queued dialogs wait and the
  auto-install skips, since `exit(0)` follows. "Restart as administrator" obeys the same
  guard: the home banner (`AppSession.offersElevation`) is hidden during such a task and
  `restartElevated` refuses with a notice, and `Elevation.restartElevated` waits for `ShellExecuteExW` "runas"
  (`ElevatedProcess.start`, in an isolate) and quits only on success, so a
  declined UAC leaves the launcher running. Dart FFI clobbers `GetLastError`
  after a non-leaf call, so a decline is read from `hInstApp`
  (`shellExecuteFailureCode`: access denied under runas = 1223).
- **Closing the window during a long task asks first.** `AppSession.confirmClose` is
  `LauncherCrashSession.closeGuard`, consulted by `onWindowClose` and by the
  `AppLifecycleListener.onExitRequested` that macOS Cmd+Q / Dock > Quit reach
  (a refusal there returns `AppExitResponse.cancel`): a download is
  stopped with partial files kept for resuming (#140); only explicit cancel uses
  `MirrorDownloadUndo`. A launcher download is stopped the same way
  (`LauncherUpdateController.cancelAndWait`, `.part` kept) — it runs beside the mirror
  download and may still run after it. An install can only be warned about.
  A running "update here" stage asks too, plugin
  delivery included (not `longTaskRunning`), and so do deliveries still running after
  "finish without waiting" (`isDeliveryRunActive`, also in `exitWouldInterrupt`); its
  questions do not, nothing runs yet. An approved close stops deliveries first
  (`stopDeliveriesAndWait`): none starts and the ones in hand finish, with no time
  limit — a delivery is never cut off. After `closeDeliveryPatience` (10s) the user
  may go back to the tool instead (`keepWaitingForDeliveries` → `resumeDeliveries`);
  downloads are stopped only after that, so going back leaves them running. A lone
  store delivery is waited for the same way, without the first question.
  A guard that throws still closes — X must never go inert.
- **The mirror is checked on every writable start, also with `autoCheckUpdates` off**,
  and again before each `checkOnline` (`LauncherUpdateFlow.checkMirror`). It is a disk
  read, and on the offline machine it is the only way to see a launcher the online
  one downloaded.

**"What's new" travels inside `latest-release.json`, not as its own file.**
The offline machine runs the *old* exe, whose bundled changelog lacks the new
version, so `LauncherSelfUpdater.withChangelog` fetches the file from the tag
and the mirror stores it in `LauncherRelease.changelog`; a separate file would
be deleted by `MirrorJunkSweeper`. A failed fetch never fails the download.

**On macOS the same code replaces the whole `.app` bundle** (`ditto`, never `unzip`)
and does **not** restart: `open` on a bundle swapped under a running app is unreliable,
so the user is asked to reopen it. Two things are easy to drop: `cleanupLeftovers` must
delete the macOS leftovers, which are **directories**
(`.launcher-update-staging/` and `<app>.previous`) and not the two Windows files — each
is a full bundle, so an interrupted update parked hundreds of megabytes on the drive
forever; and the new bundle gets `xattr -dr com.apple.quarantine`, because a zip that
reached the drive through a browser or AirDrop carries the flag and Gatekeeper then
blocks the launcher on a machine with no internet to fix it.

### 5.9 UI and platform

**`launcher_app/macos/` is tracked in git** with non-default settings (product name,
bundle id, sandbox disabled). Never run `flutter create --platforms=macos .` — it
overwrites them. **The launcher's macOS process name must not be `אוצריא`**:
`PRODUCT_NAME` is `Otzaria Launcher` for exactly that reason (table in
`launcher_app/README.md`).

**`launcher_app/windows/runner/` is tracked too, with non-default edits.**
`main.cpp` sets a Hebrew window title and asks for a 1000×720 (logical) **client area**;
`win32_window.cpp`'s `Show()` reads the margins between the window and its client area
(window_manager sets them: with the caption hidden, a fixed 8 physical pixels at the sides and bottom and 0–1 at the top),
adds them, and centres the client area in the primary monitor's work area. When it does
not fit (e.g. 1920×1080 at 150%) it is capped at the work area as a normal window; it is
never maximized because of size, only when the shortcut asked, and even then it is placed
first so that Restore returns to the centred rect (rules in `window_fit.h`). The runner
calls no Windows 10-only API (`GetDpiForWindow` and the like), since Windows 8 is
supported. `main.dart` sets the minimum to 760×560; `FitMinTrackSize` adds
the margins and caps it at the monitor's work area, maximized too. Sizing in the runner rather than from
Dart is deliberate: the runner shows the window only once the first frame is ready, so
resizing or maximizing before `runApp` reveals an empty window early. The runner does
not apply the system dark mode to the frame: it is hidden, and the app is light only.
`flutter create --platforms=windows .` — which CI still runs — only fills in missing files and leaves these alone (verified
2026-08-12), but it drops the `macos` entry from `.metadata`; check `git diff` after.

**The custom title bar is Windows-shaped, and macOS needs the other half.**
`AppTitleBar` (36 high) paints its own Windows 11 caption buttons
(`WindowCaptionButtons`, 46×36, close hover `#C42B1C`); close goes through
`windowManager.close()` and therefore through `LauncherCrashSession.closeGuard`. The
bar is drawn through an `OverlayPortal` into the overlay `TitleBarHost` puts above the
Navigator (`MaterialApp.builder`), so a dialog's barrier never covers it: caption
buttons and dragging keep working with a dialog open, the tools are disabled. On
macOS `main.dart` passes `windowButtonVisibility: true` and lets the system draw its
three round buttons, `AppTitleBar` paints none, and the row reserves
`_kMacTrafficLightsWidth` (dropped in full screen) on the **physical** left (`EdgeInsets.only(left:)`, never
`EdgeInsetsDirectional` — under Hebrew RTL the logical start is the right edge).
Matching the Windows runner, `MainFlutterWindow` centres a 1000×720 window in the
screen's `visibleFrame` and forces the `aqua` appearance.

**Permission failures are diagnosed, not just printed.** Otzaria under `Program Files`
means the launcher's *own* writes fail — the DB apply, the companion assets — while the
Otzaria installer is fine (Inno elevates itself, which is why exit code 1223 is "the
user refused UAC"). `Elevation` recognises that by **OS error code** (5 / `EACCES`),
never by message text: a Hebrew Windows says "הגישה נדחתה". A file merely *in use*
(error 32, Otzaria open on the DB) is deliberately **not** counted — elevating fixes
nothing. The sqlite path has no `OSError` at all, so a read-only DB is matched on
sqlite's own untranslated `readonly database`. The offer is a banner on the home page,
derived from state (`AppSession.offersElevation`), so it lives in one place and never
pops up.

**`Elevation` has two pieces of advice, and only one is actionable per platform.**
macOS has no "run as administrator" — an app cannot elevate itself (`osascript … with
administrator privileges` runs a *shell command* as root, not the app, behind a prompt
indistinguishable from phishing). So `restartElevated` refuses there, `AppSession` never
offers it, and `describe` appends `macHint` (pick a writable location, or grant Full
Disk Access). Detection differs too: macOS returns `EPERM` (1) as well as `EACCES` (13)
for a protected directory, while Windows counts only 5. A removable volume the user never
allowed (TCC) fails the data-folder probe with `EPERM`: `AppPaths.writeFailureMessage`
says where to allow it, and `Info.plist` carries
`NSRemovableVolumesUsageDescription` so macOS asks at all.

**Nothing blocks the UI isolate at startup — on Windows it is the platform thread.**
A synchronous native call there (`sqlite3` FFI, a registry write, `Process.run`)
freezes every frame *and* every Dart timer, so a `Future.timeout` cannot rescue it;
on filtered or antivirus-heavy machines one process spawn costs ~1s (Otzaria issues
#989, #1192). Run startup work after the first frame, never loop `Process.run`, give
every network call an explicit timeout, and move heavy CPU or bulk DB work to
`Isolate.run`.

**Progress callbacks must not reach `setState` unthrottled.** `PatchDownloader` reports
per chunk — tens of thousands of calls for a 1GB download, each of which used to
rebuild the whole widget tree and cost more CPU than the download itself. Module
controllers route progress through `ProgressNotifier.notifyProgress()` (coalesced to
~10/s, last value always delivered). Use plain `notifyListeners` for *state* only.
`notifyProgress` fires the controller's separate `progress` Listenable, not its main
listeners, so `AppShell` no longer rebuilds per tick. Any widget that renders a field
written before `notifyProgress` (byte counters, stage text, sync message/warnings,
export progress) must sit inside `ListenableBuilder(listenable: controller.progress)`,
or it freezes until the next state change.

**`AppShell` builds sections lazily.** There is no navigation rail: the body is
the home page or a sub-page opened from a home tile, the title-bar gear or "?" —
help is a body section hosting the FAQ (`HelpPage` → `FaqBody`), not a dialog.
The stack is `ShellNavigator`'s (`SectionRoute`, `PluginDetailRoute`,
`CustomAppDetailRoute`, `CustomAppsManageRoute`, `FaqEditRoute`, `TaskRoute`);
back button, breadcrumb and Esc pop it, so a detail page's single back leads to
its list. Esc inside a text field only leaves the field (`leaveTextField`). Kept
sections keep their scroll; help resets to the top on each visit. `IndexedStack` builds every child, so the
plugin store — a card grid with one `Image.file` per plugin — was built and decoded at
launch, before the user opened it. Sections are created on first visit
(`ShellNavigator.isBuilt`) and kept after. `IndexedStack` does not disable tickers, so
each built section is wrapped in `TickerMode(enabled: section == current)`; otherwise a
hidden section's spinner keeps requesting frames for the whole operation. The same
wrapper sets `TooltipVisibility`: a tooltip lives in the root overlay, and one
fading out when its section was hidden froze half-transparent over the home.

**Task notifications must stay above the visible action area.** In issue #173,
plugin-install success messages covered "back to home" until they disappeared.
`UiSnackAnchor` in `TaskFrame` and `TaskResult` positions `UiSnack` above the
buttons, including when the task changes while a notification is open. Shell
tests of this behaviour must connect the global `navigatorKey` to render it.

**The safer-mode gate is the navigator's, for every route that puts Settings on the
stack.** `ShellNavigator.canEnter` (`AppShell._canEnter`) asks before Settings,
`CustomAppsManageRoute` and `FaqEditRoute` (help over Settings, so "back" lands
there). A gate inside `SettingsScreen` stayed open for good: the built screen never
leaves the `IndexedStack`. Help is open, but not its edit mode; so is "Otzaria —
advanced" (`OtzariaAdvancedPage`: reinstall and install folder act on this machine),
Its tile and Settings link both `select` it, never stacking it on Settings. Details: `launcher_app/README.md`.

**At startup only two dialogs: the crash prompt and, once per drive, the
"several computers or only mine" question** (§5.4; maintainer, 2026-10-26: a
home row went unseen). It waits for the crash prompt in `DialogQueue` and for
the startup check (the welcome view is already up); never on a read-only drive
or with safer mode locked; Esc asks again next launch. Everything else that
used to pop up is a home row (reports, plugins, custom apps, launcher,
elevation); other dialogs answer a click (smart-search consent on "update
this computer", §5.4).

**"Check now" is `checkAll` then `checkOnline`, and `checkAll` can install.** With
auto-install on, `_autoInstallIfEnabled` starts an install without a dialog — so the
hero's retry for an app error calls `otzaria.checkForUpdate` only. The status-bar
link, the hero's "check again" and the action share one block (`checkNowBlocked` =
`longTaskRunning`), the startup check counts as running (`isCheckingNow`), a
read-only drive runs `checkAll` only, and Ctrl+R/F5 stay local-only
(`AppSession.checkNow`).

**Nothing the home shows on an offline machine says "internet".** Not connected is
the normal case (§1), so it reads "not connected" / "the connected computer", and
text shown on both machines is worded for both (maintainer decision). The hero
repeats nothing the status bar shows; "checked at" there is the last successful
online check, on a connected machine only.

**Store images must pass `cacheWidth`.** Without it Flutter decodes at source
resolution; a 1200×800 catalogue image is ~3.8MB of RAM, times every plugin. See
`decodeWidthFor` in `screens/store_kit/store_visuals.dart`. Related: the grid is a
`SliverGrid` inside `StoreBody`'s `CustomScrollView` — it was a
`GridView(shrinkWrap: true)` inside a `ListView`, and `shrinkWrap` disables
virtualisation, so every card was built regardless of the viewport.

**Store cards live in a fixed-height grid, so nothing inside may grow.**
`StoreGridDelegate` gives one column of row cards below 772px of content and two
columns of tile cards above it (the mockup's 820px container query), with
`mainAxisExtent` from `storeRowCardExtent`/`storeTileCardExtent` — a fixed part plus a
part multiplied by the text scale. The layout is computed in the delegate, not a
`SliverLayoutBuilder`, which would rebuild the grid on every scroll frame. Inside the
card the description always reserves two lines, the meta line is one clipped row whose
items ellipsize, and the tile's action is `Flexible`. The search row stacks the
installed filter under the search field below `600 × textScale`. The "כרטיס עמוס" test
in `screens_test.dart` renders the heaviest card at four widths, both languages and
five text scales.

**`StoreBody` takes slivers only, and nothing nests a scrollable inside it.** A
`SliverList` with a fixed child list builds every child up front, re-creating the
eager-image problem. Categories are a wrapped row of chips above the grid (there is
no sidebar), screenshots are one large image with dots rather than a horizontal strip,
and the website's mobile-style horizontal card rows were deliberately not ported — a
nested horizontal scrollable swallows the mouse wheel and makes the page feel frozen.
`StoreBody` also supplies a transparent `Material`, so its fields and ink work outside
a `Scaffold`.

**The store is the website's catalogue page, not its curated home.** One page: title
with "refresh" (only online and on a writable drive; progress is a card in the page,
not an overlay), local search (final letters, niqqud and geresh ignored, matches
highlighted — `services/store_search.dart`), an "all / installed / not installed"
switch (plus a "new (N)" segment while there are new plugins or it is
selected), category chips, a collapsed "more filters" (stability and tags),
the updates bar, the grid, and "advanced" (store-app export on Windows, reload
from the drive).
The site's curated home (featured row, per-category rows) is not ported.

### 5.10 Error reports (offline → online)

Otzaria queues book, app and plugin reports it could not send; this package carries
them on the drive. **Otzaria is not changed for this**: the launcher reads and writes
Otzaria's own queue in `user_state.db` directly and builds the request body itself —
every `sqlite3` call inside `Isolate.run`, the offer after the first frame (§5.9).
UI for *Otzaria's* reports: a "reports" tile on the home page that appears only when
there is something to collect or send, and the reports page behind it — "collect from
Otzaria" (`collectReportsToDrive`: the disclosure above the button is the consent, so
a category it did not show is not collected — it recounts instead) and **one** upload button
(`ReportsPage` → `uploadAllReports`, reports only). `ReportOfferCoordinator`
still decides *when*, but its `perform` only counts (`recountReportsToCollect`); nothing
is collected without a click. The upload button appears only while some module's last
online check succeeded (`onlineState` / `connectionOf`); otherwise only a caption says
reports are waiting. The same page keeps "report a problem with this tool"
(`AppReportDialog`). The launcher's own queue, history and delete (`AppReportsPanel` behind
`AppReportsRoute`) live **under Settings**, behind the safer-mode password, and
the row appears only on a machine whose online check succeeded: an offline
machine never sees what is waiting to be sent (#390, #392). Paths, table
layout and the transaction are tabulated in `error_reports_manager/README.md`.

**The report dialog attaches images by file picker or Ctrl+V.** `ImageClipboard` (`image_clipboard.dart`) reads the Windows clipboard by FFI — registered "PNG", `CF_HDROP` image files, `CF_DIB`/`CF_DIBV5` encoded to PNG by `dibToPng` — and goes through the picker's limits. Ctrl+V attaches only when the clipboard holds an image and no text, so pasting text is untouched. macOS has no paste: no plugin, so no button.

**The launcher's own reports are a port of Otzaria's app reports, told apart
by `product`.** `AppReportService` stamps `"product": "offline-update"` on
its bodies; the site routes on it, and a report without it is Otzaria's — so
`UserStateReportQueue` and `ErrorReportUploader` strip it. Like the search
feedback below, it uses the network unprompted (maintainer decision, 2026-10-09).
The queue is `<stateDir>/reports/launcher`, never under `mirror/` (on a
read-only drive it stays on that machine); a transient failure keeps it
queued. Code: `lib/src/launcher_report/`, `launcher_app/lib/src/app_report/`.

**A crash is a leftover `logs/session.lock` plus fatal evidence in
`launcher.log`.** The lock is opened early (`LauncherCrashSession.begin`,
also when detection fails) and every orderly exit must clear it
(`closeWindow`, `exitCleanly`, `onExitRequested`) — miss one and every run
looks like a crash. A lock from another `host` is overwritten, never
prompted. The prompt waits for a free dialog without a time limit. The
default is `always` (maintainer, 2026-10-26), with a snack after sending;
`fromJson` turns a stored `ask` from schema ≤14 into it. Evidence
rules and **known limitations** (Windows logoff, native crashes):
`error_reports_manager/README.md`.

**One launcher per state folder: `logs/instance.lock`.** `main` takes an
exclusive OS lock on it (`InstanceLock`) right after `AppPaths.resolve`, before
any state is read; a second launcher on the same `stateDir` focuses the first
one's window and exits before it touches anything. Without it, the second one's
startup recovery deleted the first one's `<db>.new` mid-extraction and its sweep
deleted in-flight assets. The OS drops the lock when the process dies, so a crash
never blocks the next run; the attempt retries for ~2s so a self-relaunch
(`restartElevated`) is not mistaken for a duplicate. Only a real contention code
(`isContention`) counts as "already running": a drive whose filesystem cannot
lock runs unguarded rather than refusing to start. The write probe in
`AppPaths` is per-process (`.write-test-<pid>`) for the same reason.
**One launcher per PC session too: `Local\OtzariaOfflineUpdate`.** The file
lock is per drive, so two drives could apply to one `seforim.db` at once.
`InstanceLock.acquireMachineWide` owns a named mutex (`CreateMutexW` +
`WaitForSingleObject(0)`, no `GetLastError`, which Dart FFI clobbers). `Local\`
is per logon session, so another user's launcher is not seen. An elevated
holder makes `CreateMutexW` fail for a normal one, hence the
`OpenMutexW(SYNCHRONIZE)` fallback; a mutex that cannot be opened at all runs
unguarded, like the file lock.

**The background flush must never fail loudly.** A disk error goes to the
injected `log`, never an uncaught error — that line is itself crash
evidence. History is saved before the queue file is deleted, a `sent.json`
read error aborts the write instead of meaning "empty", and queue
JSON/base64 runs in `Isolate.run` (§5.9). The rest (quota, joining, 409
limit): the same README.

**What leaves the machine is redacted, and the preview is the sent report.**
The README lists what is masked and that file names can still appear in the
log excerpt.

**The report draft lives on the machine, never on the drive.** It is saved
unredacted with screenshots (#290), and a drive draft would open for the next
person who plugs it in. `AppReportsController.forState(machineDir:)` takes
`AppPaths.machineStateDir`; no machine dir means no drafts — not `stateDir`.

**The one-time explainer is separate from the count, and loaded before it.** The
count needs pending reports; the explainer is for everyone, once per computer — a
notice on the home page (`AppSession.showsReportsIntro`) until "got it"
(`dismissReportsIntro`), and `_prepareOffer` awaits its load. "Shown" is
`NoticesSeenStore` (`notices_seen.json` in `stateDir/logs`, per hostname; the next
one-time notice adds a key, not a file), written only *after* the tap.
Read-only drives get it too, with a text saying collecting is impossible there.

**The request body is a port, and it must be kept in step with Otzaria.**
`lib/src/port/` translates `toApiPayload`, `apiErrorDetails` (the fallback block, word
for word), `contentDigest` and OCJ-1 from Otzaria's `lib/models/direct_error_report.dart`
and `lib/utils/canonical_json.dart`, plus `AppReport` and `PluginReportRecord`.
`port_test.dart` compares against vectors produced
by Otzaria's own code (commit named in the fixture); a change there must be re-ported
and the vectors regenerated, or the server receives a body Otzaria would never send.

**Link proposals travel in their own queue kind and need the server's
acknowledgement.** Otzaria dev keeps `link_target` reports in
`error_reports_queue/pending_link_targets`, away from old collectors that
would read them as free text. `UserStateReportQueue` reads that kind too, and
`ErrorReportUploader` removes such a file only on a 2xx carrying
`link_target_supported: true`; any other answer (an old site that filed it as
free text, a rejection) keeps it on the drive and the batch moves on — it was
already posted once, and a 2xx is retried at most `maxUnconfirmedAnswers` times.
Port: `port/link_target_report.dart`.

**Never write to a DB we do not understand.** A `reportsQueueFormat` other than 1 or 2 in
`otzaria_capabilities.json` (or, without that file, `PRAGMA user_version` above
`UserStateReportQueue.knownSchemaVersion`), a missing `pending_reports` table, or a
book report's `schemaVersion` above 2 all mean "no offer" and no write. A leftover
queue `.hive` does **not** block: current Otzaria no longer migrates Hive, so a file
left behind blocked collection forever. Only a box whose last `pending_reports` frame
is a non-empty list (`hivePendingReportCount`, read from hive_ce's frame format), with
no rows of its box in the DB, is reported — once per computer (`NoticesSeenStore`). The DB and its
folder are never created. Unsendable reports (`isSendable`, Otzaria's own export filter
plus the 256KB book limit), invalid app/plugin records and oversized app requests
stay in the queue. App attachments travel in the outbox, not the sent history.

**Count a live queue only in WAL, and collect only with Otzaria closed.**
In #287 a rollback-journal reader blocked writers, and a WAL reader held
through attachment validation blocked checkpoints. `UserStateReportQueue`
releases the read before validating each row. `AppSession.recountReportsToCollect`
keeps the previous count when unknown and discards superseded results.
`ReportOfferCoordinator` waits for dialogs and tasks (including 3s after
launcher-initiated closure), even with auto-check off. See the launcher README.

**Smart-search feedback syncs in the background; only successful collection
shows a home notice, without buttons or a count.** Maintainer decisions
(2026-10-21, 2026-10-29): collect with Otzaria closed and existing consent,
then upload, even with auto-check off.
`SearchFeedbackAutoSync` waits on `_offers.busy`, never the dialog queue, and
retries after `retryAt()`. A no-connection backoff stays in memory
(`reachedServer: false`) — on the drive it delayed the online upload.
Self-update and elevation call `stopAndWait()` first. Keep report flows separate.

**File first, then `markPendingReportAsSent` in one `BEGIN IMMEDIATE`.** A crash
between them leaves the report pending and it is rewritten next time; the reverse order
could mark it sent with no sendable copy. A row changed since it was read, or one whose
marking threw, is skipped and its file discarded, so the outbox mirrors Otzaria. The
sent counter lives in the same DB (`lists`), so it is updated in the same transaction;
nothing is written to Hive.

**One report per id (`_sendable` dedupes).** Marking deletes *every* pending row with
that id, so a second same-id row found its row gone and discarded the file the first
had just written — a lost report (QA, reproduced). An id moved in the run is never
discarded.

**The outbox is `<stateDir>/reports/outbox`, never under `mirror/`.** Collected reports
are marked sent in Otzaria — its sent history keeps them too, but only the last 100 —
so the outbox is the only copy that will be *sent*;
`MirrorJunkSweeper` and `MirrorDownloadUndo` delete whatever no manifest names.
A test in `mirror_junk_sweeper_test.dart` pins it.

**8 requests, then 65s measured from the *end* of the last one — and it outlives a
stop.** The server allows 8 a minute per IP; timing from the batch's start let one slow
request shorten the real gap. `ErrorReportUploader` keeps `_lastRequestEnd` for the
session, so "stop, resume at once" still waits. A 429 anyway waits a full window and
retries the same report (`maxRateLimitRetries`). Stop is immediate, mid-wait and
mid-request: the in-flight POST is aborted (`AbortableRequest`, also on timeout), the
file stays, and a re-send of what the server already got answers `duplicate`.

**Only a 2xx whose body is a JSON object with `success:true` deletes a file as sent
(a filter's 200 HTML page must not); 400/409/413/422 and an endpoint other than the
three `https://otzaria.org` report paths (no query) delete it as rejected; anything else keeps it and stops the run.** A first 409
means "this content was not ingested under that id": as in Otzaria, the report gets a
new id (`report_id` / `reportId`), is rewritten in the outbox under it, and is re-sent
once. A 503 `{"error":"shabbat"}` stops the run with its own message. A drive
file can come from anywhere, so the endpoint is checked before any POST — and before
the rate-limit wait, since it is not a request. Rejection reasons go to the log only.
Schema 2 app reports retain their full outbox file on server rejection and stop with
a visible message; their 10 MiB per attachment / 20 MiB total policy never strips a
minidump or truncates diagnostics/logs. Validation precedes sending, and the 128 MiB
request envelope covers JSON escaping. Existing schema 1 behavior remains below.

One legacy exception, as in Otzaria: a schema 1 app report carrying the consented crash `minidump`
that gets a 413, or a 422 naming `attachments.minidump`, is re-sent once without the
dump (after the window wait), and only that answer decides the file's fate. If the
run stops after the dump was dropped (a transient answer, a timeout, a network error or
a stop), the file is rewritten without the dump, so the next run does not upload it
again. The dump travels in the outbox like the other attachments and never into the
sent history.

---

## 6. Verification status

Read this before claiming something works. The package READMEs each carry a "what was
actually verified" section — trust those over assumptions, and update them when you
verify something new.

| Area | Status |
| --- | --- |
| `otzaria_downloads` | Unit-tested plus real local HTTP transport on Windows. Interrupted transfers resume and cancellation is bounded. Not verified against production servers. A removable drive was measured only partly: `PatchDownloader` alone, a local server, one USB drive (`otzaria_downloads/README.md`); the full app flow and the write-speed probe were never run on a drive. |
| "Damaged drive" classification (errno 1392, `StorageCorruptException`) | Unit-tested only — never seen from a real failing drive |
| Smart-search catalogue install | Tested with a fake engine and synthetic catalogue fixtures, plus native 7.0.1 identity validation on Windows. No live Otzaria install or ONNX inference was run. |
| `WindowsExeVersionReader`, `WindowsInstallRegistry` | **Run against a real install** (`otzaria.exe` 0.9.96+90960, Windows 11, 2026-08-10) |
| `otzaria_manager` on macOS + launcher build/run there | **Verified** against a real `otzaria-macos.zip` — but that predates the custom title bar and `RunningOtzariaLocator._probeMac` |
| `ZstdFileDecompressor` | Verified against real libzstd on Windows (`library_manager/test/zstd_file_decompressor_test.dart`) — **not** on a full ~1GB DB. `flutter test` never builds the plugin binary, so `_openLibrary` falls back to `ZSTD_LIBRARY_PATH` and then the system `libzstd`; the zstd tests load it through `nativeZstd()` (`test/support/zstd_fixtures.dart`), which skips without it unless `REQUIRE_NATIVE_ZSTD=1` — set on the Linux `analyze + native zstd (linux)` CI job, so there they run instead of skipping. Locally on macOS: `ZSTD_LIBRARY_PATH=/opt/homebrew/lib/libzstd.dylib` |
| `LibraryUpdateApplier` on Windows | Not verified on real hardware (full ~1GB download, delta chains, the running-Otzaria probe) |
| `RunningOtzariaLocator` FFI half (`QueryFullProcessImageNameW`), Windows `.db` picker filter | Not verified |
| Microsoft Defender updates | Unit- and widget-tested. The PR author verified redirects, registry reads, signatures and scanning on Windows; no real offline installation/UAC flow was run. The documented verification-to-elevation TOCTOU window remains. |
| Plugin store round trip | Unit-tested only — never a real `sync()` against `otzaria.org`, a USB trip, and `install-local` against a real Otzaria |
| Existing custom-app detection (§5.7) | Unit- and widget-tested; real Windows registry, executable scan and version reader found an existing VS Code 1.144.1 from a record without detection rules or an install folder (2026-11-04). No install or launch; Zayit itself was not installed on the test machine. |
| Launcher self-update | Dart side unit-tested end to end (GitHub client against a mock, mirror round trip, location fallbacks, a real swap in a temp dir asserting `OtzariaData/` survives); `stub.c` compiles clean at `/W4`. **Never run for real**: a published tag found by a shipped exe, the `--after-update=<pid>` wait, the re-extract over a live `app-files\`, the macOS bundle swap |
| Offline-only rework (drive-only checks and installs, exe-adjacent data folder, app mirror, `prerelease` channels) | Unit-tested and analyzer-clean only. Not run on a real removable drive, a genuinely read-only folder, or `OtzariaAppMirror.sync()` against real GitHub; whether the trimmed mirror suffices for a real offline apply is unconfirmed |
| Read-only drive mode (issue #25) | Same — write paths traced and unit-tested, never run from a drive with its lock switch on |
| Latest-only app and launcher updates | Unit-tested and analyzer-clean; no real removable-drive install was run |
| Companion assets (mirror against the three real repos, installer into a real library folder) | Unit-tested only |
| `OtzariaSettingsReader` against a real `app_preferences.hive` | Unit-tested only |
| Smart search and training feedback | Unit- and widget-tested, including the background collect/upload schedule. Real Windows v34 vectors (1.99GB unpacked) and model repair installed with native engine 6.0.0 into an isolated NTFS USB folder on 2026-10-29; a repeated check performed no writes. Details: `library_manager/README.md`. Still not exercised in a live Otzaria install, a USB trip, or the production feedback endpoint. See `error_reports_manager/README.md` |
| Combined first install (app wizard → auto-close → library), replacing the FULL package | Unit-tested only — the dialogs and the ordering are covered, but never run against a real wizard on a machine with no Otzaria, and the auto-close path has not been seen working. `otzaria.iss` was read to confirm `/NOLAUNCH=1` cannot clear the finish-page box |
| Custom title bar (`window_manager` with the native frame hidden) | Unit-tested only, on either platform |
| Error reports (§5.10) | Unit- and widget-tested only — against a DB built with Otzaria's schema and vectors from Otzaria's own code; never against a real installation's `user_state.db`, nor the real `otzaria.org` endpoint |
| The launcher's own reports and crash detection (§5.10) | Unit- and widget-tested only — `MockClient`, temp dirs; never sent to the real endpoint, and the close hooks (`setPreventClose`, `onExitRequested`) never run on real Windows or macOS |

**The macOS pass of 2026-09-14 is analyzer-clean and unit-tested only.** It closed six
places where a Windows fix had no macOS twin — the data folder landing inside the
`.app`, the launcher adopting its own bundle as Otzaria, Windows-11 caption buttons
drawn on a Mac, a window opening below its own minimum size, a bundle swap under a
running Otzaria, and Windows-only advice on a permission failure — plus the self-update
leftovers and the cross-platform mirror reads. Every one is covered by tests that run on
any host (the platform is injected, and the launcher suite runs in the macOS CI job as
well as on Windows), and **not one has run on real Apple hardware.**
Treat the whole list as "should be right", not "was seen working".

---

## 7. Communication

**Talk to the maintainer in Hebrew — every message, from the first to the
last, including progress updates between tool calls.** The maintainer asked
for this explicitly (2026-09-24) after replies drifted into English
mid-session. Code, identifiers, commands and this file stay in English.
