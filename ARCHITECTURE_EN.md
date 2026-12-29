# Architecture

Version 1.4.3. French version: [ARCHITECTURE.md](ARCHITECTURE.md).

The diagrams are SVG files in [`docs/diagrams/en`](docs/diagrams/en), drawn with Archify from the code at commit `a9e1242`. Click one to open it full size.

## Overview

Localia is three pieces of code: a SwiftUI app, a Swift library with no interface (`LocaliaCore`) and a Rust router that runs as a launchd agent. The coding tools only know the router; the router knows the engines.

<a href="docs/diagrams/en/architecture.svg"><img src="docs/diagrams/en/architecture.svg" alt="Localia 1.4.3: overview"></a>

**What the tool sees**

- One model, "localia", on /s/&lt;session>/auto
- Three formats: Anthropic, Responses (Codex), Chat Completions
- Passthrough when the engine speaks the format; translation for MLX and for a stream opened during a load

**Automatic fallback**

- The router picks the active model or an equivalent on another engine
- Engine stopped: it switches to an equivalent whose context is large enough
- Waits up to 90 s while the main model loads, with keepalives

**Not drawn**

- The app installs, starts and loads the engines, and reads usage.sqlite
- It sends the config with a token and reads the route every 10 s
- When stopping, the router gives open requests 15 s before cutting them

## A request, with fallback

Claude Code asks for the model `localia`. Ollama is stopped, so the router sends the same body to the same model on llama.cpp. The router never starts an engine itself.

<a href="docs/diagrams/en/sequence.svg"><img src="docs/diagrams/en/sequence.svg" alt="A Claude Code request with fallback (Ollama stopped → llama.cpp)"></a>

**Nothing changes for the tool**

- Claude Code always talks to the same "localia" model
- The relay puts the real model name on the way in and "localia" back on the way out
- MLX would be translated to Chat Completions instead of a passthrough

**If the decision takes long**

- A main model being loaded can hold the decision for up to 90 s
- Past the keepalive delay, the relay opens the stream and sends pings
- An engine that refuses the connection is marked stopped, then the decision is made again

**What is counted**

- One row per request, written when the stream ends or is cancelled
- routed_to and reason feed the Log's Route column
- The decoding speed feeds the router's "slow" state

## Route state

The router keeps one state for the whole route. The menu-bar pin is drawn from it.

<a href="docs/diagrams/en/lifecycle.svg"><img src="docs/diagrams/en/lifecycle.svg" alt="Route state, as measured by the router"></a>

**How the state is measured**

- Each request makes the choice again and stores it
- The monitor probes the main engine, and the fallback one, every 5 s and after each config
- /localia/health returns the cached state, without probing
- Clearing the active model returns to idle from any state

**Signals beside the state**

- speed: unknown, ok or slow (under 6 tok/s three times in a row, answers of 20 tokens or more)
- engineFailure: a stream died after a 200; cleared at that engine's next success

**What the menu bar shows**

- The app reads the route every 10 s while local mode is on
- Fallback or cut stream: orange badge
- Down, silent router or unavailable service: red badge

## Usage data

Every request leaves one row of measures. The content of the exchanges is stored only when the user turns that option on.

<a href="docs/diagrams/en/dataflow.svg"><img src="docs/diagrams/en/dataflow.svg" alt="Usage data: from the request to the app's pages"></a>

**Reading**

- The app opens the database read-only and reads it again every 5 s
- Usage: 90 days of totals; Log: the 2,000 newest requests
- Sessions: grouped by SQLite over the whole kept log
- The Overview also reads daily

**Exchange content**

- content stays empty unless the recording option is on
- Each body is cut at 2 MiB
- Switching recording off also covers requests in progress

**Retention**

- requests and content: 1 to 90 days, 7 by default
- daily: 365 days; purged at start, then every hour
- "Erase" goes through the router, the only writer

## Database

`~/Library/Application Support/Localia/proxy/usage.sqlite`. The router is the only writer; the app opens it read-only.

