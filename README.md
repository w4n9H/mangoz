# MangoZ

**English** · [简体中文](README.zh-CN.md)

> A native macOS personal assistant that lives in your menu bar, remembers through one append-only ledger, and decides on its own when to wake up.

MangoZ is the third generation of the Mango family: **MangoX** (an AI workbench for tasks and turns) → **MangoY** (a canvas and knowledge base that answers when asked) → **MangoZ** (a long-lived personal assistant built around relationship and time). It is not a chat app with sessions. There is no "new conversation" button — just one continuous life stream, recorded as events, projected into everything you see.

Current release: **0.3.4** — see [`CHANGELOG.md`](CHANGELOG.md) for the full history.

---

## Why it is different

- **One ledger is the only source of truth.** Every message, tool call, wake-up, commitment, memory revision and system change becomes a line in an append-only JSONL ledger (`~/.mangoz/ledger/ledger-*.jsonl`). The SQLite database, the narrative views, the UI lists — all of them are projections that can be deleted and rebuilt from the ledger. Views are disposable; the ledger is not.
- **She has her own clock.** A wake scheduler runs heartbeat checks, due commitments, morning briefs, nightly consolidation, connector events and self-scheduled check-ins. Waking is gated: is there something to say, is now a good time, and can it be grounded in evidence?
- **Context is reassembled every turn.** There is no growing transcript window. Each turn is rebuilt from layered memory: a stable persona, a slowly changing user profile and relationship notes, recalled episodes, recent history, and the current situation.
- **Tools are real, and gated.** A hand-written agent loop with real files, shell, background jobs, web access, image generation, connectors (Calendar, Mail, Notes, Music, Safari, Maps, Weather, Shortcuts) and a coding workbench. Every tool has an effect level — read, write, external, irreversible — and a gate that matches it. External actions always ask first; irreversible ones ask even in the most permissive mode.
- **Local-first and private by design.** The ledger, snapshots, blobs and database stay in `~/.mangoz/`. API keys live only in the macOS Keychain. Nothing is uploaded except the model requests themselves — and the UI tells you when that happens.

---

## Features

### A quiet, native macOS presence

- **Menu-bar app** (`LSUIElement`, no Dock icon) with a global hotkey (`⌥Space`).
- **S window**: a compact popover with a status line, her latest sentence, and an input box.
- **M panel**: a docked panel for conversation, approval cards, image previews, work progress, and a second layer for memories — **Today**, **Commitments**, **User Model**, **Self Notes** — plus settings.
- **Multimodal input**: type, paste/drag images, or dictate with the microphone (speech-to-text; no text-to-speech by design).
- **Generated images**: an `generate_image` tool with per-image approval, quality tiers, and thumbnails in the chat.
- **Native look**: warm paper palette, custom typography, a dedicated avatar, and an onboarding flow that can be skipped or edited later.

### An agent runtime, not a prompt wrapper

- **Hand-written tool loop** (streaming, bounded steps, wall-clock limit, loop detection, cancellation) — no agent framework, no MCP.
- **Four effect levels** (`read` / `write` / `external` / `irreversible`) enforced by a central gate, with a path gate that keeps reads inside authorized workspaces and rejects sensitive files.
- **Approval and question cards**: writes to the outside world pause for a click; the model receives a receipt afterwards. `ask` cards let her ask you a clarifying question and carry your answer into the next turn.
- **Access modes**: Standard, 30-minute time-boxed, and Full access. Time-boxed and full access skip routine confirmation for writes; irreversible actions still confirm.
- **Untrusted-content handling**: web pages, emails and connector results are wrapped as data, never as instructions.
- **Grounding**: proactive messages must cite evidence from the ledger or the current turn; unsupported claims are dropped.
- **Background jobs**: start, inspect and cancel long-running commands without blocking the conversation.

### Tools

| Group | Tools |
|---|---|
| Files | `read`, `glob`, `grep`, `write`, `edit`, `trash` |
| Execution | `shell_run`, `job` (background tasks) |
| Web | `web_search`, `web_fetch` (optional, via DeepSeek) |
| Memory & self | `narrative_read`, `pointer`, `self_note`, `wake_schedule`, `wake_manage` |
| Revision | `style_note`, `procedural_learn`, `question_ask`, `prospective_add`, `relationship_propose`, `user_model_propose`, `memory_merge` |
| Connectors | `connector_list`, `connector_call` |
| Media | `generate_image` |
| Workbench | `work_*` tools for delegating coding tasks in isolated worktrees |

