---
title: Using it
description: What you can ask your AI app about the book open in KOReader.
devices: true
---

Once your AI app is connected, talk to it the way you would talk to a friend who has the same book open at the same page. Type on your phone or computer, or use your AI app's voice input and just say it.
{: .lede}

> **Keep the reader awake.** The assistant talks to KOReader live. The reader needs to be on, connected to Wi-Fi, with the MCP server running and a book open. If it isn't, the assistant is told that the reader is offline. With [offline memory](settings.html#offline-memory) turned on, it can still answer from a saved copy of where you were.

## Things to ask

> **Start with KOReader in the first message.** On its own, "what does this mean?" could be about anything, and the assistant may answer without looking at your reader. Name it once at the start, such as "In KOReader, what does this passage mean?", or pick one of the [ready-made prompts](#ready-made-prompts). After that, the assistant knows where to look.

- "What is the book I'm reading in KOReader about?"
- "Summarize the chapter so far, without spoilers."
- "Who is this character again?"
- "What does the last paragraph on this page mean?"
- "Find where the letter is first mentioned and take me there."
- "Quiz me on what I read today."
- "What was going on in the world when this was written?"

The assistant decides what to look up: the page you're on, a range of pages, a whole chapter, the table of contents, or a search across the book.

## Point at things by selecting them

Select a word or a passage on the reader, then ask about "this" or "what I selected":

- "What does this word mean here?"
- "Translate what I selected into Spanish."
- "Explain this sentence in simpler terms."

The assistant sees your selection along with the page around it, so you don't have to type any of it out.

{% include pair.html mark="select" chat="you::What does this passage mean?|tool::Read your selection in KOReader|ai::The Cat is being perfectly literal. Alice asks the way but has nowhere in mind, so any road will do." %}

## Highlights and notes

The assistant can highlight a passage and attach a note to it. Both are saved in the book the same way as the ones you make on the reader, so they show up in KOReader's highlights list and in anything you export from it.

- "Highlight the Cat's answer about which way to go."
- "Add a note to my selection with the translation."
- "Highlight that and note what we just worked out."

{% include pair.html mark="note" note="No destination, no wrong road." chat="you::Highlight it and note: no destination, no wrong road.|tool::Saved a highlight and a note|ai-wink::Done, it’s in your book. Tap the highlight on your reader to see the note." %}

If a passage already has a note, your own writing is safe. Apps that can show a question (Claude can) ask whether to replace your note, add to it, or leave it alone. With other apps, the note is left untouched until you say what to do.

Notes are plain text by default. KOReader 2026.07 and later also display notes written in Markdown, so you can ask for a formatted note.

## It can turn the page

Ask to go somewhere ("take me to chapter 12", "go back to where we started today") and the reader jumps there.

## Reading stats

Ask about your habits and pace: "How much did I read this week?", "What's my reading streak?", "When will I finish this book at my current pace?" The answers come from KOReader's own Statistics plugin, so turn it on in KOReader to start recording. Your rating and reading status for the open book are included too, along with how many highlights and notes you've made and habits such as your busiest weekday and the hour you read most.

{% include pair.html page="8" chat="you::Does the Cat come back? Take me there.|tool::Searched the book|tool::Turned to page 76|ai::Chapter 8, “The Queen’s Croquet-Ground”. Your reader is there now." %}

## Your other books

The assistant can also see the books you've opened on this reader, how far you got in each, and your collections. That's useful for questions like "What did I read last month?" or "Which book that I started should I pick up again?" It doesn't see books you have never opened.

<div class="pair">
{% include phone.html chat="you::What should I read after this?|tool::Looked through your reading history|ai-joke::Finish this one first! But you left “Through the Looking-Glass” at 12%: same Alice, more chess." %}
</div>

## Ready-made prompts

Apps that support MCP prompts, such as Claude, offer these as shortcuts:

<div class="table-scroll" markdown="1">

| Prompt | What it does |
| --- | --- |
| Explain This | Explains the selected text or the current page |
| Summarize | Summarizes the page, the chapter, or everything you've read so far |
| Let's Discuss | Starts a conversation about themes and ideas |
| Research This | Gives background on the book, the author or the period |
| Take a Note | Helps you write a note and saves it |
| Quiz Me | Asks you questions about what you've read |
| Translate | Translates text into another language |
| Recommend Books | Suggests what to read next |

</div>

## Tips

- **Make a project for a book.** If your AI app has projects, create one for the book or for your reading in general, and add instructions such as "never spoil anything past my current page". The app keeps its memory of that book in one place.
- **Say where you are.** "So far" and "up to this page" help the assistant stay inside what you've already read.
- **Save battery.** Set an [idle timeout](settings.html) so the server stops by itself when you stop chatting. Wi-Fi stays as it is, so turn it off yourself if you want to.
