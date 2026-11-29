---
title: Settings and modes
description: The MCP server's settings in KOReader, and the difference between cloud relay and local mode.
---

## Where things are

- **Tools → MCP server** turns the server on and off. Long-press it while the server is running to see connection details, get a pairing code (**Connect an AI app**) or see **Connected apps**. While the server is stopped, a long-press switches between remote and local mode.
- **Settings → Network → MCP server** has everything else.

Long-press any item in a KOReader menu to read its help text.

## Gestures and ZenOS

The plugin adds two actions you can put on a gesture (**Settings → Taps and gestures → Gesture manager**, under **General**): **Toggle MCP server** and **MCP server details**.

With [ZenOS](https://github.com/xZenLabs/zen-os):

- With Zen Mode on, the menus above are under **Zen Settings → KOReader**.
- You can put **Toggle MCP server** on a Controls, Launcher or Navbar button with **Add → Action → General**. The button doesn't show whether the server is on.
- The **MCP server** status bar item (**Zen Settings → Interface → Status bar**) shows `MCP ☁` when connected through the relay, `MCP …` while connecting and `MCP` in local mode. It's hidden while the server is stopped.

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
| Device ID | The name your reader is registered under at the relay. Tap to reset it: every connected app is disconnected and has to be paired again. |

</div>

## Modes

### Remote mode (cloud relay)

This is the default, and the mode to use with Claude, Gemini and other apps that connect from the cloud. Your reader keeps a connection open to the relay, and your AI app talks to the relay. It works from anywhere: the reader can be on your home Wi-Fi while you chat from your phone on mobile data.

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
