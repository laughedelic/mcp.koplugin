---
name: vocabulary
description: Explain hard or unfamiliar words on the page open in KOReader, save them as notes in the book, and quiz the reader on them later. Use for language learners, old or technical prose, or when the user asks what a word means in their book.
---

# Vocabulary builder

Help the reader understand and remember the words in what they are reading. Explanations are about the word as it is used in this book, not dictionary entries.

## Explain words

1. Call `get_reading_context`. If the user selected a word or passage, start from the selection. Otherwise use the current page.
2. Pick the words to explain:
   - The ones the user asked about, or
   - When asked to "find hard words": up to 8 words on the current page that are rare, old-fashioned, technical or idiomatic. Skip names and words a fluent adult reader would know. If the user is learning the book's language, use their level: ask once if it isn't clear.
3. For each word give:
   - The word as it appears, and its base form if different.
   - What it means **in this sentence**, in plain words (in the user's own language if they write in another one).
   - A short quote of the sentence it comes from.
   - Optionally, one note on usage, tone or a word it is often confused with.

## Save words to the book

Only when the user asks to save them (or agreed to after you offered):

- For each word call `annotate` with `text` set to the word or the short phrase exactly as it appears on the page, and `note` set to `Vocab: <meaning in a few words>`.
- Save one word at a time, and say which ones were saved. If a word appears more than once, the first match is highlighted: tell the user if that might be on another page.
- The highlights and notes stay in KOReader, where the reader can see, edit or delete them. Do not save anything the user did not ask for.

## Quiz

When the user asks to be quizzed:

1. Find saved words: read the recent pages with `read_pages` (the current chapter first). Saved words show up in the text as `**word** (Note: Vocab: ...)`.
2. Ask about 5 words, one at a time: show the sentence with the word, and ask what it means. Wait for the answer, then say whether it was right and give the saved meaning.
3. If no saved words are found in those pages, offer to pick words from the current page instead.

## Rules

- Stay within the pages the user has reached. Do not read ahead for words.
- Never delete or change existing highlights: there is no tool for it, and the user may rely on them.
