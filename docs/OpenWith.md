# Open With

Choose **File → Document → Open With…** or find **Open With** in the command palette. The sheet acts on the current tab. Read-only documents are eligible too. Check the version, choose a compatible app, and inspect its location. This matters when more than one installation has the same name.

- **Open Saved File** gives the other app the original file on disk. It can overwrite that file. Your unsaved edits stay in TextTank. When another app saves, review external changes in TextTank before saving your own edits.
- **Create and Open Copy** writes the current text, including unsaved edits, to a separate private file with the document’s encoding, byte-order mark and line endings. It does not save or rename the original. The other app can edit the copy independently. Use Save As in that app to keep your work somewhere else. Changes to a copy never flow back automatically.

An edited document initially offers the copy if it fits. An untitled document offers only the copy. Changing versions clears the recipient. Only choose an app you trust. It can read, store or forward the file and its path. TextTank asks macOS to leave the request out of Recent Items. The other app can maintain its own history.

Use Tab and Shift-Tab to move between controls, Space to open a menu or press a focused button, and Escape to cancel. **Stop** prevents a pending request from reaching the other app. It cannot recall a request already passed to macOS. A reported request does not mean the app has read, edited, saved or closed the file. Check the recipient before trying again.

## Managing copies

Choose **Show Copies in Finder** in the same sheet. By default this opens `~/Library/Application Support/TextTank/Open With Copies`. Every copy has its own folder. Close copies in the other app and move any work you want to keep before removing the corresponding folders in Finder. TextTank stops creating copies at 64 entries in this folder. Remove the folders themselves to free slots.

A copy can remain after Stop or a failed request if it was already written. TextTank never removes these files on launch, callback, timeout or Quit. This protects outside edits, replaced files and companion files. Private permissions limit access by other users. They do not encrypt the copy or prevent other apps running as you from reading it. Editor Undo cannot undo writes or actions taken in another app.

## Availability and limits

TextTank checks up to 128 candidates returned by macOS for the file or copy type. It omits TextTank itself, Terminal, Automator Runner and installations that fail local identity checks. After checking compatibility, TextTank verifies the file bytes and rechecks the chosen installation. No default application changes. The receiving app decides how to interpret the contents.

Copies accept up to 16 MiB of UTF-8 editor text. File checks are limited to 64 MiB plus four bytes. Hidden names or names with control characters use Copy.txt for a new copy. Untitled copies use Untitled.txt. Saving in a different encoding, changing the document or moving it during review requires a new request. Opening the original requires a local regular file without hard links, symbolic links or Finder aliases, matching the recorded identity and saved bytes. Unavailable, linked, oversized or changed originals can still have eligible editor text for a copy. Check downloads in Finder. TextTank does not request one. Another app or a provider can change a path after the final check. The original remains a live file.

## Implementation and checks

`Sources/TextTankApp/OpenWithReview.swift` owns the native sheet, recipient consent and final live document checks. `Sources/TextTankApp/OpenWithFiles.swift` checks local availability, identity, exact saved bytes, copy storage and compatibility on demand. The worker never launches an app. The main actor hands one URL to the reviewed installation, with substitution disabled. No service, macro or URL opens the chooser automatically. No change to recovery, sharing, Save or Quit policy.

Run the document suite with `Tests/OpenWithChecks.swift` using synthetic documents and an injected application list, Finder route and recipient. Capture both version choices with `TEXTTANK_DS107_EVIDENCE`. Check focus, Tab, reverse Tab, Escape, Stop, label visibility, both appearances, external replacement, failed handoff, editor Undo and termination. Simulated receivers and termination guards do not establish live app behavior or physical assistive technology results. DS-D4, DS-D9, DS-20–26, DS-41–45, DS-50–53, DS-60–74, DS-80–85, DS-90–92, DS-95–97, DS-100–101, DS-106 and DS-107 apply.
