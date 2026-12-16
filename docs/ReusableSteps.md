# Reusable rules

## TextTank User Guide

1. In Tools → Automations → Manage Automations…, choose Add… and give the automation a name like “Trim spaces”. Choose its input and output, then Use Changes. Select it, choose Edit Rules…, add rules and choose Use These Rules.
2. Select another automation and choose Edit Rules… → Add Rule…. Choose **Reuse rules from an automation**. Under **Rules from**, choose the first automation. The number identifies its row in the manager, even when two names match. Save Rule places the link in the ordered list.
3. Use Test Rules or Test Cases to check the result with your own sample. Tests use saved defaults and leave documents, the clipboard and destinations alone. Choose Use These Rules, then Save in the manager. Cancel in the manager leaves the saved library unchanged.
4. Choose Tools → Automations → Run Automation… and run the second automation. Only its input and output apply. The linked rules process the text at that point in the list, including any prompts for parameters. A linked file input never opens a file. A linked Reminders output never sends items. One Undo restores an editor change.

Select a rule source in the manager to see which automations use its rules, even through other links. Press Tab from the list of automations to read affected names, Page Down to see more and Shift-Tab to return. Editing those rules changes future runs of all the listed automations. Renaming keeps links intact. Remove the links in Edit Rules before deleting their source. Advanced JSON shows the affected row numbers before editing.

**Load Rules** and **Export Rules** create independent copies of the current rules. To keep links, use **Export Snippets and Automations…** and check the rows listed in each link’s details. Include those rows again on import. Imported links point to fresh copies. Check all rule parameters for private text before sharing. Local examples, shortcuts and destination choices stay private.

## Limits and verification

Each chain may follow eight links. A run can contain up to 100 rules counting links and repetitions, with 1 MiB of parameters including values supplied at run time across the expanded sequence. A linked run checks a ten-second processing budget across selections. Work stops at cancellation checkpoints. An individual system operation may finish later. The ordinary input and result limits apply, including a 32 MiB combined limit for linked results across selections after preview edits. Cycles, missing links and excessive expansion stop the operation. Services and Shortcuts accept only independent automations that meet their existing supplied-text requirements.

The local library stores a stable automation identity per link. Portable files with links use version 2 and file-relative references. Independent files retain version 1. Older versions of TextTank cannot read linked rules. Configuration changes use the existing manager, storage and recovery safeguards.

DS-41–45, DS-67, DS-70–74, DS-80–85, DS-90–92, DS-97, DS-100–101, DS-106–107. Use AutomationChecks and AutomationControllerChecks with isolated synthetic fixtures. Verify duplicate names, transitive links, input and destination isolation, stale edits, timing, Stop, keyboard focus, Escape, accessible labels and minimum-size layouts in both appearances. Keep real external actions out of verification.
