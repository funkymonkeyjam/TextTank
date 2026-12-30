# Native build and evidence

Only arm64 is currently built and checked. The minimum system version and canonical architecture come from `Dependencies.lock.json`, validated by `scripts/build_config.py` for the shell, generator and engine builder; the minimum is macOS 27.0. `scripts/check-runtime-linkage.py` runs in every build and rejects, by name, any code image in the bundle (the app, its Debug dylib, each embedded framework and the `tt` helper) whose `LC_BUILD_VERSION` minimum differs from the lock, and an `Info.plist` whose `LSMinimumSystemVersion` differs. Testing ran on macOS 27.0.1; a separate macOS 27.0 host was not tested. No Developer ID identity, entitlement or notarization flow is configured. Review bundles remain ad-hoc signed, incomplete previews.

Run `scripts/build.sh`, `scripts/test.sh` and `scripts/test-performance.sh` in that order. Debug is the default. Use `CONFIGURATION=Release` for the production build and matching packaging. Native check clients use Debug module metadata with testability; Release keeps optimization and `ENABLE_TESTABILITY=NO`. The generator and Info.plist use matching configuration paths and deployment settings. Regenerate with `python3 scripts/generate-project.py` after adding or moving sources; CI rejects project drift.

Bootstrap verifies the complete upstream Scintilla 5.6.9 tree, then applies the pinned Scintilla patches, including Cocoa pointer tracking, text viewport sizing, long-line layout and document-wide case conversion, from `Dependencies.lock.json` in order in a private copy. It verifies the digest and complete result of each patch before publishing under `build/scintilla-source/`. Xcode selects this tree and keys its intermediates by patch identity and configuration. Artifact validation checks the selected compiler sources and original upstream pins. Lexilla is copied from the already verified source manifest into `build/vendor/<configuration>/lexilla-work/`, where make writes its objects and archive. The shared Vendor source checkout is never a build-output destination. Copied source bytes are refreshed; unexpected files are rejected; all private Lexilla objects are rebuilt on every build invocation, so changes to flags, compiler or transitive headers cannot reuse stale objects.

EditorBridge compiles the C runtime from Tree-sitter 0.27.2 and the native parsers and scanners for the first language group. The dependency lock names every grammar source file, source revision and archive checksum. Bootstrap verifies the individual files after extraction. The generated Xcode project builds each parser and scanner separately with its own headers. The first group covers Python, JavaScript, TypeScript and TSX, JSON, HTML, CSS, C, C++, Swift, Rust, Go, Java, Ruby, Shell, YAML, Markdown, SQL and XML. The native bridge suite links against the built framework and parses the shipped cleanup recipe and an incomplete JSON edit. The second group covers TOML, INI, CSV, diff, PowerShell, Windows batch, Perl, Lua, R, Dockerfile, Makefile, C#, PHP, Kotlin, Dart, Scala, Objective-C, SCSS, Vue, Svelte, GraphQL, Zig, Elixir, Haskell, OCaml, Julia, Nix, Clojure and Erlang. The build also includes HCL and Terraform, LaTeX and reStructuredText. The app bundles the native grammars locally. The LaTeX package has an explicit archive root. The same file manifest and extraction checks apply. TextTank bundles its own capture rules for HCL and Terraform, LaTeX and reStructuredText. The bridge suite compiles the bundled rules and checks the text ranges they recognize. Applying those ranges to the editor is a later change.

Each native suite remains a real script with explicit test sources, defines and layering boundaries. Native bridge, search and user-lexer implementations come from the validated signed application frameworks; checks do not recompile them. Swift checks compile Tests sources only and import the actual built Core/Runtime modules; pure Core suites do not import Runtime or AppKit. Do not compile two suite/probe scripts concurrently in one checkout: their final check-binary and log paths remain shared.