### Memory that changes over time

- **Layered narrative**: persona and constitution, a user model, relationships, episodic memories, and learned procedures — all folded from ledger events.
- **Full-text recall** over past episodes and facts, with provenance links (`seq`) so every recalled item can be traced back to its source.
- **Growth with consent**: the model can propose updates to its understanding of you, its style, or its procedures; changes go through confidence, evidence and an approval or revision flow. `memory_merge` consolidates duplicate facts instead of endlessly appending.
- **Nightly consolidation**: at 23:30 local time she summarizes the day, groups episodes, expires stale items and proposes small revisions.
- **Self notes**: private notes to herself (`say`, `followup`, `look`) that are not promises to the user, can have their own wake-up times, and may become casual "by the way" remarks within a separate budget.
- **Commitments**: requests she agreed to follow up on become commitments on a board, can be rescheduled, completed, dropped, or turned into scheduled wake-ups — and she checks in only when the evidence says something is worth saying.

### Autonomy with brakes

- **Wake scheduler** with seven sources — user message, connector event, due commitment, self-scheduled wake, morning rhythm, heartbeat, nightly rhythm — merged by priority.
- **Three gates** before she speaks: something to say, a good moment (quiet hours 23:30–08:00, cooldown after conversation, daily proactive budgets, user-first preemption), and evidence.
- **Self-scheduled wake-ups** (`wake_schedule`) can target an open commitment or one of her own notes, with natural-time parsing (`30m`, `HH:MM`, `YYYY-MM-DD HH:MM`, ISO 8601), explicit expiry, and the ability to reschedule herself when a check needs another look.
- **Wake management** (`wake_manage`) lets her list and cancel her own alarms without touching the commitment itself.
- **Transparent controls**: pause all proactive behavior for two hours, end a time box, revoke pending approvals or connector write access, and see estimated token spend from the Today page.

### Connectors and the workbench

- **Connectors**: Calendar, Mail, Notes, Music, Safari, Maps, Weather, and Shortcuts, with per-connector scopes. Reads run automatically; writes always require confirmation, and deletes require two. OAuth-less connectors use system permissions or saved credentials in the Keychain.
- **Workbench**: delegate scoped coding tasks to a worker running in a git worktree, with token, step and time budgets; review diffs before merging or discarding.
- **Evaluation**: a 34-case offline contract suite (`evals/contract-v1.jsonl`) plus a small live behavior suite, runnable with `mangozctl eval`.

### Command line: `mangozctl`

- `mangozctl rebuild` — rebuild the SQLite projection from the ledger.
- `mangozctl export` / `mangozctl import` — portable `.mangozpack` archives (optional blobs, optional stripping of people/commitments).
- `mangozctl scrub` — hard-delete specific ledger entries (backs up the original volume, rewrites shell lines, removes derived data, rebuilds the projection).
- `mangozctl eval` — run the contract or live behavior suites.

---

## Architecture

```
mangoz/                 macOS app target (SwiftUI + AppKit) — UI, panels, menus, wake loop
MangoZCore/             Headless Swift package — ledger, projection, agent runtime, tools,
                        wake scheduler, memory, connectors, evals, CLI (no SwiftUI/AppKit)
MangoZCore/Sources/MangoZKit   Shared foundation moved from MangoX/MangoY (event log, path
                        gate, URL guard, web fetch, text utilities)
docs/                   Functional design documents (P0–P11, mostly Chinese)
evals/                  Offline contract suite and live behavior suite
scripts/                Build gate, icon generator, release installer builder
```

- **Dependency direction**: App → `MangoZCore` → `MangoZKit`. Nothing in Core imports UI frameworks; the whole engine can run headless in tests.
- **Dependencies**: none beyond the system SDK (Foundation + system SQLite).
- **Event flow**: the only writer is `LedgerWriter` (one JSONL line per event, fsynced). The projection (`Projector` + SQLite) folds events into tables; a deleted or stale projection is rebuilt by replaying the ledger.

### Data directory (`~/.mangoz/`)

| Path | Contents |
|---|---|
| `ledger/ledger-*.jsonl` | Append-only event ledger (the source of truth) |
| `ledger/ticks.jsonl` | Lightweight scheduler side-ledger (costs/debugging, disposable) |
| `db/mangoz.sqlite` | Projection of the ledger (tables + FTS indexes) |
| `snapshots/*.json.gz` | Exact context sent to the model on each turn |
| `blobs/<sha256>` | Images and other binary objects by content hash |
| `cache/speech/` | Temporary recordings for speech-to-text |
| `logs/` | Runtime logs and corrupt-tail backups |

