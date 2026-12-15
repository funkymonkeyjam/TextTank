# Daily Tasks

Choose **Find → Daily Tasks…** and select up to 32 local Markdown files. TextTank checks only your selection, with no Reminders account, exports or background scan. It reads the current contents of an open file, including unsaved edits. Other rows show the saved text on disk.

## Due dates

Put one date at the end of the first task line, separated from the title by a space or tab.

```markdown
- [ ] Call Alex @due(2027-01-15)
- [ ] Order supplies
- [ ] Check the date @due(2027-02-29)
```

The first example sorts under January 15. The second is **Undated**. The third appears under **Check date** because 2027 has no February 29. Two markers on one line also require review.

Use the exact lowercase marker `@due(`, a four-digit Gregorian year from 0001 through 9999, a two-digit month and day, and a closing parenthesis. Other date conventions, bare dates and continuation lines do not assign a date. Escaped markers, inline code and bracketed link text or destinations do not set dates. Use plain text for the marker. Unbalanced backticks or brackets can prevent recognition.

TextTank uses the same first-line Markdown checklist rules as Reminders review. It excludes completed tasks, empty titles, quoted lists, code blocks and comments. Dates sort earliest first, grouped into overdue, today and upcoming relative to the local day shown at scan time. Repeated tasks stay in file and line order within each date. **Check date** and **Undated** follow the dated tasks. **Refresh** checks the same paths again, including after midnight or a time zone change.

## Review and navigate

- Move through rows with the arrow keys. The detail shows the task, file path, line and whether the snapshot came from disk, an open tab or unsaved edits. Long previews end with an ellipsis.
- Press Return in the list, double-click a row or choose **Go to Task** to select that occurrence from the checkbox through its first-line label. TextTank checks the file and open document again. If they changed, refresh or choose the files again. A replacement with identical text can also prevent a jump.
- **Stop** cancels the scan. Escape closes the review. Neither changes source text, Undo or reminders.

## Limits

Choose visible local files with extensions .md, .markdown, .mdown, .mkd or .mkdn. The scan skips unavailable, linked, changed, incompatible or unreadable files. Check the skipped rows for paths. Download online-only files in Finder yourself if you choose to use them.

Each file and its editor text must fit within 2 MiB. Scanning has a 16 MiB combined budget for file reads and larger accepted editor text, a cooperative ten-second limit and a 500-task display limit. Text decoding and checking a rejected edit can use additional memory. The checklist parser also limits individual titles to 1 MiB, documents to 100,000 lines and results to 10,000 tasks per file. A partial list may omit earlier dates from files checked later. Try smaller groups to see more.
