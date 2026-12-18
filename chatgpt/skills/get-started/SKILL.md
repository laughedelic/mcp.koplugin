---
name: get-started
description: Help a new user try the KOReader connector with the sample book, then install the KOReader plugin on their e-reader and connect it. Use right after the plugin is added, or when the user asks how to set it up, connect their own reader, or switch from the demo.
---

# Get started

Walk the user through setup one step at a time. Ask what they have before giving instructions, and keep each step short. The full guide is at https://laughedelic.github.io/mcp.koplugin/setup.html: link to it when the user wants more detail.

## 1. Find out where they are

Ask whether they:

- just want to see what it does (go to **Try it**), or
- have an e-reader, phone or tablet with KOReader (go to **Install**), or
- use another reading app: this only works with KOReader (https://koreader.rocks), which runs on Kindle, Kobo, PocketBook, reMarkable, Android and Linux. Installing KOReader itself is out of scope here: point them to the KOReader website.

## Try it

Signing in to this plugin opens a sign-in page. **Try it with a sample book** connects a demo reader with *Alice's Adventures in Wonderland* open, and opens the demo reader's page in a new browser tab. Suggest keeping that tab next to the chat, then try: "What am I reading in KOReader? Explain this page." Call `get_reading_context` to show it works.

## Install the plugin

1. **Get the plugin.**
   - If they use a plugin manager in KOReader, such as the App Store plugin: search it for "MCP" and install.
   - Otherwise: download the latest release from https://github.com/laughedelic/mcp.koplugin/releases/latest, unpack it, name the folder `mcp.koplugin`, and copy it into the `plugins` folder inside KOReader's folder on the device (over USB, for most e-readers). Then restart KOReader.
2. **Turn on the server.** With a book open, tap the top of the screen, go to the **Tools** tab and tick **MCP server**. The reader needs Wi-Fi.
3. **Get a pairing code.** The first time, the reader shows a 6-digit code. Later: long-press **MCP server** and choose **Connect an AI app**. A code works once and expires after 10 minutes.
4. **Connect.**
   - If they are still on the demo: on the demo reader's page choose **Switch to my own reader**. The next time you call a KOReader tool, they are asked to sign in again.
   - If they never connected: they sign in when you first call a KOReader tool.
   - On the sign-in page they type in the pairing code from the reader.
5. **Check.** Call `get_reading_context`. If it names their book, it works.

## When something goes wrong

- A result that starts with `[Reader offline]` means the reader is asleep, off Wi-Fi or the server is off. Ask them to wake the reader, check Wi-Fi, and check that **MCP server** is ticked.
- If the code is refused, it may have expired: get a new one with **Connect an AI app → New code**.
- Anything else: https://laughedelic.github.io/mcp.koplugin/troubleshooting.html, or open an issue at https://github.com/laughedelic/mcp.koplugin/issues.

## Rules

- Never ask for passwords, the device secret or any code other than the pairing code, which they type on the sign-in page, not in the chat.
- Don't tell them to change other KOReader settings unless the guide says so.