The document-check executable drives many owned document-window transitions without running the normal application event loop. A long CLI prefix on this Mac accumulated AppKit animation workers and blocked native save-panel creation; the same prefix from the accepted pre-catalog source reproduced it. The document test supplies an explicit owned dependency that disables only its document-window transition animations; product compilation has no `TESTING` flag. Document windows now disable open/close transition animation in production as well, per the owner's DS-D7 follow-up; native save panels, review sheets, close routes, Cancel actions and deadlines remain unchanged. Functional check results do not certify physical transition animations. Diagnostic controls and source identities are execution evidence, not source-archive package certification.

`scripts/test-documents.sh` compiles one native check executable, then always runs seven
required processes: the existing document checks and configuration input accessibility
checks (`--configuration-input-accessibility`), plus Stage 0 workspace checks (`--tab-workspace`) and Stage 1 tab-command checks (`--tab-commands`), plus Stage 2 organisation checks (`--tab-organization`) and Stage 3 group checks (`--tab-groups`) and Stage 4 integration checks (`--tab-integrations`). All five tab processes copy the byte-identical compiled check client into an owned app bundle with the selected product document-type metadata, a private bundle identity and no Finder-handler rank. It uses an owned NSApplication event loop for native save/close/full-screen behavior and explicitly foregrounds that owned client before the unchanged key-window/full-screen assertions. Cooperative `NSApp.activate()` can decline foreground activation even on an available desktop; the fixture uses AppKit's explicit foreground call, while production activation stays unchanged. The two prior processes retain their original CLI lifecycle. Each retains its own watchdog, status
and normal completion marker; a failure in any process fails acceptance. All seven processes create
their owned support directory and document controller before `NSApplication`, check
singleton identity. The two CLI processes use accessory activation; the five owned tab app processes use regular activation to exercise native window/review behavior. The complete test
runner records 57 suites: all 54 accepted Wave 4/Foundation suites plus D1 Core layering, projection behavior and native controller checks. `scripts/test-review.sh` uses actual signed canonical Core/Runtime modules; diff work runs detached from MainActor, while native capture/application use owned isolated documents.
A combined CLI prefix failed native review/save-panel creation with saturated AppKit
animation workers; paired controls passed the full original document checks and all
input checks in separate processes on identical product bytes. This isolates test
process state without omitting assertions, changing deadlines or changing sheet or document behavior. The later DS-D7 production animation policy is independent of that process-state isolation. It does not establish a universal framework cause.

The isolated toolbar fixture exercises synchronized windows, display modes, visibility and actual overflow actions. AppKit emits `NSToolbarLabelStack` constraint-invalidation runtime warnings during this sequence. Removing the added accessibility assignment/traversal or toolbar KVO observations did not remove them, and a smaller matched AppKit-only control did not reproduce them; their cause is not established. Subsequent viewport, dispatch, UUID and Undo checks pass. These runtime messages are retained separately from compiler diagnostics and do not establish physical layout or running-app accessibility certification.

Acceptance records a clean starting git tree, runs every suite even after a failure, refuses native exit-zero runs without their normal completion summary, then compares the final tree and dirty state. The exit code and acceptance-log hash are recorded atomically. A source archive without its own git checkout root can run checks but cannot produce a stable source-tree claim; an unrelated enclosing repository does not supply that identity. Packaging requires matching clean-tree evidence and the original log hash. It also uses the authenticated GitHub CLI to verify successful strict acceptance on the same Git tree. The default lookup selects a successful native run on the package commit. For a PR head with the same tree or a specific attempt, set `TEXTTANK_CI_RUN_ID` and optionally `TEXTTANK_CI_RUN_ATTEMPT`. The CLI needs read access to repository contents, Actions artifacts, jobs and logs. Unavailable or expired hosted evidence stops packaging. Public logs normalize local filesystem prefixes and retain both original and public log hashes.

Dependency acquisition verifies pinned size and SHA-256 before atomic publication. Extraction rejects unsafe member paths, links and special files, verifies the entire pinned source tree and publishes it only afterward. Extra vendor source files are rejected; only historical Lexilla object/archive outputs and Finder metadata are allowed outside the manifest. The normal existing-source build requires no download.

