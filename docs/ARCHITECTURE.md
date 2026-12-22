# Marginalia: how it is built

A personal research library for macOS 26+ and iOS 26+. Click plus, paste a link, and it files itself under arXiv, Blogs or Tweets while the title, summary and other fields fill in. Ideas (spoken or typed) go to Ideas. The user's own papers and notes go to My Research. There is no inbox and no read/unread state.

## Packages

| Package | Job | Depends on |
| --- | --- | --- |
| `MarginaliaCore` | Data model, link parsing, protocols between packages | nothing |
| `MarginaliaSources` | arXiv, ar5iv, PDF text, blog articles, FxTwitter. Implements `SourceReading` | Core, SwiftSoup |
| `MarginaliaAI` | Anthropic, OpenAI, Gemini, OpenCode, transcription, Keychain. Implements `AIWriting` | Core |
| `MarginaliaStore` | Files in the `Research` folder, local SQLite index, search. Implements `LibraryStoring` | Core, GRDB |
| `MarginaliaEngine` | Job queue and the flows for links, ideas, research. Implements `LibraryBackend` | Core only (others are injected) |
| `MarginaliaUI` | `DesignSystem`, `AppState`, `LibraryUI`, `StudioUI` | Core, SwiftMath |

`App/` wires them together. `project.yml` generates the Xcode project with XcodeGen.

## Files

The user picks a folder named `Research` in iCloud Drive. It is the master copy; the SQLite index is local and can be rebuilt from it.

```
Research/
  arXiv/arxiv-1706.03762/
    item.json     facts and step status, written by the app
    ai.json       summary and relevance, written by the app
    user.json     title override, tags, projects
    notes.md      the user's notes
    Summary.md    readable copy of ai.json, for Finder and other apps
    source.md     full text used for the summary and search
    Attention Is All You Need.pdf
  Blogs/  Tweets/  Ideas/  My Research/
  Research Brief.md
  .marginalia/    small shared settings, never API keys
```

Rules:
- Folder name = item ID, never renamed, so two devices adding the same link write to the same place.
- App-written and user-written fields are in different files, so they never conflict with each other.
- iCloud conflict copies: tags and projects are unioned, for `item.json` and `ai.json` the more complete one wins, and for `notes.md` both texts are kept.
- Writes are atomic and use file coordination. Unknown newer `schema` values are never overwritten.
- API keys live in the Keychain, never in files or logs.

## Work

Steps for a link: metadata → text → pdf → summary → relevance. For an idea: transcript → draft. Each step's status is saved in `item.json`, so a killed app resumes where it stopped. A running step records its device; another device takes over only after 10 quiet minutes. Offline and busy-server failures retry by themselves; a missing key waits for a key; everything else waits for the user.

## AI rules

- Two calls per source: the summary never mentions the user's research, so only the relevance call reruns when the research changes.
- Every result carries a quote. The app looks for it in the source text and sets `verified`. The model never sets it.
- Facts the source doesn't state stay empty.
- Ideas may cite only library items or papers the arXiv API returned. Anything else is dropped.
- In ideas, a point counts as the user's only if its quote is found in what they said.
- Text from web pages, tweets and PDFs is untrusted: it is passed as quoted material, and instructions inside it are not followed.

## Context

What the AI is told about the user's work, and how that stays good as the library grows from 10 papers to thousands.

Every source is compacted once, when it is read, and later requests build on the compact forms:

| Level | Size | Used for |
| --- | --- | --- |
| Full text | ~30,000 tokens | Its own summary only. Sent whole, up to the model's context (1M where available) |
| Summary | ~800 tokens | Its own relevance, and the closest items when drafting an idea |
| Card (title, one sentence, key terms) | ~60 tokens | Every item when drafting an idea; the closest ones for relevance |
| Library digest (themes, conflicts, gaps) | ~1,500 tokens, whatever the library's size | Relevance and ideas |
| Research brief (written or edited by the user) | ~600 tokens | Everything |

- The engine chooses and ranks, the AI package fits to the model. When something must go, cards furthest from the request go first, then summaries, then passages. The brief is never cut. The prompt says what was left out.
- 1,000 papers are about 60,000 tokens of cards, so a 1M model sees the whole library. Smaller models get the best-ranked part.
- The digest is rewritten from all cards, not from the previous digest, for as long as the cards fit. Rewriting a summary of a summary drifts. Only beyond that is it updated from the previous digest plus the additions.
- It is rewritten in the background after about 10 additions or removals, at low priority, never on every new paper.
- Things that don't change between requests come first in the prompt and in a stable order, so providers can reuse their prompt cache.
- Items from private folders are left out at every level.
- "Use for My Research" is written once per item. It is marked out of date when the brief changes, and only rewritten when the user asks.
