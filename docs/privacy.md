---
title: Privacy and security
description: What the cloud relay sees and stores, how sign-in works, and how to run your own relay.
---

The short version: your books stay on your reader. When you ask about one, the parts the assistant asks for travel to your AI app, and nowhere else.
{: .lede}

## Who sees what

- **Your reader** holds the books, highlights and notes. The plugin only answers requests while the MCP server is on.
- **The relay** passes requests and answers between your AI app and your reader. It doesn't store book text, highlights or notes, unless you turn on [offline memory](#offline-memory). It does keep what it needs to route and authorize requests: your reader's device ID, hashed sign-in secrets, which apps you've connected, and the plugin's list of tools, so it can tell your AI app that the reader is offline.
- **Your AI app** receives whatever it asked the reader for (the current page, search results, your highlights and so on) and handles it under its own privacy policy.

In [local mode](settings.html#local-mode) there is no relay at all.

**The demo reader** on the sign-in page (**Try it with a sample book**) is answered by the relay itself from a public-domain book. It keeps the page you're on and the highlights and notes your AI app adds there, so its page in your browser can show them, and forgets them after a day without use. To keep it from being overused, the relay counts demo sign-ins per IP address for an hour.

The [privacy policy]({{ site.repo }}/blob/main/PRIVACY.md) has the full list of what the public relay stores, for how long, and how to have it deleted.

## How the relay keeps others out

- You connect an app by typing in a one-time code from your reader's screen, so only someone holding the reader can pair with it. A code works once and expires after 10 minutes.
- The app then gets an access token through a standard OAuth flow. The token is tied to your reader and expires after an hour.
- The reader proves who it is with a secret it generates itself and sends to the relay over the encrypted connection, so knowing your device ID isn't enough to receive your requests.
- The relay keeps only hashes of that secret and of pairing codes, not the values themselves.
- All traffic is encrypted, and the plugin checks the relay's certificate before sending anything. If your reader's date is far off, this check fails. Set the date and time and try again.

## Offline memory

[Offline memory](settings.html#offline-memory) is optional and off by default. If you turn it on, your reader sends the relay a copy of what you're reading (your place, the table of contents, your highlights and notes, and, if you choose, the text of a few pages around your place), so your AI app can still answer while the reader is asleep or away. The copy never includes the book's file name.

- The relay encrypts the copy as soon as it arrives. The key that opens it exists only inside the sign-in of each AI app you connected, and the relay can use it only while that app presents its valid access token. A copy of the relay's storage alone can't be read.
- The copy is readable inside the relay's program at two moments: when it arrives from your reader, and when one of your connected apps asks about your book while the reader is offline. It is not logged and not used for anything else.
- Only your reader can save, replace or delete the copy. Only apps you connected get answers from it.
- It is deleted when you set offline memory to **Off**, when you stop saving pages (a copy without page text takes its place), when you reset the device ID, when you disconnect the last app that could open it, and 30 days after its last update at the latest (you can choose 1 or 7 days).

## Disconnecting apps

To disconnect one app, open **MCP server → Connected apps** on the reader and tap it. It loses access until you connect it again.

To cut off every connected app at once, reset the device ID under **Settings → Network → MCP server**. The reader registers again under a new ID, and you pair your apps again.

## Running your own relay

The relay is [open source]({{ site.repo | replace: "mcp.koplugin", "koreader-mcp-cloud-relay" }}) and runs on Cloudflare Workers' free tier. Deploy your own copy, then enter its address under **Settings → Network → MCP server → Relay server**. From then on, nothing passes through anyone's server but yours.

The public relay is run by the plugin's developer for as long as it stays within the free tier.

## A fair warning

This is early software from one developer, offered without guarantees. The code for both the [plugin]({{ site.repo }}) and the relay is open, and reviews are welcome.