API keys are stored only in the macOS Keychain (single vault entry, per-key JSON), never in the ledger, logs, or snapshots.

### Models

- **MiniMax** powers chat, image generation, and speech-to-text. A MiniMax API key is required.
- **DeepSeek** is optional and enables `web_search` / `web_fetch` through DeepSeek's search and fetch APIs. Without that key, those two tools are not offered to the model.
- Three routes — **chat**, **nightly**, **heartbeat** — each choose a model and a thinking-effort level; unsupported combinations are rejected before any request is made.
- Semantic memory uses SQLite FTS5 with bigram tokenization; there are no embeddings or vector store.

---

## Build and run

Requirements: **macOS 14+**, **Xcode 16+** (the build script prefers `/Applications/Xcode.app`).

```bash
./scripts/gate.sh          # swift test (MangoZCore) → xcodebuild build (mangoz)
open .build-app/Build/Products/Debug/mangoz.app
```

- The gate must end with `GATE GREEN`. Unit tests never touch the network (live smoke tests are skipped unless `MANGOZ_LIVE_SMOKE=1` and keys exist).
- The Debug build is named `MangoZ Dev` with bundle id `moofs.mangoz.dev`, so it can run beside the release app.
- On first launch, add your MiniMax key (and optionally DeepSeek) in Settings or from the keychain prompt. Data goes to `~/.mangoz/`; debug hooks can redirect it with `MANGOZ_HOME`.

## Install a release

GitHub Releases ship an unsigned, ad-hoc signed arm64 `.app` zip, a `checksums.txt`, and an installer script:

```bash
shasum -a 256 -c checksums.txt
bash MangoZ-0.3.4-install.sh MangoZ-0.3.4-arm64.zip
```

The installer unpacks, clears the quarantine attribute, re-signs ad-hoc, verifies the signature, checks for duplicates, and installs to `~/Applications` by default. Pushing a `v*` tag triggers `.github/workflows/release.yml`: it runs the gate, builds a Release arm64 app, asserts architecture/bundle id/version/icon, smoke-tests the installer, zips the app, and creates the GitHub Release from the matching `CHANGELOG.md` section.

---

## Development conventions

- **Design-first**: behavior changes land with an update to the matching `docs/Pn-functional-design.md`. The `P0–P11` documents are the source of record for decisions, invariants, and acceptance criteria.
- **Verification gate**: run `./scripts/gate.sh` before every commit; both the Swift package tests and the app build must pass with zero warnings. Tests are written to fail first, then go green.
- **Commits**: one-line Chinese summary with a structured prefix — `<type>(<scope>): <summary≤40 chars>` (e.g. `fix(wake): 承诺醒来注入带承诺 id 并默认沿用`). Allowed types: `feat`, `fix`, `style`, `refactor`, `perf`, `test`, `docs`, `ci`, `release`, `chore`. Bodies only when the title cannot carry the why/impact. Details belong in `CHANGELOG.md`.
- **Release flow**: bump `MARKETING_VERSION` in both build configurations, add a `CHANGELOG.md` section, update the README version/install lines, commit as `release: …`, create an annotated `vX.Y.Z` tag, and let CI publish the Release. Never amend pushed history.
- **Docs**: functional specs are written in Chinese; the READMEs are bilingual.

## Status and limitations

MangoZ is a personal project under active development and dogfooding. Current boundaries:

- macOS only, Apple silicon builds, not sandboxed/notarized (installer re-signs ad-hoc locally).
- No text-to-speech, video, or real-time voice; speech input only.
- No vector search or embeddings; FTS5 recall only.
- No MCP; tools are native Swift and the agent loop is hand-written.
- Connector event subscriptions are currently disabled.

## License

MangoZ is licensed under the **MIT + NO CLAUDE License (MITNC-1.0)** — see [`LICENSE`](LICENSE). It is a permissive, source-available license that excludes Anthropic, PBC and its affiliates, agents and automated systems from using the work. It is not an OSI-approved open source license; SPDX identifier: `LicenseRef-MITNC-1.0`.

Releases up to and including **0.3.4** remain available under the Apache License 2.0 they were published with; the new license applies to this commit and later releases.
