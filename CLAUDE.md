# Working in this repository

## Keep the website in sync

The site in `docs/` (landing page and guides, published at https://laughedelic.github.io/mcp.koplugin/) describes what the plugin does and how to set it up. When a change affects what people see or do, update `docs/` in the same pull request.

| If you change | Also update |
| --- | --- |
| Menus, dialogs or wording on the reader | `docs/setup.md`, `docs/settings.md`, `docs/troubleshooting.md`, and the screens in `docs/_includes/setup-screens.html` |
| How an AI app connects or signs in (including the relay's sign-in page) | `docs/setup.md`, `docs/_includes/setup-screens.html`, `docs/troubleshooting.md`, `README.md` |
| Tools, resources or prompts: added, removed, renamed, or behaving differently | `docs/reference.md`, `docs/using.md`, and the demo story in `docs/index.html` if it shows that behaviour |
| Settings or modes | `docs/settings.md` |
| What the relay sees or stores, or how sign-in is secured | `docs/privacy.md` and `PRIVACY.md` |
| Which AI apps are known to work | `docs/setup.md`, `README.md` |

Changes that people never see (refactoring, tests, CI) need no site update.

`docs/README.md` explains how the site is put together, how to preview it, and how to change the demo and the pictures.