Packaging stages on the delivery filesystem and removes its stage on failure. After a successful delivery it retains only the newest timestamped previous delivery. The launcher verifies an archive checksum before extraction, waits for the launched app to exit and cleans its temporary copy; interruption keeps the possibly running copy rather than deleting it. Agents test these scripts with isolated synthetic candidates and never invoke the actual app launcher without explicit permission.

`build-pipeline-checks` adds isolated fault scenarios for archive/extraction boundaries, extra sources, stale headers, bad configuration/arguments, mismatched or tampered evidence, public log paths, retention, resource/license inputs and the strict icon renderer. It supplements all existing native suites.

Review packaging defaults to Release and rejects Debug. The package manifest records the optimized build configuration and the digest of its validated Release artifact manifest. The copied app must match the verified producer entry for entry. The ordinary development build and native test defaults remain Debug.

Product documentation is copied from the explicit `REVIEW_DOCUMENTS` list in `scripts/package_review.py`; session prompts, run-state and dated worker notes are not review docs. The legacy `render-audit-report.swift` is retained because external callers are unknown; it is not part of build, acceptance or packaging validation. Its presence in a project source archive is not a claim that it produces current candidate evidence.

The generated graph includes NativeSearch, a Foundation Objective-C++ framework. Canonical
builds embed and ad-hoc sign it before the application, retaining fatal signing and strict
verification failures. Its public module exports only TTSearchEngine.h.

The build also inspects actual application code images (including the Debug dylib) and
NativeSearch install names before signing. Embedded runtime dependencies must use @rpath;
an absolute /Library/Frameworks dependency fails rather than passing build-only evidence.

EditorBridge builds the editor bridge and user lexer once for the application target,
linking the existing pinned engines. Its module exports TTEditor.h; it is signed before
the app alongside NativeSearch and Scintilla. Checks compile no product source copies.

Native check clients now link the actual signed application EditorBridge, NativeSearch and
Scintilla artifacts. `runtime_artifacts.py` records separate Debug/Release manifests after
strict signing and rejects changed source/configuration/header bytes, additional untracked
build inputs, pinned dependency changes, compiler/SDK differences, altered module metadata
and changed app files before reuse. Each linked native image is resolved and hashed inside
the check process, and required image-proof markers accompany normal suite completion.
For an exact-source archive build, pass its `build/artifacts/Debug/manifest.json` through
`TEXTTANK_ARTIFACT_MANIFEST`; current checkout inputs must still match. This establishes local
input/artifact identity, not archive binding, source stability or package provenance.

Dependency inspection failures are fatal for native check executables; a missing inspector
cannot turn required image proofs into an empty list. The user-lexer provenance suite keeps
its eight contracts: the former second-compilation assertion now checks delegation to the
actual signed EditorBridge producer, with canonical per-file C++ flags and hashed compiler
log, response files and object evidence. Existing source/patch/upstream contracts remain.

Before compilation, canonical builds capture actual resolved settings for every application
project target, the pinned Scintilla target and source/toolchain inputs; recording refuses before/after differences.
User-lexer compiler evidence is immutable and scoped to that object: actual dependency-file
source/header bytes, effective options after response expansion, C++ target settings, clang/SDK
identity, response files and object bytes. A normal incremental build may retain this evidence
when the C++ producer remains valid while recording new whole-product inputs for Swift changes.
The build does not force routine recompilation to manufacture a fresh compiler log.

Core membership is declared once in scripts/core_sources.py and consumed by the generated
project. Debug checks import the build-produced Core module
metadata and link the actual signed embedded Core/NativeSearch images, with package name
TextTank. Release retains normal optimization and ENABLE_TESTABILITY=NO. Header/module
metadata remains separately hashed; code-image path/hash evidence is required for Core too.

The Runtime target builds all UI/document/service code once, and the executable is a thin
bootstrap. Native check clients import the matching build-produced Debug modules and link
actual signed embedded Runtime/Core/native code. Check compilation pins the artifact's SDK;
there are no product source arguments or product TESTING flags in the suite scripts. The five
required DocumentChecks processes install explicit owned effects before the document-controller
singleton and NSApplication; owned window animations are disabled through that dependency,
while production defaults disable document-window transition animations and retain real sheet/save behavior.

