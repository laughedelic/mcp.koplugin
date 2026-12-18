# ChatGPT directory package

What we upload to the ChatGPT plugin directory (OpenAI Platform > Plugins):

- `plugin.json`: the listing (name, descriptions, links, starter prompts), review test cases and release notes
- `mcp.json`: the public relay's MCP URL
- `skills/`: workflows packaged with the plugin (catch me up, vocabulary, book club) and the onboarding skill `get-started`, which `plugin.json` names as `onboardingSkill`. Each is a `SKILL.md` with `name` and `description` in its front matter. They use only the plugin's tools, so they need no code changes.

The Release workflow builds the ZIP and attaches it to each GitHub release. To build it locally, run `scripts/build-chatgpt-plugin.sh`. It puts the version from `_meta.lua` into `plugin.json` and adds `assets/icon.png` as the logo.

Not in the package, entered in the dashboard instead: the video walkthrough link (`review.demo_recording_url` is left out so it can be typed there) and reviewer access. Reviewers need no account: **Try it with a sample book** on the relay's sign-in page connects a demo reader.

Changing a test case or listing text needs a new ZIP. Tool changes on the relay are picked up by OpenAI's daily scan, without a new ZIP. Field reference: https://developers.openai.com/plugins/deploy/submission
