# YouTube package

## Title

A 295 MB Finder That Searches Your Mac by Meaning

(49 characters, inside the 60-character desktop cut, carries a number. Scored 94/100 by
`yt-package/title.py`. Runners up: "I Built a Finder That Searches Your Mac by Meaning" 76,
"Search Your Mac by Meaning, Fully Offline" 76.)

## Thumbnail brief

- Three words: **295 MB**
- Expression: mild disbelief, one eyebrow, looking at the screen not the camera.
- Framing: the app window on the left, a Finder window on the right, both showing the same query
  typed in, so the pairing reads without any text.
- Background: dark desktop, the search field glowing. The number has to hold contrast at feed size,
  so it sits on a solid plate, not over the UI.
- The thumbnail does not repeat the title: the title says what it does, the thumbnail says how small
  it is.

## Description

Search your Mac by what is inside the file, not what it is called. Finder Lite is a free, open
source macOS app that runs a 295 MB embedding model on your own machine. Text, Markdown, code and
PDFs, fully offline, no account, no cloud.

Repo: https://github.com/harishkotra/finder-lite

Chapters
00:00 Spotlight finds names, not ideas
00:45 The 295 MB model download, and why it is not 865 MB
02:10 Picking folders and watching the first index run
03:40 Searching for a sentence I could never use as a filename
05:20 The numbers: 13.3 chunks/s on an M2, 1.3 hours for 10,000 files
06:30 What is inside the index (one SQLite file)
07:45 The trap that cost me the most time (n_embd vs n_embd_out)
09:00 Build it yourself with ./build.sh

What is covered: the full build, from the model download and folder picker through to a search that
returns a passage instead of a filename. The measured throughput on an M2 with 8 GB, and the design
choices that follow from it.

Who it is for: anyone who wants to build an on-device retrieval app, and anyone tired of remembering
filenames. You should be comfortable running two commands in a terminal. The app is Swift and
llama.cpp, so if you have never touched Swift, treat this as a working reference rather than a
tutorial.

What it assumes: macOS 14 or later on Apple Silicon, and the Xcode Command Line Tools. The model is
Apache 2.0 by Google DeepMind and is downloaded by the app on first run.

[**Built By Harish Kotra**](https://harishkotra.me)

[Checkout my other builds](https://dailybuild.xyz)

## Tags

embeddinggemma, local llm, semantic search, macos app, llama.cpp, on-device ai, swiftui, rag,
sqlite, privacy, offline ai, file search, embeddings, apple silicon, metal

## Query test

The three searches this video should win:

1. "mac semantic file search"
2. "search mac files by content locally"
3. "embeddinggemma 2 local app"

Check: the title contains "Finder", "Mac" and "Searches", and the first two description lines contain
"Search your Mac by what is inside the file" plus "free, open source macOS app". "semantic" is not in
the title, so it lives in the description and tags. If this video underperforms on search, the fix is
the title, not the description.

**Ship it, or change it?**
