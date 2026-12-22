<div align="center">
  <img src="docs/images/icon.png" width="112" alt="">
  <h1>Marginalia</h1>
  <p>A personal research library for macOS and iOS.</p>
  <a href="https://github.com/AnugunjNaman/marginalia/releases/download/v1.0/Marginalia-Demo-1080p.mp4"><img src="docs/images/demo.webp" width="720" alt="Demo video"></a>
  <p><a href="https://github.com/AnugunjNaman/marginalia/releases/download/v1.0/Marginalia-Demo-1080p.mp4">Watch with sound</a></p>
</div>

I kinda of wanted an app to do this. I know there are bunch of tools that can do some part of it. There may have been tools I missed too, regardless, I'm a bum who used Notes App and just pasted links whenever I saw something cool to review over weekend. I had an idea of what I wanted to build so here is an attempt using Opus 5.6. It took few hours with little guidance to nudge it. You are free to use it as you see fit as long as we are not breaking any licenses. 

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/library-dark.webp">
  <img src="docs/images/library-light.webp" alt="Marginalia on macOS">
</picture>

## Features

- Save arXiv papers (HTML + PDF), blog posts, and X threads by URL; generates summaries, key ideas, and results with quotes checked against the source.
- Optional research brief and linked local folders (with per-folder AI opt-out) so summaries note relevance to your work.
- Voice-recorded ideas transcribed on-device (or via cloud) and structured into problem, approach, prior work, and experiments.
- Built-in PDF reader with search, table of contents, dark mode, notes, and saved reading position.
- Multi-select BibTeX export.
- Plain Markdown, JSON, and PDF files stored in a `Research` folder in iCloud Drive.

<img src="docs/images/bibtex-light.webp" alt="BibTeX export">

<div align="center"><img src="docs/images/iphone.webp" width="640" alt="Marginalia on iOS"></div>

## Setup

Requires macOS 26+, Xcode 27+, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and an API key for Anthropic, OpenAI, Google Gemini, or OpenCode.

```sh
brew install xcodegen
git clone https://github.com/AnugunjNaman/marginalia.git
cd marginalia
xcodegen generate
open Marginalia.xcodeproj
```

- **macOS:** select `Marginalia-macOS` and run (or build Release and copy to `/Applications`).
- **iOS (26+):** add `Config/Local.xcconfig` with your team and bundle ID (see [`Config/App.xcconfig`](Config/App.xcconfig)), re-run `xcodegen generate`, select `Marginalia-iOS`, and run. Free Apple accounts require re-signing every 7 days.
- **First launch:** pick or create a `Research` folder in iCloud Drive, then add an API key in Settings. Models and prompts are configurable per task.
- Pass `--sample-data` in a Debug run to try the UI without a library or API key.

## Notes & Privacy

- No backend or telemetry. Files stay in iCloud Drive and API keys stay in Keychain.
- On-device speech transcription is the default.
- Saving two posts from the same X thread duplicates the thread; non-arXiv PDFs file under Blogs.

## Development

Six Swift packages plus a thin app target. See [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) and [`docs/DESIGN.md`](docs/DESIGN.md).

```sh
cd Packages/MarginaliaEngine && swift test   # same for the other 5 packages
cd tools/e2e && swift run e2e                # end-to-end pipeline in a temp dir
tools/icon/build.sh                          # regenerate app icon
```

Set `MARGINALIA_LIVE=1` when running `swift test` in `Packages/MarginaliaSources` to hit live URLs.

## License & Credits

[MIT](LICENSE). Uses [GRDB](https://github.com/groue/GRDB.swift), [SwiftSoup](https://github.com/scinfu/SwiftSoup), and [SwiftMath](https://github.com/mgriebling/SwiftMath) (all MIT), with layout/motion tokens adapted from [D3 Motion](https://d3motion.pro).

Screenshots use "QLoRA: Efficient Finetuning of Quantized LLMs" (Dettmers et al., 2023, [arXiv:2305.14314](https://arxiv.org/abs/2305.14314), [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)). Not affiliated with arXiv, X, or Apple.
