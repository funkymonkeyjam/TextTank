# Copy and reopen a comparison

Choose **Compare → Compare Text…** and compare two different saved text files. Whole, unchanged saved tabs and files compared from Finder also work. Choose **Compare → Copy Comparison Link…**, check **Original** and **Modified** in order, then choose **Copy Link**. Escape cancels. Save any edits you want included and start a fresh comparison first.

**Anyone who gets the link can see the full paths**, including folder names and possibly your account name. The link also contains each text encoding, a version fingerprint and the view settings. TextTank requests a Mac-only clipboard write. Other apps on this Mac can still read the clipboard, and you can still send the link elsewhere yourself. The link contains no file excerpts, credentials, access grants, merge destination or selected changes.

## Reopen

1. Open the link on a Mac that has TextTank and access to both paths. Inspect the two paths and encodings. Only continue if you trust them. The review does not read either file until you choose **Check Files**.
2. Check which versions match the link. A replacement can count as changed even with identical bytes. A version fingerprint checks for differences but does not authenticate the sender.
3. Choose **Compare Files** to inspect the two current saved versions. TextTank checks both again before presenting the result. A further change requires another check. Escape or Cancel stops the review.

The comparison starts in Side by Side or Unified with the linked scrolling, collapse, whitespace and wrapping choices from the link. Wrap Lines applies in Side by Side. Positions, individually revealed folds, zoom and change selections are local to each view. A linked comparison uses read-only snapshots of the saved text. Open the link again to check newer versions. To merge, start a separate comparison with an editable destination.

## Limits

Both inputs must be distinct, readable, downloaded local text files. Symbolic links, aliases and hard-linked files are excluded. Missing files, ambiguous paths, incompatible encodings and binary controls can prevent a comparison. TextTank reads up to 16 MiB per side and requires decoded UTF-8 to fit that limit as well. Normal comparison work and window limits apply. The path must fit the local filesystem limit and avoid line breaks and control characters. A link may contain at most 8,192 UTF-8 bytes. A link does not move files or follow renames.