Actual Swift producers and all test compilers retain Swift 5 and warnings-as-errors with
complete concurrency checking. `compile_diagnostics.py` also rejects emitted first-party
Swift warning/error headers when a Swift 5 compiler returns zero. The guard suite runs an
actual good/bad AppKit actor-access compiler pair and checks the resolved producer settings;
intentional negative compiler output is retained separately from normal build diagnostics.
This does not certify other toolchains or macOS runtimes. CI has one job, the required `native` check on Xcode 27.2. The advisory Xcode 16.4 job on a macOS 15 runner was retired with the macOS 27.0 minimum because it cannot launch the app; `scripts/build.sh --advisory-swift-warnings` and `TEXTTANK_WARNINGS_AS_ERRORS=0` remain only for inspecting a new toolchain by hand and never produce acceptance evidence.

Before signing, canonical builds retain immutable per-image link records: the real Ld event,
working directory, driver and expanded response arguments, exact file-list bytes/order,
source-to-object maps, object/library hashes and actual linker dependency selections. The
LexUser compiler object and canonical Lexilla archive must each enter EditorBridge exactly
once. Generated Scintilla version code, the Debug executor archive/section inputs and the
empty preview auxiliary have explicit roles. Xcode's empty preview link may share an
overwritten dependency-info path with the real Debug application; that file is never
attributed to the preview's library selections.

The schema-3 manifest separately binds pre-sign linked identity and final signed image
hashes/UUIDs, all embedded code, and the full per-image load/reexport/weak-load/runpath
closure. Every non-system dependency must resolve inside the selected app; platform shared
cache paths remain valid without standalone disk files. Unexpected code, escaping paths,
wrong install names, forbidden Core/native UI edges, cycles and failed inspection reject.
Artifact reuse re-queries resolved settings at the selected build root and rechecks inputs,
metadata, code, retained producers and strict signing. It never queries a different source
project or searches for a substitute cached build. A valid no-op may reuse the same scoped
link/C++ producers; a changed input or missing producer cannot invent a successful link.

If an actual Swift compile changes source bytes but emits a byte-identical mapped object
without a new Ld event, the original link record stays immutable. A separate immutable
compiler refresh must retain the exact target and absolute SwiftCompile primary source,
actual driver/response/compiler/SDK/settings, source/output-map hashes and the identical
object. Driver file-list membership alone cannot prove that refresh. Missing primary
evidence or changed object bytes reject reuse.

`scripts/test-preview.sh` type-checks and runs the preview core checks (`Tests/PreviewCoreChecks.swift`, fixtures in `Tests/Fixtures/preview/`) against the built Core image. The standalone page encoder uses Image I/O and Core Graphics. The checks import neither Runtime nor AppKit; `docs/preview-model.md` describes the dialect, policies and limits they pin. `scripts/test-preview-ui.sh` builds `Tests/PreviewNativeChecks.swift` against the signed frameworks and runs the Source, Preview and Both checks in an owned accessory application: mode round trips, unsaved rendering, the web view's script, network and local-file rules against a loopback listener that must see no connection, the table and tree, staleness, lifetime, limits and session records, and switching from the tab's menu and mark, Toggle Preview and each format's Open in setting. It waits on explicit completion signals rather than on key-window state, so it runs with the screen locked. `TEXTTANK_PREVIEW_SNAPSHOTS=1` also writes pictures of each preview to `build/tests/` for a person to look at.

D1 adds `scripts/test-compare.sh` using signed canonical Core/Runtime/EditorBridge images. Controller checks create owned documents/files and inject a named private pasteboard only under `TEXTTANK_TEST_PASTEBOARD=1`; they never inspect the general clipboard. Pure projection checks reconstruct both sources from side/unified/segmented mappings. Physical keyboard, wrapped reading and VoiceOver speech remain separate observations. `docs/compare-model.md` is included in the explicit packaged review documents.

The D1 controller client also uses a byte-identical owned app wrapper and the actual NSApplication event loop; key-window command-routing assertions require genuine native key state. The whole menu tree is one golden fixture, `Tests/Fixtures/menu-tree.json`, rewritten only with `TEXTTANK_WRITE_MENU_FIXTURE=1` for a reviewed change to the menu map; action targets are checked by command identity, not position.


