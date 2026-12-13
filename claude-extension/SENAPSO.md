# The Senapso Library

This folder is a Senapso library: a person's saved links, pictures, notes and references, kept as plain files that any app or agent can read. Senapso's apps (Mac, iPad, iPhone and the web) show what is in this folder and nothing else.

## What is where

| Path | What it holds |
| --- | --- |
| `items/<year>/<month>/<name>.md` | One save per file: a link, picture, article, book, product, tool, video, music, PDF or written note |
| `people/<name>.md` | People, studios and foundries. Some are saves of their own; others are only named by saves |
| `places/<name>.md` | Places that saves point at |
| `media/<name>/` | Pictures for the save with the same file name. `choices/` holds other cover pictures kept for later |
| `projects/<name>.canvas` | The library canvas and each saved view, as JSON Canvas files |
| `senapso.json` | Format version and the person's profile |

## One save

Each save file starts with a header between two `---` lines, one value per line (each value is JSON, so the header is also valid YAML), then the save's own text.

- `id`: the save's id. It never changes, even when the file is renamed.
- `title`, `url`, `kind`, `site`, `summary`, `added` (when it was saved).
- `tags`: grouped by category, each tag with a weight from 0 to 1. Categories: `intent` (why it was saved), `format`, `domain`, `style`, `subject`, `tool`, `mood`, `color`.
- `people` and `places`: ids of files in `people/` and `places/`.
- `cover` and `images`: pictures, as paths from the save file into `media/`.
- `opened` and `open_count`: when and how often it was opened in Senapso.
- Below the header: the person's own note, or text read from the page.

A save's `slug` is its file name without `.md`, unless the header names another one. Canvases point at saves by slug.

## Canvases and saved views

Each `.canvas` file is a JSON Canvas (jsoncanvas.org): cards are file nodes that point at save files, notes are text nodes, groups are group nodes, links are edges. The full Senapso canvas rides along under the `senapso` key: groups and their short sum-ups, links with their kind, notes and questions.

## Rules for agents

- The folder is the truth. Senapso mirrors every change here, file names included.
- Add, don't remove. Write new notes and canvases freely; change an existing save only when the person asks; never delete a file.
- Keep the header layout as it is: one key per line, JSON values, keys you don't know left in place.
- Insights you write for the person belong in a new Markdown note, so Senapso shows it beside their saves.
