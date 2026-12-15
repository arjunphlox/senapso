---
name: canvas-first-no-modals
description: New Senapso features go inside the canvas (filter, chip, card, menu entry); no modal sheets or new views without asking
type: feedback
---

Before adding a component or view, try to do it inside the canvas without complicating the app. Arjun, 2026-12-06, on the look-alikes Copies sheet: a modal "blocks me from doing anything on Senapso", and once closed he doesn't know how to get back to it.

**Why:** a modal stops all other work, and dismissing it leaves no visible way back.
**How to apply:** use a removable filter chip with the canvas showing (and flying to) the matching saves, a detail card, or a view-menu entry that stays. Ask Arjun before adding a sheet or a new view.

**Repeat, 2026-12-15** (first-saves note, PR 262): a floating card on the canvas "looks neither like a modal nor like something blended into the interface", and that in-between look is awkward. Rule: build from the components the app already has (pills, chips, the canvas, the Cover, the detail card). Suggest a new component only when nothing existing can do the job, and say why first. Onboarding is the exception Arjun asked for by name: a split screen, with typeset steps on the left and the live canvas demoing each step on the right.
