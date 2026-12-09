# <img src="docs/logo.png" alt="Manicule's app icon: a pointing hand with a spark at its fingertip" width="64" align="center"> Manicule

[![CI](https://github.com/Kombuchameister/Manicule/actions/workflows/ci.yml/badge.svg)](https://github.com/Kombuchameister/Manicule/actions/workflows/ci.yml)

**Work it out by hand, with an assistant that reads the page and does the grunt work. A free, open-source notes app for iPad, iPhone and Mac.**

<img src="docs/demo.png" alt="Manicule on iPad: a handwritten loop integral for the self-energy, finished on the same line in red typeset maths by the assistant, whose panel on the left shows the substitution and each step of the derivation" width="100%">

Manicule is for scientists, engineers and students who still think best with a pen: deriving, sketching, checking units, filling a page with an expansion. The assistant sits beside the page like a colleague at the next desk. You write; it looks at what you wrote when you ask, and answers straight away: the integral done, the algebra checked, the sign error found, a graph or a diagram drawn. You keep the parts you want and wipe the rest.

There is no subscription and no Manicule account. You connect your own AI provider and pay it directly, or use none at all; without one, Manicule is a complete handwriting app on its own.

## The assistant

On iPad and iPhone (not in the Mac build):

- **Talk to it about the page.** Start a session and ask out loud. It sees still pictures of the page, never your camera, and looks again when you ask about something new. Box an area to keep it to the part you mean, or turn on Follow My Writing and it keeps up as you go.
- **Answers in TeX, beside your ink.** Working and results appear in a floating panel as typeset maths, one step per line. The panel moves, folds and resizes, and can be pushed partly off the screen to leave you the page.
- **It writes on the page only when you ask.** Formulas, notes, arrows, boxes and highlights go in red on a layer of their own, on free space below or beside your writing and never over it. Keep a mark and it takes the colour you chose; dismiss it and it's gone.
- **Graphs and figures.** Ask for a plot and you get a real graph of the function that you can move and edit. Ask for a figure and it draws free-body diagrams, circuits, constructions, or solids in 3D with their hidden edges dashed.
- **Think Harder.** For a problem the voice model shouldn't rush, it hands the question to a stronger reasoning model (Gemini Pro, a model on your ChatGPT plan, or your chat model) and puts the full answer in the panel or on the page.
- **Checked in Lean.** Connect a manicule-cloud server in your own AWS account (Settings › Lean) and the assistant checks identities, inequalities and short proofs in Lean against Mathlib. The panel says "Checked in Lean" only when Lean accepted the code, and shows the code it checked. The server stops when idle, so the first check after a pause takes about 20 seconds.
- **Ask Your Notes.** Questions answered from your notebooks and imported PDFs, with the sources, and the model that answered named.
- **Handwritten maths to TeX.** Lasso an equation and get its LaTeX.
- **Tutor mode, if you want it.** By default the assistant gives results. Switch its style to Tutor in Settings and it guides you with hints and questions before giving the answer.
- **Your provider, your key.** The live assistant runs on Gemini Live, OpenAI's Realtime API or another Realtime-compatible server (such as xAI's Grok voice). Ask Your Notes works with Gemini, the OpenAI API, Claude (Anthropic), a ChatGPT plan, any OpenAI-compatible server (OpenRouter, Ollama, LM Studio and others), or Apple's on-device model. Keys stay in the device's keychain, and requests go straight from your device to the provider.

## Everything else

Manicule is built only on Apple frameworks (SwiftUI, PencilKit, PDFKit, Vision, SwiftData), with no third-party packages, no ads and no tracking. Your notes stay on your device, with a copy in your own private iCloud storage if you turn sync on. The one exception is the assistant: if you connect an AI provider, what you ask it about goes to that provider (see [Privacy](#privacy)).

To build it yourself, see [Getting started](#getting-started).

### Writing

- Apple Pencil writing with palm rejection, pressure and tilt.
- A tool tray of up to eight pens (pen, fineliner, fountain, calligraphy, pencil, highlighter, crayon, watercolour), an eraser for whole or partial strokes that can be kept to the highlighter, a lasso, and the shortcuts you pick: Picture, Text Box, Sticker, Link, Study Tape, Ruler, Zoom Window, Handwriting to Text and Shapes.
- Draw and hold: rest the pen at the end of a line, circle, rectangle or other straight-sided shape and it straightens. A hooked or barbed line becomes an arrow.
- Line Smoothness: a setting that squares or rounds the corners of what the pen and fineliner write, with a slip of paper in Settings to try it on.
- Shapes: drag out a line, arrow, circle, rectangle or triangle in the current pen's ink.
- Pencil gestures: scribble over ink to erase it, loop round ink to select it, and choose what double-tap and squeeze do. A squeeze can bring an ink dish of your pens to the Pencil's tip.
- Finger taps: two fingers undo and three redo, or choose another action for each, and for a one-finger double-tap.
- Lasso ink, resize, stretch and turn it, change its colour and line width, carry it to another page, and cut, copy and paste it, also to and from Notes.
- Handwriting to text, read on the device: convert a selection, or have writing set as type as you go. Translate it with Apple's translator.
- A zoom window for writing small and neat.
- Whiteboards: a page with no edges, for diagrams and brainstorming.
- Zoom up to 5× with sharp ink, Fit Width (⌘0) and Fit Page (⌘9).
- Undo and redo for ink and page changes, and keyboard shortcuts for most actions.
- Draw with the Pencil only, or with a finger too.
- Pages scrolled continuously, or shown one at a time and turned with a swipe.
- Focus mode (⌃⌘F), notebook tabs, and two notebooks side by side in one window.

### Presenting

- Present one page at a time (⌥⌘↩), with a laser pointer.
- On a second screen the audience sees only the page. The iPad keeps the controls, presenter notes, the next page and a timer.

### Notebooks and paper

- Fourteen paper templates (ruled, grid, dotted, Cornell, planners, music staff, storyboard and more), nine paper colours, and Letter, A4, A5 and widescreen pages.
- Your own paper from a PDF page or a picture.
- New notebook starters and Quick Note (⇧⌘N).
- A page navigator for jumping, reordering, inserting, duplicating and deleting pages, one at a time or several selected together.
- Bookmarks, and links to another page, another notebook or a web address.

### PDFs and pictures

- Import PDFs and write on them. Select their text to copy or highlight it, and use a highlighter that snaps to a line of text. Scanned PDFs work too.
- A PDF's own table of contents in the page navigator, with chapters that fold and a tap to jump to one.
- Insert photos as pages, or scan paper with the camera. Printed words are read for search.
- Pictures you can move, resize, rotate, crop and layer.
- Paste a copied picture or screenshot where you hold a finger on the page, or as a page of its own.
- Forty vector stickers, plus stickers cut out of your own photos.
- Study tape that hides what is under it until you tap it.
- Typed text boxes with fonts, styles, lists, checklists and LaTeX formulas, and today's calendar events.
- Export as PDF (vector ink, searchable handwriting, working links), as images, as SVG with every stroke a shape of its own, as text or Markdown, or a page as a time-lapse video.

### Studying

- Flashcards made from study tape, from handwriting or by hand, with spaced repetition.
- A study guide of main points and practice questions, written on the device by Apple Intelligence.

### Audio

- Record alongside a notebook, then replay it with your ink appearing as it was written.
- Transcripts made on the device, never on a server. Tap a line to hear it.

### Library

- Cloth, Print and first-page covers.
- A daily journal with Today's page (⌘T) and On This Day.
- A This Week strip and a writing calendar. No streaks, badges or reminders.
- Locked notebooks, opened with Face ID, Touch ID or the passcode. A lock hides a notebook in the app; it does not encrypt its files.
- Folders inside folders, tags, smart shelves, favourites, sorting, and a list view.
- Recently Deleted, emptied after 7, 30 or 90 days.
- Search across handwriting, typed text, PDFs, scans and transcripts, Find in Notebook (⌘F), and Spotlight.
- iCloud sync between your devices, and a backup of the whole library to one file.
- Light, Dark or the system appearance, and a left-handed layout.

### Everywhere else

- English, Spanish, French and German. The translations are machine-made and not yet checked by native speakers.
- Home Screen and Lock Screen widgets, Control Center buttons, and Shortcuts and Siri.

## Requirements

- Xcode 27 or later (iOS 27 SDK, Swift 6). The app uses newer APIs where the device has them, so older Xcodes fail to compile.
- iPadOS 18 or later on iPad, and iOS 18 or later on iPhone.
- macOS 26 or later on the Mac, where it runs as a Mac Catalyst app.

## Privacy

Manicule has no accounts and no analytics.

The assistant is the only part of the app that sends your notes anywhere, and only once you connect an AI provider in Settings. What a feature works with (the text of your pages, a picture of the page or area you point it at, or your voice in a live session) then goes straight from your device to that provider, under the provider's own terms. Nothing passes through a server of this project, because there isn't one. With the on-device model (On This iPad), or with no provider set up, nothing is sent.

Everything else happens on the device. Handwriting, speech and printed text are read there. Transcription runs only when you ask, and only if the device can do it without a server. Translation and study guides also run on the device. The calendar is read only for today's events, and the camera only while you scan.

On a device that has never synced, iCloud sync copies nothing until you allow it in Settings › iCloud. With it on, your library goes to the app's private container in your own iCloud. A build without the iCloud capability, such as one signed with a free developer account, syncs through a folder you pick in Files instead: anyone who can read that folder, such as people it is shared with or the service that holds it, can read the copy, locked notebooks included, so pick a folder only you can reach. The writing history (`Library/activity.json`) is never synced, though your backups include it; Settings › Writing History turns it off or clears it.

The widgets read a small snapshot the app writes to its shared container on the device. A locked notebook's title and cover are never in it, nor in Spotlight, and its name isn't offered to Siri. A lock keeps a notebook closed in the app but doesn't encrypt it beyond what the system does for every app, so a backup, iCloud copy or sync folder holds it like any other.

## Getting started

```bash
git clone https://github.com/Kombuchameister/Manicule.git
```

```bash
cd Manicule && open Manicule.xcodeproj
```

To run on your iPad, copy the signing settings, which git ignores:

```bash
cp Config/Signing.local.xcconfig.example Config/Signing.local.xcconfig
```

Set your team ID and a bundle ID prefix you own. The bundle IDs, App Group and iCloud container follow the prefix (`<prefix>.Manicule`, `group.<prefix>.Manicule`, `iCloud.<prefix>.Manicule`); set `APP_GROUP` or `ICLOUD_CONTAINER` if yours differ. Set the team there, not in Signing & Capabilities, which writes it into the project. A free developer account can't sign the iCloud capability: uncomment `APP_ENTITLEMENTS` and `MAC_APP_ENTITLEMENTS` in the same file, and the app syncs through a folder you choose instead (Settings › iCloud › Choose Sync Folder…).

Pick your iPad and run. Only the Apple Pencil draws at first; **⋯ › Draw With › Pencil and Finger** lets a finger draw too.

Run the unit tests (`ManiculeTests`) from Xcode's Test navigator. ⌘U also runs the UI tests, which are much slower.

## Architecture

```
Manicule/
├── Agent/        The assistant: AI providers, live sessions, Ask Your Notes, ChatGPT sign-in
├── App/          Entry point, launch, shortcuts, test-only seeds and probes
├── Launch/       The launch splash
├── Models/       Manifest types, pages, covers, paper, tools
├── Storage/      Notebook packages, manifest codec, SwiftData library index
├── Canvas/       Page stack (one PencilKit canvas per visible page), page items, rendering
├── Editor/       NotebookDocument (model, undo, autosave), editor chrome, navigator, recorder
├── Library/      Library views, covers, new-notebook sheet, library store
├── Study/        Flashcards, review and the study guide
├── Design/       Colour tokens, typography, shared controls, cover renderer
├── Services/     Export, backup, iCloud sync, recognition, scanning, locks, Spotlight
├── Settings/     Settings and acknowledgements
└── Resources/    Fonts and their licences, privacy manifest, string catalogs
ManiculeWidgets/   Widgets and Control Center buttons
Shared/           Code shared by the app and the widgets: the app icon art, the widget snapshot, control actions
```

The main decisions, with measurements, are in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md). The visual system is in [docs/DESIGN.md](docs/DESIGN.md). The steps for checking features on a real iPad or Mac are in [docs/DEVICE-CHECKS.md](docs/DEVICE-CHECKS.md).

- **One package per notebook.** Each notebook is `Library/<id>.manicule/`: a `manifest.json`, one ink file per page, plus assets, thumbnails and recognised text. Saves write only changed pages, atomically, with the manifest last, off the main thread. Files that can't be read are set aside as `.corrupt`, never overwritten.
- **One canvas per visible page.** Pages sit in a UIKit scroll view and only the visible pages ±1 have a `PKCanvasView`, so cost follows what's on screen, not the notebook's size.
- **One undo history.** Strokes and page changes register against the document, not the views, so undo survives canvases being recycled.
- **One document per notebook.** Every window shares it. Closing waits for recordings, imports and the last save, and a failed save keeps the editor open.
- **The index is a cache.** SwiftData indexes the library for sorting and search, and can always be rebuilt from the manifests.

## Where it comes from

Manicule began as a fork of [OwlLuna](https://github.com/owaisazmal/OwlLuna) by Owais Khan, and has grown its own way since, most of all with the assistant. OwlLuna's MIT license and copyright notice come with it, in [LICENSE](LICENSE) and in the app's Settings › About › Acknowledgements.

A manicule is the little pointing hand ☞ readers once drew in the margins of books: *look here, this matters*.

## Status

Manicule is a personal project, shared as it is. It isn't maintained on any schedule, and pull requests aren't accepted. You're welcome to fork it and make it your own; that's what the MIT license is for. Bug reports in [GitHub Issues](https://github.com/Kombuchameister/Manicule/issues) are read, but there's no promise of a fix. Report security problems privately, as [SECURITY.md](SECURITY.md) describes.

## License

[MIT](LICENSE), as OwlLuna's is. Keep both copyright lines in any copy.
