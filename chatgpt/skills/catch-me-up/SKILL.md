---
name: catch-me-up
description: Spoiler-free recap of the book open in KOReader, up to the page the reader has reached. Use when the user comes back to a book and asks to be reminded what happened, who is who, or where they left off.
---

# Catch me up

The reader is coming back to a book after a break. Remind them of what they have read so far, and nothing beyond it.

## Steps

1. Call `get_reading_context`. Note the book, the chapter (with its start and end pages), the current page number and the total pages.
2. Read back from the current page with `read_pages`, at most 20 pages per call:
   - First the current chapter, from its start page up to the current page.
   - Then, if the user wants more, the chapters before it, newest first.
   - For a "where was I?" question, the current chapter is enough.
3. Write the recap:
   - Start with one sentence on where they are: chapter, page and what is happening right now.
   - Then the key events so far, in order, in a few short paragraphs or bullets.
   - Then the main people (or ideas, for non-fiction) that matter on the current page, one line each.
   - End with the open questions or threads the book has set up, phrased as the reader would see them now.

## Rules

- **Never go past the current page.** Do not read later pages, and do not use what you know about the book from elsewhere to hint at what comes next. `get_reading_context` may include the next page's text: ignore it. If the book is famous, still answer only from the pages read.
- Base the recap on the text you read. If you only read part of the book, say which pages the recap covers.
- If the user asks something only later pages answer, say that it would be a spoiler and ask before answering.
- If there is no book open, or the reader is offline, say so and stop. A result that says it comes from a saved copy may be out of date: mention that.