<a href="docs/diagrams/en/erd.svg"><img src="docs/diagrams/en/erd.svg" alt="usage.sqlite (router schema v2)"></a>

**Log**

- One requests row per request, kept 1 to 90 days
- content exists only when content recording is on
- The content → requests link is kept by the code: no FOREIGN KEY constraint in SQL

**Totals**

- daily adds up by day, engine, model, tool and folder, kept one year
- `timed_*` counts only measurable answers: the average speed comes from it

**Migration v1 → v2**

- Columns added one by one when missing, then PRAGMA user_version = 2
- routed_to and reason are empty for rows written by 1.3
- The Swift app reads both versions

## Engines

Each engine is a Swift type behind the same `Engine` protocol. When a model is installed on several engines, the order is llama.cpp, MLX, then Ollama.

<a href="docs/diagrams/en/class.svg"><img src="docs/diagrams/en/class.svg" alt="Localia's engines: Swift types"></a>

**Adding an engine**

- The app and the registry only know the Engine protocol
- A new engine is one more type and one more EngineID case

**MLX, a special case**

- The only engine the app restarts when the router reports a dead generation
- It also declares Engine directly; the link goes through FailureRestarting here

**Not shown**

- Selected methods: Engine declares 14, plus 2 properties
- The tool types (Claude Code, Codex, OpenCode, Pi) follow the same principle with CodingTool

## Repository

The main folders and files.

<a href="docs/diagrams/en/tree.svg"><img src="docs/diagrams/en/tree.svg" alt="The Localia repository" width="560"></a>

**Three blocks of code**

- Swift app, LocaliaCore Swift library, Rust router
- The Rust binary is copied into the app as LocaliaProxyService

**Selection**

- Other LocaliaCore folders: Download, Hardware, Health, Launch, Models, Proxy, Settings, Support
- Not shown: tests, Design, resources and secondary Rust files

## Release

`Scripts/release.sh` stops at the first failed check. It never tags, pushes or publishes.

<a href="docs/diagrams/en/workflow.svg"><img src="docs/diagrams/en/workflow.svg" alt="Releasing Localia: release.sh, then the manual step"></a>

**What blocks**

- A distributable release starts from main, with an explicit BUILD_NUMBER
- Apple credentials refused: stops before building
- Only "Accepted" on this very DMG unlocks the rest

**Signing order**

- From the innermost out: llmfit, router, Sparkle, then app
- The router keeps the LocaliaProxyService identifier from one release to the next

**After the script**

- The appcast is written to release/ when SPARKLE_ACCOUNT is set
- Tag, GitHub release and the repository's appcast stay a separate step

## Two tools on one engine

Measured on 23 November 2026: OpenCode and Claude Code on llama.cpp at the same time.

<a href="docs/diagrams/en/waterfall.svg"><img src="docs/diagrams/en/waterfall.svg" alt="Two tools at once on llama.cpp (23 November 2026)"></a>

**What the measurement shows**

- Claude Code, request 1: 144.6 s while the OpenCode requests were open
- Request 2, slightly shorter, once OpenCode was done: 10.5 s
- Waiting for the shared engine is the likely explanation, not a measurement

**Where the durations come from**

- requests table of the local log; model Qwen3.5-4B Q4_K_M
- The two "session" rows are computed envelopes
- The app version is not recorded in the database

## Releases

From the first release to 1.4.3.

<a href="docs/diagrams/en/timeline.svg"><img src="docs/diagrams/en/timeline.svg" alt="Localia: from 1.0.0 to 1.4.3, 10 November to 22 December 2026"></a>

**Where the dates come from**

- Releases: Git tag date; merges: commit date on main
- The appcast date differs by a few minutes to a little over a day

**Pace**

- Eleven releases from 10 November to 22 December 2026
- 1.4.0 brings together three pieces of work merged from 17 to 20 November

## Security

- The router listens on `127.0.0.1` only, and refuses any request that carries an `Origin` header or whose `Host` is not local.
- Its admin calls (config, erase) need a token.
- Engine downloads are checked against a SHA-256 before they are installed.
- The app and the router are signed with a Developer ID and notarized by Apple.
