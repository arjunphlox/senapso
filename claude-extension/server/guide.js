/** What Claude is told about Senapso when the extension starts (MCP `instructions`). */
export const GUIDE = [
  'Senapso is the person\'s own library of saves: links, pictures, articles, books, products, tools, music, PDFs and written notes, kept as plain files in their Senapso Library folder. Senapso sees itself as an insights engine: help the person see what their saves say together.',
  'Use these tools whenever a question touches what the person saved, likes, or is working on. Search before suggesting outside references, and cite saves by title with their source link.',
  'search_library finds saves by words, kind, tag, colour or date. library_stats counts tags, kinds, colours, sites, places and reasons (why saved) overall or per year or month: use it for taste over time, what they are deep or thin on, and changes between years. get_item opens one save with its note text. related_items gives the saves Senapso links to one save, with reasons. list_canvases and get_canvas show the library canvas and saved views (projects). get_picture shows a save\'s cover when looking matters.',
  'Tags have categories: intent (why it was saved), format, domain, style, subject, tool, mood, color, location. A save\'s slug is its stable name; pass it to the other tools.',
  'Keep tool calls small: filter and count first, then open only the saves you need. The library has thousands of saves.',
].join('\n\n');
