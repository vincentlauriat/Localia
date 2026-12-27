# Contributing

Issues in French or English are welcome. This repository is public: never post folder paths, prompts, answers, code from your projects, keys or tokens, and do not attach `usage.sqlite`.

## How work is tracked

- **Issues** hold the work; an `epic` issue lists the steps of a larger theme.
- **Milestones** follow the themes of the [roadmap](ROADMAP.md).
- **Labels** give the area (`app`, `routeur`, `core`, `ci`) and the priority (`P0` to `P2`).

## Making a change

1. Branch from `main` (`feat/…`, `fix/…`, `chore/…`). Nothing is pushed directly to `main`.
2. Build and test: see [Build from source](README.md#build-from-source).
3. Use [Conventional Commits](https://www.conventionalcommits.org), in English.
4. Open a pull request with `Closes #<issue>`: merging it closes the issue.
5. CI must be green. Pull requests are squash-merged.

CI runs the LocaliaCore tests, the router tests, and the app build and tests. A pull request from a fork runs on GitHub's Macs, after the maintainer's approval; the maintainer's own branches run on a private Mac, which refuses everything else (`Scripts/ci/runner-guard.sh`). Tests that need a real engine or model are skipped there: run them locally. Signing, notarization and releases run locally, never in CI.
