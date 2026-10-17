# I built the smallest version of local semantic search for macOS

Spotlight matches names and indexed words. That works until the thing you remember is an idea and
not a filename. "the clause about pets", "the retry logic we wrote for 429s", "where we decided
against the annual plan". You know the file exists. You cannot name it.

A local embedding model solves that, and in October 2026 Google made it easy: EmbeddingGemma 2 is
Apache 2.0, 740M parameters in full, and small enough to run on a laptop. The obvious build is the
full multimodal one. I went the other way and built the smallest useful version: text, Markdown, code
and PDF text, a 295 MB download, one SQLite file, and about 2,150 lines of Swift.

It is called Finder Lite. Everything below is measured on an M2 mini with 8 GB of RAM, and every
number is reproducible with a command in the repo.

## The choice that defines the project

EmbeddingGemma 2 loads in pieces: a 270M text backbone, a 170M vision encoder, a 300M audio encoder.
Full multimodal is 740M and, quantised, an 865 MB download. Text only is 270M and 295 MB in Q8.

That is a 2.9x difference in the only number a user sees before they have tried your app. On an 8 GB
Mac it is also the difference between comfortable and tight. And the honest reading of the feature is
that most of what people search for in their own files is text: notes, documents, source code, PDFs.

So: text only, and say so on the first screen instead of burying it in a README.

## The stack, and why it is boring

- **Swift**, SwiftUI, one SwiftPM package. No Xcode project, no dependencies to resolve by hand.
- **llama.cpp**, linked as the official prebuilt Apple `xcframework` from a pinned release with a
  checksum. `swift build` downloads it once. Metal is already enabled in that build.
- **SQLite** for everything: folders, file state for incremental runs, chunk text, vectors.
- **Accelerate** for the query: brute-force cosine over every stored chunk.

No vector database. No second service. No Python. At 256 dimensions a chunk's vector is 1 KB, so
100,000 chunks is 100 MB of floats and a `vDSP_dotpr` loop answers a query in a few tens of
milliseconds. An approximate index would be faster and much more code, and this is the version I
wanted to be able to read end to end.

## The numbers

```
$ finder-lite bench ~/.hermes/skills --files 100
model: EmbeddingGemma 2 | 768d native -> 256d stored | mean pooled, non-causal | batch 8
files: 100, chunks: 627
embedding: 13.3 chunks/s, 2.12 files/s
projection: 1,000 files ~= 8m, 10,000 files ~= 1.3h
```

The same model served by `llama-server` on the same machine measured 9.8 chunks/s. The app is faster
than its own server path because it packs 8 sequences into a single encode call instead of letting
the server schedule them.

The uncomfortable number is the first pass. 10,000 files is about 1.3 hours. That is not a bug to
fix, it is the cost of reading and embedding every file once, and it shaped the UI more than anything
else: the app walks your folders and tells you what you are in for before you commit ("about 12,430
files, roughly 1h 40m on this Mac"), using the rate it measured on a previous run rather than a
guess. Indexing runs on a background queue, it can be paused and resumed, and search works against
whatever is already indexed. A first run that blocks the app for an hour is a first run nobody
completes.

## Nine traps, all of them real

**1. The encoder asserts on batch size.** My first benchmark run died with
`GGML_ASSERT(cparams.n_ubatch >= n_tokens && "encoder requires n_ubatch >= n_tokens")`. For this
model any single call must fit inside the ubatch. The context, batch and ubatch are now all sized
from `maxTokens x batchSeqs`, and the tokenizer shrinks any input that still overflows.

**2. The output width is not the hidden width.** `llama_model_n_embd` returns 512. The usable
embedding is 768, from `llama_model_n_embd_out`. Read the wrong one and you get a truncated vector
with no error, no warning and a slightly worse index. I only caught it because the model loader logs
`n_embd = 512` and `n_embd_out = 768` next to each other. This is the quietest way to ruin a
retrieval system.

**3. The model is not causal.** It is mean pooled and non-causal, so it behaves like an encoder.
`llama_decode` silently routes to `llama_encode` for it, which means the naive code is accidentally
correct. That is worse than being wrong, because you cannot tell whether it is working. The
`selftest` command exists to answer that: it embeds the same passages two different ways and
requires them to agree to 1e-3.

**4. Matryoshka truncation is free until it is not.** 768 to 256 dimensions costs almost nothing and
cuts storage 3x. 128 dimensions is a real quality loss, especially for anything multimodal. 256 is
the default here and 128 is available but not recommended.

**5. llama.cpp logs everything.** It dumps every tensor on load, thousands of lines. A log callback
drops INFO and DEBUG, keeps warnings, and filters the one expected warning that fires once per encode
call. Without it, both the CLI and the app console are unreadable.

**6. Metal compiles shaders on first use.** The first ever run on a machine spent about 80 seconds
compiling the embedded Metal library. The second run took 0.32 seconds because the system cached it.
If you ship a Metal app and your first launch looks like a hang, this is why.

**7. ggml asserts on the way out.** The Metal device registry is a C++ static and it requires zero
references when the process tears down. Anything still holding a model at exit aborts in
`ggml_metal_device_free`, so the app can crash while quitting, long after the work is done. My first
guess was `llama_backend_free` and that was wrong: the fix is to release the model before
termination. I only found it because I wrote a headless mode that drives the app's own state machine
and returns an exit code.

**8. A Pause button that lied.** This one came back from a real user, which is the best kind of bug
report. Pressing Pause did nothing: indexing ran to completion while the status line said paused. The
cause is a one liner with teeth. The cancel flag was set through the same serial queue that the
indexing run occupies for its entire duration, so the write queued up behind the very work it was
supposed to interrupt. It landed the moment indexing finished, which is the one moment it is
useless. Anything that has to interrupt work must not share that work's queue. The flag now lives
behind a lock, and `pausetest` fails the build if it ever regresses. The UI changed too: Pause now
says "pausing after this file" and only claims "paused" once the indexer confirms it stopped and
committed.

**9. Two spellings of the same path.** `FileManager.enumerator` resolves symlinks, so a folder opened
as `/var/...` produces files stored as `/private/var/...`. Removing that folder then matched nothing,
because the prefix comparison never lined up, and its rows stayed in the index forever. Found by
checking the row count before and after a test that removes a folder. Every path now goes through
one canonical helper on the way in and on the way out.

## What is in the index

```
folders (id, path)
files   (id, path, mtime, size, chunks, indexed_at)
chunks  (id, file_id, ord, offset, text, vec)
```

`files.mtime` and `files.size` are the whole incremental story: unchanged files are skipped, changed
files are re-embedded, deleted files lose their chunks. On a large corpus the second run takes
seconds. The chunk text is stored next to the vector, which is what lets a result show the matching
passage instantly and opens the door to hybrid keyword ranking later.

## How I know it works

Three checks ship with the repo, and none of them need the network.

```bash
$BIN selftest    # the pipeline agrees with itself, and ranks meaning over keywords
$BIN smoke       # the app's own state machine, including which screen it would show
$BIN bench ~/Documents   # what this machine actually does
$BIN index <folder> && $BIN search "<a sentence you could never use as a filename>"
```

The third one is the only test that matters to a user. Search for a sentence that shares no words
with any filename in your corpus, and see whether the right file comes back. If it does, the whole
chain worked.

## What I would do next

Hybrid ranking (a BM25 pass beside the vectors, so invoice numbers match exactly), an FSEvents
watcher so new files appear without pressing Index now, and DOCX support, because both are zipped XML
and both are common. A global hotkey is about forty lines and needs no extra permission.

What I would not add is the multimodal encoders. That is a different app, and it already exists.

MIT licensed. Build it yourself:

```bash
git clone https://github.com/harishkotra/finder-lite
cd finder-lite && ./build.sh
```

[**Built By Harish Kotra**](https://harishkotra.me)

[Checkout my other builds](https://dailybuild.xyz)
