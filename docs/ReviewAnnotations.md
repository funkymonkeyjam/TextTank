# Review annotations

Select a passage in Source in a saved file. Choose **Find → Review Annotations…**, then **Add…**. Check the path and both endpoints, type one line of text and choose **Save Comment**. You can also annotate a read-only document or an edited file. The document, its recovery copy and its Undo history stay separate from the comment.

Use the arrow keys to review the list. Tab moves through the full comment and actions. Shift-Tab moves back. Return in the list or **Show Passage** selects the exact passage in the editor, including the original selection direction. To return to the panel, choose the same Find command. **Resolve** and **Reopen** change a comment’s state. **Unresolved Only** hides resolved comments. Press Escape to cancel a draft or close the panel. If you try to quit while a draft is open or a write is in progress, TextTank asks you to finish or cancel the draft or wait for the save, then try Quit again. Saving a comment, editing it and changing its state each take effect immediately when confirmed.

## When a comment becomes detached

TextTank checks the exact file version before showing a passage. Editing anywhere in the document, saving a changed version, replacing a file or moving it can detach a comment. A comment made on unsaved edits is tied to that open revision. The list checks the open document on selection or when you return to the panel. For a closed file, **Show Passage** verifies the saved copy on demand. TextTank won’t guess which repeated passage you meant.

To repair a location, open the intended document, select the passage in Source, return to the panel, choose the comment and select **Relocate Here…**. Review both locations and choose **Relocate**. This replaces the old location and keeps the comment and its resolution. Cancel leaves the old location intact. You can edit, resolve, reopen or delete a detached comment.

## Privacy and limits

TextTank stores comments, their states, paths, endpoints, tab widths, encodings and version fingerprints in ReviewAnnotations.json in its local Application Support folder. It saves no automatic excerpts or surrounding text. The records are plain text with owner-only file permissions. Other programs running as you and backups may have access. The list is separate from the annotated files, shared comparisons, exports and reminders. **Delete…** asks before removing one comment from the list. Editor Undo cannot recover it or reverse a relocation. Deletion does not erase backups.

Select one continuous, nonempty passage. Use a downloaded local file up to 8 MiB without aliases or linked paths. Keep both endpoints within the first 64 KiB of their lines. A comment can contain up to 2,048 UTF-8 bytes on one line. The private list holds up to 500 comments and 1 MiB including locations and formatting. If another writer changes the list, keep a copy of your draft before closing and reopening the panel.

## Verification

The model in Sources/TextTankApp/ReviewAnnotations.swift shares SourceRangeLink, MovedLinks inspection, exact navigation and private atomic file storage. Sources/TextTankApp/ReviewAnnotationsPanel.swift owns the panel and its separate confirmation and draft sheets. Tests/ReviewAnnotationsChecks.swift belongs to the document checks. Use synthetic data and set TEXTTANK_DS107_EVIDENCE to an existing private directory to capture minimum-size review, draft, deletion and relocation panels. Check repeated passages, changes in a split, closure, relocation, direct keyboard review and both appearances. Inspect physical VoiceOver separately. DS-15, DS-20–26, DS-41–45, DS-52, DS-60–67, DS-70–74, DS-80–85, DS-90–92, DS-97, DS-100–101 and DS-107 apply.
