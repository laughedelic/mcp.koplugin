# ChatGPT directory package

What we upload to the ChatGPT plugin directory (OpenAI Platform > Plugins):

- `plugin.json`: the listing (name, descriptions, links, starter prompts), review test cases and release notes
- `mcp.json`: the public relay's MCP URL

Build the ZIP with `scripts/build-chatgpt-plugin.sh`. It puts the version from `_meta.lua` into `plugin.json` and adds `assets/icon.png` as the logo.

Not in the package, entered in the dashboard instead: the video walkthrough link (`review.demo_recording_url` is left out so it can be typed there) and reviewer access. Reviewers need no account: **Try it with a sample book** on the relay's sign-in page connects a demo reader.

Changing a test case or listing text needs a new ZIP. Tool changes on the relay are picked up by OpenAI's daily scan, without a new ZIP. Field reference: https://developers.openai.com/plugins/deploy/submission