D2 adds merge-core-layering, merge-checks and merge-controller-checks, for60 named suites while retaining
all57 D1 names and seven document processes. Tests import the canonical signed Core/Runtime/native
images. The pure suite uses independent descending subset replay and an independent serialized LF
patch reader, frozen two-strategy corpus/sequences plus owned installed-Git interoperability fixtures.
The native suite first checks the sole applier/clone Undo and staged-output failures, then destination/
selection/recompute/encoding/clipboard/file/sheet controls. Default production policies and explicitly
selected512m/30s headless correctness profiles are separate; final F0 admission never increases.
Production Release remains optimized/non-testable. Counts describe registration; candidate results and
physical/platform limits remain in exact validation evidence.

## Bundled application smoke

Run `scripts/test-bundle.sh` after `scripts/build.sh` with the same configuration. The normal native suite exercises the Debug bundle and the review package wrapper exercises Release. The check verifies the expanded property list, copied resources, compiled localization catalog, embedded Scintilla linkage and strict signature. It gives the actual bundled executable a disposable UTF-8 file and allows 20 seconds for successful exit.

The executable accepts `--smoke-test FILE` as its first two arguments. It opens that file through the application’s document controller, constructs its editor window offscreen, writes one JSON line with the opened path and editor byte count, and exits. It uses a newly created private support directory and omits the smoke document from Recent Documents.

## Bundled command-line editor

Choose **TextTank → Install tt Command-Line Tool…** and select a directory you own. TextTank makes a symlink to the helper inside the app. You can also run `/Applications/TextTank.app/Contents/Helpers/tt` directly. To use the short name, choose a directory that is already on your shell’s PATH.

- `tt "notes file.txt:12"` opens a local text file at line 12. An existing filename ending with a colon and digits takes precedence.
- `printf 'first line\n' | tt -` opens UTF-8 standard input as an unsaved document.
- `tt --wait notes.txt` waits until that document closes. For a single Git invocation, use `GIT_EDITOR='tt --wait' git commit`.
- `tt --diff before.txt after.txt` compares two local files.
- `tt -- -leading-dash.txt` opens a filename beginning with a dash.

The app and tool must run in the same macOS login session. The tool reports open, decode and comparison errors on standard error and exits unsuccessfully. Closing a different document leaves a waiting invocation active.

The embedded syntax color queries can be checked against their pinned inputs with
`python3 scripts/generate-highlight-queries.py --check` after bootstrapping Vendor.

## Reading and navigation checks

The document suite uses a silent injected voice, synthetic language runs, an intercepted definition presenter and native AppKit rotor delegates. Bridge checks intercept dictionary presentation and inspect speech cues. Workspace sidebar checks use an isolated language fixture. No system shortcut changes, real account activity or physical VoiceOver session is needed for these suites. Treat actual playback, provider results and assistive navigation as separate manual observations.

## Invisible character checks (137)

The native bridge suite includes InvisibleCharacterChecks.inc. Set TEXTTANK_REVIEW_CAPTURE_DIR to a fresh directory for light and dark captures. Compare the logged first paint and repeated painting, typing with Undo and scrolling timings with marks off and on. The document suite exercises keyboard inspection with synthetic text. Use TEXTTANK_DS107_EVIDENCE for its sheet captures. These checks do not exercise live assistive technology.

## Collected excerpts (080)

After building, run scripts/test-preview-ui.sh and scripts/test-documents.sh. The isolated preview client exercises the collection in Source, its menu, staged review, capacity boundaries and editor Undo. Set TEXTTANK_REVIEW_CAPTURE_DIR to an empty directory for synthetic minimum-size captures. Check the full menu fixture and design budgets. Inspect the signed app with isolated data before claiming release coverage.

## Automation test cases (143)

