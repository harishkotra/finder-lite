# Finder Lite

Search your Mac by what is inside the file, not what the file is called. Text, Markdown, code and PDFs. Everything runs on your machine, offline, with a 295 MB model instead of an 865 MB one i.e., Google's Embedding Gemma 2.

<img width="897" height="546" alt="Screenshot at Oct 17 22-29-55" src="https://github.com/user-attachments/assets/4a2a5b26-0e84-4bc3-a249-88828762d88a" />
<img width="899" height="547" alt="Screenshot at Oct 17 22-33-06" src="https://github.com/user-attachments/assets/af8c7297-d180-41bb-8161-c609e1743028" />
<img width="897" height="545" alt="Screenshot at Oct 17 22-33-34" src="https://github.com/user-attachments/assets/2d03b41b-e95b-456f-836f-ca4b00c1432c" />
<img width="898" height="546" alt="Screenshot at Oct 17 22-33-57" src="https://github.com/user-attachments/assets/2598c99e-8136-456e-9f0f-42ccbc0fb306" />


---

## The problem this solves

Spotlight matches names and indexed words. It cannot help when you remember the idea and not the filename. "the clause about pets", "the retry logic we wrote for 429s", "where we decided against the annual plan" are all searches Spotlight will lose.

A local embedding model fixes exactly that. `Finder Lite` embeds every chunk of text it can read, stores the vectors in one SQLite file, and ranks your files by meaning at query time. No account, no cloud call, no telemetry. The network is used once, to download the model.

## What makes this one different

There are already good apps in this lane. `DigUp` (4.3k stars, MIT) does local multimodal search over photos, audio, video and PDFs with the full 740M EmbeddingGemma 2 build and an 865 MB download. `Omni` is a serious native app with a 2.7M file index and an arXiv paper. Google ships its own experimental Foresight app.

Finder Lite is deliberately the small one:

| | Finder Lite | Multimodal builds |
| --- | --- | --- |
| Model download | **295 MB** | 865 MB and up |
| Reads | text, Markdown, code, PDF text | plus images, audio, video, OCR |
| Stored vector | 256d (Matryoshka truncation) | 768d |
| RAM while idle | none, the model is not loaded | varies |
| Runs on an 8 GB Mac | yes | tight |

If you want to search a photo of a zebra or a minute of a podcast, use DigUp. If you want your notes, docs and source code to be searchable by meaning on a small machine, this is the smaller tool.

## How it works

```
        first run                                    every search
  ┌──────────────────┐                        ┌──────────────────────┐
  │ download 295 MB  │                        │ type a sentence      │
  │ verify sha256    │                        │ embed the query      │
  └────────┬─────────┘                        │ 1 x 768 -> 256d      │
           │                                  └──────────┬───────────┘
  ┌────────▼─────────┐    ┌──────────────┐               │
  │ pick folders     │    │ llama.cpp    │               │
  │ (NSOpenPanel)    │    │ Metal, 8 seqs│               │
  └────────┬─────────┘    │ per encode   │               │
           │              └──────┬───────┘               │
  ┌────────▼─────────────────────▼────────┐              │
  │ walk + extract + chunk + embed         │              │
  │ incremental: mtime + size decide       │              │
  └────────┬───────────────────────────────┘              │
           │                                              │
  ┌────────▼───────────────────────────────┐   ┌──────────▼───────────┐
  │ index.sqlite3                          │   │ cosine over every    │
  │  folders / files / chunks(text + vec)  │──▶│ chunk, vDSP, top-k   │
  └────────────────────────────────────────┘   └──────────┬───────────┘
                                                          │
                                              ┌───────────▼───────────┐
                                              │ best chunk per file   │
                                              │ + small name boost    │
                                              └───────────────────────┘
```

One process, one SQLite file per model, and the model is not loaded until you search. About 4,300 lines of Swift: 1,640 in the core library, the rest in the app, the views and the command line.

### The three pieces of code that decide whether this works

**Packing sequences into one encode call.** This is why the app is faster than the same model behind a server. Eight passages go into one `llama_batch`, each with its own sequence id, and come back as eight vectors:

```swift
var batch = llama_batch_init(Int32(flat.count), 0, Int32(texts.count))
defer { llama_batch_free(batch) }
var idx = 0
for (seq, len) in lengths.enumerated() {
    for pos in 0..<len {
        batch.token[idx] = flat[idx]
        batch.pos[idx] = Int32(pos)
        batch.seq_id[idx]![0] = Int32(seq)     // which sequence this token belongs to
        idx += 1
    }
}
batch.n_tokens = Int32(flat.count)
let rc = isEncoder ? llama_encode(ctx, batch) : llama_decode(ctx, batch)
```

`llama_batch_init` rather than `llama_batch_get_one`, because the latter hands back a batch pointing
at the caller's token array and Swift only guarantees that pointer for the duration of the call. Under
optimisation the batch dangles before the encode reads it. That was a release-only crash.

**Truncating 768 dimensions to 256, then normalising.** EmbeddingGemma 2 is Matryoshka trained, so
the first 256 values of the vector are a usable embedding on their own. A third of the disk, a third
of the dot product, and ranking barely moves:

```swift
var v = Array(UnsafeBufferPointer(start: ptr, count: nativeDim))
if dim < nativeDim { v = Array(v[0..<dim]) }       // 768 -> 256
var norm: Float = 0
for x in v { norm += x * x }
norm = sqrt(norm)
if norm > 0 { for i in v.indices { v[i] /= norm } }
```

**One dot product per chunk, over one contiguous matrix.** Every stored vector is already unit length,
so cosine similarity is a dot product, and the whole index sits in a single `[Float]` buffer:

```swift
matrix.withUnsafeBufferPointer { m in
    q.withUnsafeBufferPointer { qp in
        guard let mb = m.baseAddress, let qb = qp.baseAddress else { return }
        for i in 0..<n {
            var dot: Float = 0
            vDSP_dotpr(mb + i * dim, 1, qb, 1, &dot, vDSP_Length(dim))
            scores[i] = dot
        }
    }
}
```

The prompt format is the fourth thing that matters and it is easy to get wrong, so it travels with the
model rather than living in the app:

```swift
/// EmbeddingGemma 2: short task prefixes on both sides.
public static let embeddingGemma2 = PromptFormat(
    documentTemplate: "title: {title} | text: {text}",
    queryTemplate: "task: search result | query: {query}")

/// BGE: the query carries an instruction, the document does not.
public static let bge = PromptFormat(
    documentTemplate: "{text}",
    queryTemplate: "Represent this sentence for searching relevant passages: {query}")
```

## Measured on real hardware

Apple M2 mini, 8 GB RAM, macOS 15.5, llama.cpp b11706 with Metal, `embeddinggemma-2-Q8_0.gguf`
(295.5 MB), 256d stored vectors, 8 sequences per encode call.

```
$ finder-lite bench ~/.hermes/skills --files 100
model: EmbeddingGemma 2 | 768d native -> 256d stored | mean pooled, non-causal | batch 8
files: 100, chunks: 627
embedding: 13.3 chunks/s, 2.12 files/s
projection: 1,000 files ~= 8m, 10,000 files ~= 1.3h
```

| What | Number |
| --- | --- |
| Embedding throughput | 13.3 chunks/s, 2.12 files/s |
| Encoder throughput (llama-bench, pp512) | 4,145 tokens/s on Metal |
| 1,000 files, first pass | about 8 minutes |
| 10,000 files, first pass | about 1.3 hours |
| 5,000 files, second pass | seconds, unchanged files are skipped |
| Query time | 1 embedding plus one dot product pass |
| Stored vector | 256 x 4 bytes = 1 KB per chunk |

The same model through `llama-server` measured 9.8 chunks/s. Packing 8 sequences into one encode call
is why the app is faster than its own server path.

## Install

There is no signed or notarised binary, on purpose. This is an open source project you build
yourself, so nothing is hidden behind an installer.

Requirements: Apple Silicon, macOS 14 or later, Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/harishkotra/finder-lite
cd finder-lite
./build.sh                 # builds, assembles dist/Finder Lite.app, ad-hoc signs it
open "dist/Finder Lite.app"
```

First run does three things, in this order:

1. Offers the model download. It is verified against a SHA-256 before it is kept.
2. Asks which folders to index. Nothing outside them is ever read.
3. Indexes them, with a progress bar, a rate and an estimate. Search works the whole time.

If you move the app to another Mac and macOS blocks it, either right-click the app and choose Open,
or clear the quarantine flag:

```bash
xattr -dr com.apple.quarantine "/Applications/Finder Lite.app"
```

## Settings

Everything lives in one JSON file, `~/Library/Application Support/FinderLite/settings.json`, which
the app and the command line both read. Change it in either place and the other sees it immediately.

**Model.** Which embedding model to use. Three are built in, plus any GGUF file you already have.

**Search.** How many results to show.

**Indexing.** Skip hidden files. Skip files larger than N MB. A list of folder names never to walk
into (`node_modules`, `.git`, `Library` and so on, editable). How many dimensions to store. Index now,
or clear the index.

**Shortcut.** Turn the global shortcut on or off, and record a new one by pressing the keys. Uses no
special permission, so there is nothing to grant.

**General.** Open at login. Show the menu bar icon. Show the Dock icon. The folder list, with Remove
for each one.

## Menu bar and the global shortcut

The app can live in the menu bar: a magnifying glass that reports what is indexed, offers Index now
or Pause, and has Settings and Quit. Turn off the Dock icon in Settings and it becomes a menu bar app
properly, which is how a search tool should behave.

The global shortcut (default `cmd+shift+space`) brings the window forward from anywhere. It is
registered with Carbon's `RegisterEventHotKey` rather than an `NSEvent` global monitor, because a
global monitor for key events requires the user to grant Accessibility permission, and asking for
that to open a search box is a bad trade. If the combination is already owned by another app, the
Settings tab says so with the raw status code rather than silently doing nothing.

## Models

EmbeddingGemma 2 is the default, and the app is built around it. The other two exist so nobody has to
take that on faith. Each is a real download with a hash that was checked against the file:

| Model | Download | Native dim | Pooling | Licence |
| --- | --- | --- | --- | --- |
| EmbeddingGemma 2 (Q8_0) | 295.5 MB | 768 | mean | Apache 2.0 |
| Nomic Embed Text v1.5 (Q8_0) | 139.4 MB | 768 | mean | Apache 2.0 |
| BGE small English v1.5 (f16) | 64.2 MB | 384 | cls | MIT |
| Custom GGUF | your file | read at load | mean | yours |

Two things about this are easy to get wrong, so both are explicit in the code:

**A prompt format belongs to the model, not to the app.** EmbeddingGemma 2 wants
`title: ... | text: ...` on documents and `task: search result | query: ...` on queries. Nomic wants
`search_document:` and `search_query:`. BGE wants an instruction on the query only. Using the wrong
one measurably hurts ranking, so the format travels with the model.

**Each model keeps its own index.** Vectors from different models are not comparable, and searching
across two of them would return confident nonsense. So `index.sqlite3` belongs to the default model
and every other model gets `index-<id>.sqlite3`. Switching back to a model you already indexed does
not cost you another first pass.

Verified: 40 files indexed under EmbeddingGemma 2, switched to BGE which correctly reported an empty
index, indexed that separately, switched back and found the original 40 files still there.

## Command line

The app and the CLI are the same binary. Everything below works without the GUI.

```bash
BIN=$(swift build -c release --show-bin-path)/finder-lite

$BIN download-model                  # fetch and verify the weights
$BIN models                          # the models, and what is installed
$BIN settings                        # show settings, or: settings set <key> <value>
$BIN index ~/Documents ~/code        # incremental, repeatable
$BIN remove-folder ~/Documents       # stop indexing one folder, forget its files
$BIN clear-index                     # forget every file, keep the folder list
$BIN search "why did the deploy fail"
$BIN stats
$BIN bench ~/Documents --files 200   # what your machine actually does
$BIN hotkeytest                      # check a shortcut parses (--register to try it)
$BIN selftest                        # verify the pipeline against itself
$BIN smoke                           # drive the app's state machine with no window
$BIN pausetest                       # prove that Pause actually stops a running index
$BIN trace                           # the launch log, and what the last run left behind
$BIN crashtest                       # die on purpose, to prove the crash trace works
```

Switching model from the terminal:

```bash
$BIN settings set model bge-small-en-v1.5
$BIN settings set custom-model ~/models/some-embedder.gguf
$BIN settings set hotkey ctrl+opt+space
$BIN settings set excludes "node_modules,Library,.git"
```

Useful flags: `--dim 768|512|256|128`, `--limit N`, `--files N`, `--stop-after N` (index for at most
N seconds, then stop cleanly), `--cpu`.

The index lives at `~/Library/Application Support/FinderLite/index.sqlite3`, the model next to it in
`models/`. Delete that folder and you are back to a clean slate.

## Verification

Every claim above is checkable on your own machine. These are the checks the project ships with.

**1. The embedding pipeline agrees with itself.**

```bash
$BIN selftest
model: EmbeddingGemma 2 | 768d native -> 256d stored | mean pooled, non-causal | batch 8
single vs packed embeddings: max |1 - cosine| = 0.000001  PASS
  score 0.852  The deploy failed because the database migration had not b
  score 0.631  My neighbour's dog barks at the postman every morning at s
  score 0.695  Retry the upload with exponential backoff when the API ret
semantic ranking: PASS
```

It embeds three passages twice, once one at a time and once packed into a single batched encode
call, and requires them to agree to 1e-3. Then it asks "why did the deployment break" and requires
the deployment passage to beat the dog.

**2. Search finds meaning, not keywords.**

```bash
$BIN index ~/.hermes/skills
$BIN search "how do I stop a monitor from alerting unless a value changes"
```

No file in that corpus is called "monitor" or "alerting". The top hit is the skill about silent
cron watchdogs, matched on the idea.

**3. The second run does nothing.**

```bash
$BIN index ~/.hermes/skills      # again
already up to date, nothing changed
```

**4. The model is the model.**

```bash
shasum -a 256 ~/Library/Application\ Support/FinderLite/models/embeddinggemma-2-Q8_0.gguf
# 2188ac1deca4b77dffefd603c2776a9d76d9d74ec01841392982ebb840b09135
```

**5. The app's own state machine, with no window.**

The window is not the interesting part, the decisions behind it are. `smoke` runs the exact
`AppState` the UI uses and prints what the app would do.

```bash
$BIN smoke            # on a working install
phase:     ready
folders:   /Users/shk/.hermes/skills
index:     2,099 files, 12,459 chunks, 256d, 45.5 MB
model:     EmbeddingGemma 2 | 768d native -> 256d stored | mean pooled, non-causal | batch 8
search:    "how do I write a changelog humans will read"
results:   30 in 577 ms
  0.914  SKILL.md
app state machine: PASS
```

Point `FINDERLITE_HOME` at an empty folder and it reports `needsModel`, which is the first-run
screen. Add only the model and it reports `needsFolders`, which is the second one. That is how the
onboarding branches are tested without a GUI session.

**6. Pause actually pauses.**

```bash
$BIN pausetest
corpus: 200 files written, 200 indexable
indexing for 8 seconds, then pressing Pause the way the button does
indexer returned:      yes
reported paused phase: yes
files indexed:         51 of 200

pause stops a running index: PASS
```

This test exists because Pause was broken and the button did not know it. It also checks that the
stopped run leaves nothing behind in the index.

## Design notes, or the traps that cost time

**The encoder asserts on batch size.** `llama.cpp` aborts with
`encoder requires n_ubatch >= n_tokens` if any single call carries more tokens than the ubatch. The
context, batch and ubatch are all sized from `maxTokens x batchSeqs` so this cannot happen. Chunks are
1200 characters, roughly 350 tokens, and the tokenizer shrinks any input that still overflows.

**The output width is not the hidden width.** `llama_model_n_embd` returns 512 for this model, which
is the hidden size. The usable embedding is 768, from `llama_model_n_embd_out`. Reading the wrong one
returns a truncated vector with no error at all. This is the single easiest way to silently degrade
the index.

**This model is not causal.** It is mean pooled and non-causal, so it is an encoder in practice.
`llama_decode` silently routes to `llama_encode` for it, which is why the app calls `llama_decode`
and still gets correct embeddings. The `selftest` command is what proves that.

**Matryoshka truncation is free until it is not.** 768 to 256 dimensions costs almost nothing in
quality and cuts vector storage by 3x. 128 dimensions is a real loss, so it is offered but not the
default.

**llama.cpp logs everything.** It dumps every tensor on load. A log callback drops INFO and DEBUG,
keeps warnings, and filters the one expected warning that fires once per encode call.

**Metal compiles shaders on first use.** The first ever run on a machine spends up to about 80 seconds
compiling the embedded Metal library, then the system caches it and startup is a fraction of a
second. Do not mistake it for a hang.

**Two models cannot share an index.** The dimension is recorded in the database and mixing is
refused, because silently comparing a 256d query against 768d vectors is worse than an error.

**ggml asserts on the way out.** Its Metal device registry is a C++ static, and it requires zero
references when the process tears down. Anything still holding a model at exit aborts with
`ggml_metal_device_free`, which means the app can crash *while quitting*, after all the work is
done. The engine releases the model explicitly before termination, and the CLI does the same before
`exit()`. Nothing to do with `llama_backend_free`, which was the first guess and the wrong one.

**A Pause button that lies.** The cancel flag was set through the same serial queue the indexing run
occupies for its whole duration, so the write queued up behind the very run it was meant to stop.
Indexing carried on to the end while the status line said paused. Anything that has to interrupt
work must not share that work's queue: the flag is now behind a lock, and `pausetest` fails if this
ever regresses. The UI also changed: pressing Pause says "pausing after this file", and "paused"
only appears once the indexer confirms it has stopped and committed.

**Two spellings of the same path.** `FileManager.enumerator` resolves symlinks, so a folder opened
as `/var/...` yields files stored as `/private/var/...`. Removing that folder then matched nothing,
because the prefix comparison never lined up, and the rows stayed in the index forever. Every path
now goes through `FSPath.canonical` on the way in and on the way out.

**Two processes, one SQLite file.** The app in a window and a command in a terminal can open the same
index. SQLite returns `SQLITE_BUSY` immediately when another process holds the write lock, and
without a busy timeout the second process just fails. With a 10 second timeout it waits its turn:
measured on this machine, a `stats` run during an active index waited 21 seconds across two lock
windows and exited 0.

**An estimate beats a progress bar.** The first pass over a large tree is an hour, and an hour of
unknown is indistinguishable from a hang. The app walks the folders, counts what it would index, and
says so before the user commits, using this machine's measured rate from a previous run rather than
a guess. It also refuses to claim more precision than it has: before the first pass it says the rate
is a default.

**A struct named after something SwiftUI already owns.** The settings type was called `Settings`,
which is also a SwiftUI scene. Nothing failed to compile in an obvious way: `state.settings` resolved
to the *type* rather than the property, and the fallout was about forty errors complaining that
Bindings could not be converted to Bool. Renaming it to `AppSettings` fixed all of them at once. If a
dozen unrelated type errors appear in one file, suspect a name collision before suspecting the code.

**Two code paths, one set of rules.** The app honoured the indexing settings and the command line
quietly used the defaults, so `skip hidden files` and the exclude list did nothing from a terminal.
Both now build the same `WalkOptions` from the same settings file. Caught by indexing a fixture with
a hidden file, a `node_modules` file and a 1.3 MB file and counting what landed, under two different
settings.

**`NSApp` is nil outside a GUI process.** The headless smoke test crashed on the line that sets the
activation policy. Anything that touches the application object is now guarded, which is also what
makes the same binary usable as a CLI.

**`attributesOfItem` reports a symlink's own size.** A model symlinked from an external drive read as
a broken download, because the size check compared the length of the link against the expected weight
size. Resolving the path first fixes it, and symlinking a 300 MB model is a reasonable thing to do.

**An array literal that lied only in the release build.** This one is the strangest bug in the
project. `var toTry: [String] = specs; if toTry.isEmpty { toTry = ["a", "b", "c", "d", "e", "f"] }`
produced an array whose `count` was **17** in the optimised build. The first six elements were
correct, so the loop ran off the end into garbage and the release binary segfaulted with no output at
all. The same six strings as a `let` literal were fine, and building the array with `append` calls was
fine. The debug build never reproduced it once.

That is the second release-only miscompilation this project has produced, after the
`llama_batch_get_one` buffer. The rule that follows from it: the release binary runs the whole self
test suite, not just the debug one, and a command that segfaults with no output at all should be
suspected of a corrupted count or a dangling buffer before anything else.

**A crash on a machine you cannot test on.** This build was made and tested on macOS 15.5. It was
reported as crashing on macOS 27.0.1, on an M4: the window appeared, showing the first-run screen,
and then the process died. No crash report the user could find, nothing printed, nothing to go on.
Two major versions is a real gap, and no amount of reading the code closes it, because the code that
dies is the code that talks to the system.

So the app now reports its own death. It keeps a launch log, writes one line per startup step and
closes the file immediately so nothing sits in a buffer waiting to be lost, installs signal handlers
and an uncaught exception handler that append the step and the signal, and shows the previous run's
crash line on the first screen. Verified by making it segfault on purpose: the next run reported
`crash: died during crashtest: about to die on purpose (SIGSEGV)`, which is the same sentence the
first screen will show. The lesson generalises: when you cannot run on the machine that fails, ship
the diagnostic in the artifact rather than asking for a report the user cannot find.

Two details that cost time. A signal handler may not allocate, so the line it writes has to be built
before the crash and copied with `write`, not formatted in place. And a closure that touches anything
outside itself cannot be converted to the C function pointer that `signal` and
`NSSetUncaughtExceptionHandler` want, so both handlers had to be top-level functions.

**What is not indexed, and why.** iCloud placeholders that are not downloaded locally, anything in
`node_modules`, `.git`, build output, `Library`, or a virtualenv, files over 8 MB, and anything that
fails a UTF-8 or NUL byte check. A skipped file is recorded with zero chunks so it is not retried on
every run.

## Scope

Deliberately out of scope: OCR and screenshots, audio and video, images, DOCX, and any form of network
access after the model download. Each of those is a good idea and none of them is needed to answer
"where is the file about the thing I remember". Notarised distribution is out of scope on purpose: a
project you build yourself does not need an installer, and a signing certificate is a gate, not a
feature.

## Where the code lives

Two targets. `FinderLiteCore` is the library and does all the work; `FinderLite` is the app, the views
and the command line. Nothing in the core imports SwiftUI, which is why the whole thing is testable
from a terminal.

```
Sources/FinderLiteCore/            1,640 lines, no UI, no AppKit
  Embedder.swift          260   llama.cpp context, batched encode, pooling, 768 -> 256d
  IndexStore.swift        302   SQLite (WAL, busy timeout), folders / files / chunks, upsert
  Indexer.swift           233   walk, diff against the store, chunk, embed, commit, cancel
  ModelRegistry.swift     166   the three built-in models, prompt formats, pooling, custom GGUF
  TextExtract.swift       186   which files are readable, UTF-8 and NUL checks, skip rules
  ModelDownloader.swift   140   download, size check, SHA-256, symlink-safe state
  Settings.swift          133   AppSettings, one JSON file shared with the CLI
  Search.swift            129   cosine over the packed matrix, filename boost, snippet picking
  Paths.swift              48   Application Support layout, one index file per model
  Format.swift             39   duration formatting, because "1 minutes" is a bug

Sources/FinderLite/                2,690 lines, the app and the CLI
  CLI.swift               665   every command, including the self tests
  AppState.swift          405   the app's state machine, one place settings changes land
  SettingsView.swift      318   the four Settings tabs
  SearchView.swift        304   the search screen, folder menu, estimate banner
  OnboardingView.swift    255   model download and folder picking
  Engine.swift            212   one serial queue owns llama.cpp and SQLite, plus cancel and settings locks
  CrashTrace.swift        187   launch log, signal handlers, the previous run's crash line
  HotKey.swift            168   Carbon RegisterEventHotKey, spec parsing and formatting
  AppMain.swift           156   the scenes: window, menu bar item, Settings
  main.swift               19   one binary, two faces: no arguments is the app, an argument is a command
```

## Fork it and build on it

```bash
git clone https://github.com/harishkotra/finder-lite
cd finder-lite
swift build                    # debug, about a minute
swift build -c release
./build.sh                     # assembles and ad-hoc signs dist/Finder Lite.app
```

`swift build` needs the network once: the prebuilt `llama.xcframework` comes from a pinned release URL
with a checksum in `Package.swift`, so nothing large is committed here.

The binary is both the app and the CLI, which is what makes it workable without a window:

```bash
BIN=$(swift build -c release --show-bin-path)/finder-lite
$BIN selftest                  # the embedding path agrees with itself
$BIN smoke                     # drives the app's own state machine headlessly
$BIN pausetest                 # Pause really stops a run
$BIN crashtest && $BIN trace    # the crash reporter reports a crash
```

Two habits worth keeping. Run the **release** binary, not just the debug one: two bugs in this project
only ever appeared under optimisation. And when you change the embedding path, `selftest` has to still
pass, because it is the only thing standing between you and a silently worse index.

**Features worth building, roughly in order of value:**

1. **Hybrid ranking.** A BM25 or FTS5 pass next to the vectors, so invoice numbers, error codes and
   function names hit exactly as typed. `chunks` already stores the text and there is already a
   `vDSP` scoring loop in `Search.swift` to blend with. This is the highest value change in the list.
2. **Watching the folders (FSEvents).** Today a new file waits for the next Index now. An FSEvents
   listener that debounces and calls `Indexer.plan` would make it feel like a real search tool.
   `Indexer.plan` already computes exactly what changed, so the work is in the event plumbing.
3. **Index compaction.** Deleting files removes their rows but the SQLite file does not shrink. A
   `VACUUM` after a removal, or a periodic rebuild, is a small change in `IndexStore.swift`.
4. **DOCX, RTF and ODT.** All zipped XML, all common, none hard. `TextExtract.swift` is the only file
   that needs to know.
5. **A score floor.** Hide results below a similarity the user chooses, instead of padding the list
   with the least bad matches. `AppSettings` plus one filter in `Search.swift`.
6. **Quick Look from the results list.** `QLPreviewPanel` over the selected hit, in `SearchView.swift`.
7. **Named collections.** Separate indexes for work and personal, with a scope switch. `Paths.swift`
   already parameterises the index file by name, so this is mostly settings and UI.
8. **OCR for screenshots and scanned PDFs.** The one thing that genuinely needs a second model, which
   is why it is last: it changes the download size, which is the whole point of this build.

**Before opening a pull request:** `swift build`, `$BIN selftest`, `$BIN smoke`, `$BIN pausetest`, and
a `$BIN bench` run on your machine with the number in the description. If you add a model, it has to
bring its own prompt format and pooling, and it has to rank correctly in `selftest` before it is
listed. If you add a setting, it goes in `AppSettings` and every entry point reads it from there: the
GUI and the CLI both honour the same file, and a setting that only one of them respects is a bug.

## Troubleshooting

**"model not installed"** Run `finder-lite download-model`, or start the app and accept the download.

**Indexing feels slow on the first pass.** It is the first pass. 10,000 files is about 1.3 hours on
an M2 with 8 GB. Pause it, search what is already there, and let it finish later.

**Nothing is found.** Check `finder-lite stats`. If chunks are 0, the folders you picked hold no
supported text files.

**The app will not open.** It is not signed. Right-click, Open, then Open again, or clear the
quarantine attribute as shown above.

**Search results feel shallow.** Your files are probably fine and your queries are probably
keywords. Try describing the document instead of naming it.

## Licence

MITNC-1.1: MIT-style terms plus a No Capture clause.

Use, copy, modify, merge, publish, distribute and sell this freely, commercial use included.

It is not OSI open source. A lab that trains on public knowledge and then restricts public
research, or VIP-gates frontier models to a hand-picked few, is excluded from the license
until that conduct has been cured publicly for 30 consecutive days.

See [LICENSE](LICENSE) for the full text.
