# Recognize a photographed table

In editable Source, put the caret where you want the table or select text to replace. Choose **Edit → Typing → Recognize Table…**, then a local PNG or JPEG showing a single table. Recognition uses Vision on this Mac. The first scan may take longer. Stop or Escape cancels the review. A canceled request can continue finishing in the background.

Use the arrow keys to choose a row and the column menu to choose a cell. You can also click a cell. Check the original image and reading, then edit **Cell value**. Use Tab and Shift-Tab to move between controls. **Check** marks empty cells, numbers and readings with low or missing confidence. Unmarked cells can also be wrong. Check the number of rows and columns before inserting. If Vision missed a column or joined cells, cancel and try a tighter, straighter image.

Choose Markdown or TSV. For Markdown, choose whether the first row is a header. Turning that option off adds an empty header above your data. TSV keeps the rows as entered. TextTank keeps values as text, including leading zeros, and quotes double quotes for TSV. Other apps can convert numbers and dates or run formulas when importing TSV. Review the data before using it elsewhere.

Choose **Insert** or **Replace Selection**. One Undo restores the prior text. A changed selection, source revision or editor can prevent insertion. No file is saved or copied to the clipboard.

Use a local, single-frame image up to 16 MiB and 16 megapixels with neither dimension above 8,192 pixels. The recognized table must have 2–40 rows, 2–12 columns, no merged cells and only single-line values without tabs or controls. Each value fits in 1,024 UTF-8 bytes. The values plus one byte per cell and the formatted insertion must each fit in 64 KiB. Use a smaller crop for larger tables. Recognition quality depends on the image, language and hardware.
