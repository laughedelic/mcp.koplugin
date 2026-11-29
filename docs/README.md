# Website

The landing page and docs for the plugin, published to GitHub Pages by `.github/workflows/pages.yml`.

- `index.html` is the landing page. It is a plain HTML file.
- `*.md` are the docs pages. They share `_layouts/docs.html`; the sidebar order is in `_data/nav.yml`.
- `assets/` has the styles, fonts, icon and the demo script. `devices.css` draws the e-reader and the phone for both the landing page and the docs.
- `_includes/` has the device pictures used in the docs.

Every link is relative, so the site works at any address and `index.html` opens straight from disk.

## When to update it

The site describes what the plugin does and how to set it up, so it changes with the plugin. A pull request that changes what people see or do should update these pages too. The table in `CLAUDE.md` at the top of the repository says which pages go with which kind of change.

## Preview

```sh
gem install github-pages   # once
jekyll serve --source docs
```

## Changing the demo

The demo on the landing page is one story, written in `index.html` as the list `<ol data-story>`: chat lines, plus cues that say which device is in focus, what the reader shows and what the caption says. The comment above the list explains the format. Edit the list to change the demo. A step with an `id` starts a chapter, and each chapter has a button with a progress bar above the devices. `assets/demo.js` only plays the list and works out the timing from it, so it doesn't need to change unless the mechanics do.

While it plays, tapping a device pauses the story and brings that device forward; the play button in the middle carries on.

## Pictures in the docs

The docs reuse the demo's devices as still pictures. A page that uses them needs `devices: true` in its front matter.

- `{% include pair.html %}` puts the reader and the phone side by side. Say what the reader shows (`page`, `mark`, `note`) and what the chat says (`chat="you::…|tool::…|ai::…"`). `using.md` has examples.
- `{% include setup-screens.html %}` is the row of four screens in `setup.md`. Its wording follows the plugin's dialogs and the relay's sign-in page, so update it when those change.

## The demo book

The book is *Alice's Adventures in Wonderland*, with the text taken from Project Gutenberg. The two pages the reader shows are written out twice: in `index.html` for the landing page and in `_includes/reader.html` for the docs. Change both together, and copy the text from the source.

## Fonts

[Literata](https://github.com/googlefonts/literata) and [Atkinson Hyperlegible Next](https://www.brailleinstitute.org/freefont/) are served from `assets/fonts/` under the SIL Open Font License 1.1.