Run scripts/build.sh and scripts/test-automation-ui.sh with an isolated support directory supplied by the fixture. Set TEXTTANK_DS107_EVIDENCE to a new, existing directory to retain review images. scripts/test.sh also runs AutomationChecks and the controller checks. Inspect the 143 labels for suite bounds, exact text, failure, cancellation, save and Compare. Timing includes native simulated clicks where indicated. The checks never require Reminders authorization.

## Suggest tasks from prose (150)

After scripts/build.sh run scripts/test-preview.sh, scripts/test-automation-ui.sh, scripts/test-documents.sh and scripts/test-build-pipeline.sh. ProseTasks checks cover UTF-8 scope, exclusions, safety limits, cancellation and representative timings. The native checks exercise synthetic selections, inclusion, row editing, keyboard behavior and injected lists without requesting real access. Keep isolated support storage. Review signed light and dark captures, denial, stale selection, recovery and unchanged Undo before delivery.

## Review previous exports (063)

After scripts/build.sh, scripts/test-automation-ui.sh checks the native final review, list picker, saved automation and per-occurrence selection with a private journal and injected store. Set TEXTTANK_DS107_EVIDENCE to a private output directory for synthetic captures. scripts/test.sh also runs ReminderChecks, including mixed outcomes, interrupted journals, stale approvals, destination changes and 10,000-row history timings. Run scripts/test-performance.sh afterward. Do not grant live Reminders access for these tests.

## Portable snippets and rules (128)

After scripts/build.sh run scripts/test-automation-ui.sh and scripts/test-documents.sh. scripts/test.sh also covers the pure Core schema, malformed input, exact text, copy names, history and limits. The native workflow uses a private support directory, injected panel choices, store contention, a simulated second-write failure, keyboard input and light and dark review captures. Set TEXTTANK_DS107_EVIDENCE to an existing private output folder for images. Measure layout separately from sheet presentation. These checks do not authorize live service calls or certify physical accessibility.

## File Information (122)

For 122 Availability status, run `scripts/test-documents.sh` after the Debug build. The File Information checks use disposable files and injected provider reports. Timing lines cover twenty metadata checks and one hundred unchanged inspector updates. These checks do not require a cloud account, alter provider settings or establish live transfer performance.

## Extract screenshot text (076)

Run scripts/test-preview-ui.sh and scripts/test-documents.sh after a Debug build. ScreenshotRecognitionChecks generates local synthetic images and measures a real Vision request. A new isolated home may need time to initialize the framework. Inspect the reported recognition mode. If the accurate request cannot run, the same synthetic image still has to yield a real reading through the fast request. PreviewNativeChecks separately supplies deterministic readings to test the review, late results, correction limits, stale destinations, recording, termination, encoding and Undo. DocumentPinningChecks and the menu fixture cover command placement. These checks do not establish recognition quality across fonts, scripts and layouts or physical accessibility.

## Selected comparison summaries (149)

After a Debug build run scripts/test-compare.sh with TEXTTANK_DS107_EVIDENCE set to an existing empty directory to collect minimum-size selection and summary captures. CompareControllerChecks exercises the actual AppKit controls, merge isolation, cancellation, changed or retired sources, Unicode, wrapping and folded Unified links. Check the timing lines for opening the sheet, describing 100 changes and cancelling. The document and merge suites retain command discovery, menu length, exact menu identities and full-comparison sharing checks.

## Daily Tasks (070)

After the Debug build, run scripts/test-documents.sh and scripts/test-preview.sh. Tests/DailyTasksChecks.swift exercises the date grammar, bounded selection, editor overlays, stale navigation, keyboard and appearance. Set TEXTTANK_REVIEW_CAPTURE_DIR to a fresh private directory for captures. Use synthetic files only.

## Review Annotations (119)

Use Tests/ReviewAnnotationsChecks.swift via scripts/test-documents.sh after the Debug build. Keep tests isolated with synthetic data. Inspect the native completion summary and the signed release separately.

## Open With (028)

Use Tests/OpenWithChecks.swift via scripts/test-documents.sh after the Debug build. Keep tests isolated with synthetic data. Inspect the native completion summary and the signed release separately.

## Recognize Table (078)

