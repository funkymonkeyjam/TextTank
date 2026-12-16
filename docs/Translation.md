# Translate Selection

Select one passage in Source, then choose **Edit → Selection → Translate Selection…**. Choose the original language and the language you want, then click **Translate**. If a passage mixes languages, translate each part separately. Tab or Shift-Tab moves between the language choices, text and actions. Escape cancels the review, including work in progress.

Compare both panes before using the result. Use the Up and Down arrows to scroll the focused pane. The review text can’t be selected. Choose **Copy** to copy the full translation after TextTank checks the original selection again. **New Draft** creates an edited untitled document with normal recovery and save prompts. **Replace Selection** is a separate approval and can be undone in one step. Read-only documents allow Copy and New Draft. If the original encoding cannot represent the translation, use New Draft.

TextTank uses [Apple Translation](https://developer.apple.com/documentation/translation/translationsession) with installed languages. If the pair needs resources, choose both downloads yourself under **System Settings → General → Language & Region → Translation Languages**, then try again. Downloads require a connection. TextTank cannot request a download or switch to another service. Apple may collect usage metrics such as language choices. Available pairs depend on your Mac.

## Scope and verification

A selection can contain up to 16 KiB of UTF-8 text and 128 nonblank lines. Translation processes one physical line at a time and preserves line separators and surrounding whitespace. This can change how the system interprets a sentence spanning several lines. Results over 64 KiB, embedded nulls and unexpected line breaks are refused. Cancel discards pending results immediately. An in-flight system request may finish after dismissal.

The original document, source pane, selection direction, bytes, load epoch and revision must match at review and action time. A write also requires the original file format and line ending mode. Ordinary typing, paste and clipboard monitoring are independent. No translation history is kept.

DS-20–25, 41–45, 50–53, 60–67, 70–74, 80–85, 90–92, 95–97, 100–101 and 107 apply. Run the document checks for injected language pairs, RTL review, keyboard navigation, undo, failed translation and cancellation. Review the minimum sheet size in both appearances and check VoiceOver language labels. On a Mac with installed language resources, verify a real pair using synthetic text. Availability checks alone do not establish translation quality or offline operation.
