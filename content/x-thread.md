# X thread (2 tweets)

## Tweet 1

Spotlight finds files by name. I wanted to find them by what is inside.

So I built Finder Lite: local semantic search for macOS. A 295 MB model, one SQLite file, no cloud, no account.

13.3 chunks/s on an M2, 10,000 files indexed in about 1.3 hours.

## Tweet 2

EmbeddingGemma 2 (text-only, Q8) through llama.cpp with Metal. 768d vectors truncated to 256d. Cosine over every chunk with vDSP. About 2,150 lines of Swift.

./build.sh and you have the app.

github.com/harishkotra/finder-lite
