---
name: taste-over-time
description: Show how the person's taste or interests changed over time in Senapso. Use for questions like "how did my taste change", "what was I into in 2025", "what am I saving more of lately".
---

1. Call `library_stats` with `period: "year"` (or `"month"` for one year) and the field that fits: `tag` with a `category` such as style, subject or mood, or `kind`, `colour`, `site`.
2. Compare shares of each year's tags, not raw counts: newer saves can carry more tags, and some years have more saves.
3. Name what rose, what fell, and what stayed steady, with the numbers.
4. Show one or two example saves for the biggest change (`search_library` with that `tag` and a `from`/`to` date range).
