## What this changes

## Apple UI review (DS-107, every cycle)

- [ ] Record affected workflows, current Apple links, acceptance criteria and independent review, or explain why UI is unaffected and identify regression checks.
- [ ] Attach candidate evidence for keyboard, focus, accessibility, light/dark appearance, cancellation, privacy and failures as applicable. List unverified cases.
- [ ] Resolve material findings and rerun affected checks before merge. Verify the release tree matches the reviewed candidate before installation.

## Design standards

Answer for any change that touches a window, menu, toolbar, alert, status text, colour, shortcut or
user-facing string. See `docs/DESIGN-STANDARDS.md`.

- Rules that apply (ids), and whether each is met:
- Departures (rule id, benefit, evidence), or "none":
- Reachable from the menu bar and the keyboard:
- Accessibility labels and announcements for new or changed controls:
- Wording follows the glossary (DS-80) and reads as whole sentences:
- Light and dark considered; contrast of any new colour:
- Cancel, failure and interruption leave the document as it was:
- A check fails without the change:
- `scripts/check-design-standards.py` passes with no budget raised:
- Not verified in the running app:
