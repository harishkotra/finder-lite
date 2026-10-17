# X thread (2 tweets)

Two tweets, nothing else. Each is under 280 characters, counting the link as 23 as X does.

## Tweet 1

Spotlight finds files by name. I wanted to find them by what is inside.

So I built Finder Lite: local semantic search for macOS. A 295 MB model, one SQLite file, no cloud, no account.

13.3 chunks/s on an M2, 10,000 files in about 1.3 hours.

## Tweet 2

EmbeddingGemma 2 (text-only, Q8) through llama.cpp with Metal. 768d truncated to 256d. Cosine over every chunk with vDSP. About 4,300 lines of Swift.

Menu bar item, a global shortcut, three models, and a launch log that reports its own crash.

github.com/harishkotra/finder-lite

## Byline

If there is room, close tweet 2 with it, otherwise reply to the thread with it:

Built By Harish Kotra: harishkotra.me
Checkout my other builds: dailybuild.xyz
