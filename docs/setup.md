---
title: Set up
description: Install the KOReader MCP plugin, turn on the server and connect Claude, ChatGPT or Gemini.
devices: true
---

Setup takes about five minutes: install the plugin, turn on the server, then add the reader to your AI app.
{: .lede}

You need an e-reader (or phone or tablet) running [KOReader](https://koreader.rocks), Wi-Fi, and an AI app that can connect to a remote MCP server. Claude, ChatGPT and Gemini have been tested.

> **Just curious?** You can try it before installing anything on your reader. Add the connector to your AI app as in [step 3](#3-connect-your-ai-app), and on the sign-in page choose **Try it with a sample book**. Your AI app connects to a demo reader with *Alice's Adventures in Wonderland* open, and the reader opens in a new browser tab, so you can watch it turn pages and show highlights while you chat. When you're ready for your own reader, come back here, and [switch from the demo](#switching-from-the-demo) once it's set up.

## 1. Install the plugin

### From KOReader (recommended)

If you use the [App Store plugin](https://github.com/omer-faruq/appstore.koplugin) or a similar plugin manager, search it for "MCP" and install from there. You also get updates this way.

### By hand

1. Download the [latest release]({{ site.repo }}/releases/latest) and unpack it.
2. Rename the folder to `mcp.koplugin` if it has a different name, and copy it into the `plugins` folder inside KOReader's folder on your reader.
3. Restart KOReader.

To update, replace the folder with the new version.

## 2. Turn on the MCP server

1. With a book open, tap the top of the screen to open the menu and go to the **Tools** tab.
2. Tick **MCP server**.

The reader connects to the cloud relay. The first time, it then shows what you need for the next step: the server address and a 6-digit pairing code.

Unless you run your own relay, the address is:

```
https://mcp-relay.laughedelic.workers.dev/mcp
```

> **What's the relay?** Most AI apps connect from their own servers, so they can't reach a device on your home Wi-Fi directly. The relay is a small open-source service that passes requests between the two. It doesn't store your books or notes. [More about it](privacy.html).

## 3. Connect your AI app

It goes the same way in every app:

{% include setup-screens.html %}

### Claude

1. Open [**Settings → Connectors → Add custom connector**](https://claude.ai/settings/connectors?modal=add-custom-connector).
2. Give it a name, such as "KOReader", and paste the server address.
3. Claude opens the relay's sign-in page. Type in the [pairing code](#pairing-codes) from your reader.
4. The reader confirms that Claude is connected. Start a new chat; the connector is in the **+** menu.

Once added, the connector works in Claude on the web, desktop and mobile.

### ChatGPT

1. Open **Plugins** (in the sidebar, or in Settings), then **Add → Add custom MCP server**.
2. Name it "KOReader", paste the server address as the connection, accept the warning and choose **Create as a plugin**.
3. On the relay's sign-in page, type in the [pairing code](#pairing-codes) from your reader.
4. In a chat, pick KOReader from the **+** menu or mention it with **@**, and ask about the book you're reading.

### Gemini

1. In the Gemini app, open **Settings → Developer mode → Create new** (app).
2. Paste the server address.
3. On the relay's sign-in page, type in the [pairing code](#pairing-codes) from your reader.
4. Start a chat and ask about the book you're reading.

### Other apps

Any app that supports remote MCP servers with OAuth sign-in should work: add the server address as a new MCP server or connector and enter the pairing code when asked. If you try one, [tell us how it went]({{ site.repo }}/issues).

Apps that can reach your home network (some desktop tools can) can also connect without the relay. See [local mode](settings.html#local-mode).

### Pairing codes

A pairing code proves that the person adding the connector is the one holding the reader.

- **Getting one.** With the server running, long-press **MCP server** in the Tools menu and choose **Connect an AI app**. The same item is under **Settings → Network → MCP server**.
- **One code, one app.** Each code works once and expires after 10 minutes. For another app, or if the code ran out, tap **New code**.
- **Seeing who's connected.** **Connected apps**, next to **Connect an AI app**, lists the apps you've paired. Tap one to disconnect it.

### Switching from the demo

If you tried the demo reader first, your AI app is still connected to it. On the demo reader's page, choose **Switch to my own reader**. The next time your AI app talks to KOReader, it asks you to sign in again: type in the pairing code from your reader.

If your app doesn't ask, or you closed the demo page, disconnect the connector in your AI app (in Claude: **Settings → Connectors**, then **Disconnect**), connect it again, and type in the pairing code from your reader this time.

## 4. Try it

Open a book on the reader, then ask your AI app:

> What am I reading in KOReader right now?

If the answer names your book and where you are in it, everything works. Continue with [Using it](using.html). If not, see [Troubleshooting](troubleshooting.html).
