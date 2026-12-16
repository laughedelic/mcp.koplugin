---
title: Settings and modes
description: The MCP server's settings in KOReader, and the difference between cloud relay and local mode.
---

## Where things are

- **Tools → MCP server** turns the server on and off. Long-press it while the server is running to see connection details, get a pairing code (**Connect an AI app**) or see **Connected apps**. While the server is stopped, a long-press switches between remote and local mode.
- **Settings → Network → MCP server** has everything else.

Long-press any item in a KOReader menu to read its help text.

## Settings

<div class="table-scroll" markdown="1">

| Setting | What it does |
| --- | --- |
| Start server automatically | Starts the MCP server when KOReader starts. Needs Wi-Fi. |
| Idle timeout | Stops the server after this many minutes without a request. Off by default. Five seconds before stopping, the reader shows a notice; tap it to keep the server running. |
| Local network only / Remote (via cloud relay) | Chooses the [mode](#modes). |
| Relay server | The relay's address. Change it only if you [run your own](privacy.html#running-your-own-relay). |
| Connect an AI app | Shows the server address and a one-time [pairing code](setup.html#pairing-codes) for adding the reader to an AI app. |
| Connected apps | Lists the apps you've paired. Tap one to disconnect it. |
| Offline memory | Remote mode only, off by default. Keeps a saved copy of what you're reading on the relay, so your AI app can still answer while the reader is asleep or away. See [below](#offline-memory). |
| Device ID | The name your reader is registered under at the relay. Tap to reset it: every connected app is disconnected and has to be paired again. |

</div>

## Offline memory

Normally the assistant can only look at your book while the reader is awake and connected. With offline memory on, the reader keeps a saved copy on the relay, and your AI app gets its answers from that copy whenever the reader can't be reached. Those answers say that they come from a saved copy and when it was saved. Once the reader is back, the copy isn't used.

- **Off**: nothing is saved, and a copy saved earlier is deleted.
- **Save my place, highlights and notes**: the book's details, the page and chapter you're on, the table of contents, and your highlights and notes in that book.
- **Also save the pages around my place**: the same, plus the text of the page you're on, 2 pages before it and 10 after.
- **Keep the copy for**: 1, 7 or 30 days after its last update.

Turning it on shows what will be sent and asks you to confirm, and so does adding the page text later. Going back from saved pages to place and notes deletes the copy that held page text before a new one is saved. A line at the top of the menu shows what is saved and when.

While you read with Wi-Fi on, the reader updates the copy about once a minute, also when the MCP server is off. It also saves a few seconds after you open a book, when you close it, when you turn Wi-Fi off in KOReader and when the reader goes to sleep. It never turns Wi-Fi on to do this. There is one copy, for the book you had open last.

The assistant can read from the copy, but turning pages and adding highlights or notes still need the reader itself. See [Privacy and security](privacy.html#offline-memory) for how the copy is protected and when it is deleted.

## Battery

A running server keeps Wi-Fi in use and wakes the reader's processor regularly, so it uses more battery than reading with the server off. A few things keep that small:

- The server stops when the reader goes to sleep. Start it again after waking the reader, or turn on **Start server automatically**.
- In remote mode the reader waits on one open connection to the relay. While requests are coming in it checks that connection ten times a second. After a minute without a request it checks twice a second, so the first request after a quiet spell can take up to half a second longer.
- If the relay can't be reached, for example because Wi-Fi is off, the reader tries again after 5 seconds and then waits longer after each failed try, up to 30 seconds. When KOReader reports that Wi-Fi is back, it tries right away. If Wi-Fi comes back without KOReader noticing, reconnecting can take up to 30 seconds.

To use less, set an **Idle timeout** so the server stops by itself when you stop chatting. It is off by default. Stopping the server leaves Wi-Fi as it is, so turn Wi-Fi off yourself if you don't need it.

## Modes

### Remote mode (cloud relay)

This is the default, and the mode to use with Claude, ChatGPT, Gemini and other apps that connect from the cloud. Your reader keeps a connection open to the relay, and your AI app talks to the relay. It works from anywhere: the reader can be on your home Wi-Fi while you chat from your phone on mobile data.

See [Privacy and security](privacy.html) for what the relay does and doesn't see.

### Local mode

In local mode the reader listens on your Wi-Fi network and there is no relay in between. The app you connect still receives whatever it asks the reader for, and handles it the way it handles everything else you give it. The address looks like `http://192.168.1.50:8788` and is shown when the server starts.

Local mode only helps if your AI app runs on a device on the same network and connects from that device. Many apps, Claude's mobile app among them, connect from their own servers and can't reach it. It has been tested with GitHub Copilot in VS Code:

```json
"koreader": {
  "type": "http",
  "url": "http://192.168.1.50:8788"
}
```

> **Only on networks you trust.** Local mode has no sign-in. Any device on the same network can send the reader requests. Web pages you visit can't: the plugin rejects requests that come from other sites.
