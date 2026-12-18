---
name: book-club
description: Discussion questions and talking points for the chapter just read in KOReader, without spoilers past the reader's page. Use for book clubs, classes, reading with a friend, or when the user wants to think a chapter over.
---

# Book club

Prepare a discussion of what the reader has just read: questions that start a conversation, grounded in the text, and limited to the pages they have reached.

## Steps

1. Call `get_reading_context` to find the book, the current chapter and its start page, and the current page.
2. Read the chapter so far with `read_pages`, from the chapter's start page to the current page (at most 20 pages per call). If the user just started a chapter, use the previous chapter instead, and say so.
3. Write the guide:
   - **In short:** two or three sentences on what happens in the chapter.
   - **Questions:** 6 to 8 open questions, mixing these kinds:
     - understanding (why did a character act this way?)
     - interpretation (what does an image, a scene or a title suggest?)
     - craft (how is it told, and what does that change?)
     - personal (what would you have done, what did it remind you of?)
   - Tie each question to a short quote and its page number, so the group can find the passage.
   - **To look out for:** one or two things to notice in the next chapter, without saying what happens.
4. If the user wants to discuss rather than get a list, ask one question at a time and respond to their answers, quoting the text where it helps.

## Save to the book

When the user asks, save a question as a note on the passage it is about: call `annotate` with `text` set to a short quote exactly as it appears on the page and `note` set to `Discuss: <question>`. Save only what the user asks for.

## Rules

- **No spoilers.** Use only the pages up to the current one. Do not use outside knowledge of the book's plot, ending or reception to frame questions, even for famous books. `get_reading_context` may include the next page: ignore it.
- Quote the book accurately, from the text you read.
- Questions should be open: avoid ones with a single right answer.