Use Tests/PreviewNativeChecks.swift via scripts/test-preview-ui.sh after the Debug build. Keep tests isolated with synthetic data. Inspect the native completion summary and the signed release separately.

## Copy Comparison Link (019)

Use Tests/ComparisonLinkChecks.swift via scripts/test-compare.sh after the Debug build. Keep tests isolated with synthetic data. Inspect the native completion summary and the signed release separately.

## Detect Useful Information (066)

Use Tests/DetectionChecks.swift via scripts/test-documents.sh after the Debug build. Keep tests isolated with synthetic data. Inspect the native completion summary and the signed release separately.

## Map an Address (067)

Use Tests/MapAddressChecks.swift via scripts/test-documents.sh after the Debug build. Keep tests isolated with synthetic data. Inspect the native completion summary and the signed release separately.

## Translate Selection (086)

Use Tests/TranslationChecks.swift via scripts/test-documents.sh after the Debug build. Keep tests isolated with synthetic data. Inspect the native completion summary and the signed release separately.

## Menu Bar Capture (079)

Use Tests/CaptureChecks.swift via scripts/test-documents.sh after the Debug build. Keep tests isolated with synthetic data. Inspect the native completion summary and the signed release separately.

## Reusable Automation Steps (142)

Use Tests/AutomationChecks.swift and Tests/AutomationControllerChecks.swift via scripts/test.sh after the Debug build. Keep tests isolated with synthetic data. Inspect the native completion summary and the signed release separately.

## Quotations, email drafts and received copies (006, 068, 009)

Run scripts/test-documents.sh for Quotation Service and attachment arrival, cancellation and recovery. Run scripts/test-preview-ui.sh for synthetic email composition and ordinary drop routing. Use TEXTTANK_DS107_EVIDENCE with a fresh directory for minimum-size review captures. Test isolated Services and provider fixtures separately from live registration. No real recipients, accounts or personal documents are required.

## Review many files (144)

After scripts/build.sh use scripts/test-search.sh, scripts/test-folder-search.sh, scripts/test-automation-ui.sh and scripts/test-documents.sh, then the complete acceptance and performance checks. Set TEXTTANK_DS107_EVIDENCE to an existing private directory for minimum-size review and recovery captures. Use disposable local files outside the support directory. Never target personal files. Preserve the individual outcome and interruption checks.

## Scan from iPhone (077)

After a Debug build, run scripts/test-preview-ui.sh and scripts/test-documents.sh. ScreenshotRecognitionChecks generates rotated and multipage PDF fixtures. PreviewNativeChecks simulates a service pasteboard, then uses real local Vision and checks explicit draft creation and recovery. An in-process callback cannot establish Continuity Camera availability, system menu placement or actual transfer. Verify those separately with a paired iPhone and a synthetic page.

## Import a Reminders list (069)

After scripts/build.sh, scripts/test.sh includes ReminderChecks and AutomationControllerChecks. Set TEXTTANK_DS107_EVIDENCE to a fresh directory and run scripts/test-automation-ui.sh to inspect minimum-size import, change and denial states in light, dark and increased contrast. Injection bypasses real permission prompts and account data.

## Mac text replacements (087)

Run the bridge, live spelling and design settings checks against signed Debug modules. Use injected results and a private support directory. Test system substitution only in a disposable account-free guest with a known synthetic shortcut. Compare enabled and disabled typing and check restored bytes after Undo and Redo.

## View zoom and file associations

Run scripts/test-documents.sh and scripts/test-preview-ui.sh against the signed Debug build. Set TEXTTANK_DS107_EVIDENCE to an empty directory to capture the association sheet at minimum size. The settings fixture supplies its own default app service. Only use a disposable account for live system changes. Check the View equivalents in the active pane, including Preview and Both.

For the file association checklist, verify empty and multiple selections, related extensions, an alternate app, a skipped request and partial results. Inspect the associations and partial captures. Keep system writes injected in tests. Verify the standalone Release and installation with build and predecessor paths inaccessible. Keep one installed app and four independent predecessor archives, remove obsolete copies only after verification and recheck the installation. Record the source revision, signature, inventory, DS-107 results and limitations.
