# multi-review

[![CI](https://github.com/Hyeonu-Cha/multi-review/actions/workflows/ci.yml/badge.svg)](https://github.com/Hyeonu-Cha/multi-review/actions/workflows/ci.yml) [![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE) [![version](https://img.shields.io/badge/dynamic/json?url=https%3A%2F%2Fraw.githubusercontent.com%2FHyeonu-Cha%2Fmulti-review%2Fmain%2F.claude-plugin%2Fplugin.json&query=%24.version&label=version&color=blue)](.claude-plugin/plugin.json)

Multi-CLI code review. multi-review fans a PR diff out to several AI-CLI reviewers (Antigravity/`agy`, Codex, Copilot, Cursor) running **headlessly in parallel**, then **reconciles** their findings into one de-duplicated, severity-ranked review. Claude reviews through the `/multi-review` skill, in-session.

Goal: a self-hosted replacement for Copilot review that cross-checks multiple models.

- **Several models, one review.** Each finding is checked against the code by a judge pass; duplicates are merged and the rest ranked by severity.
- **Headless.** Reviewers run as background jobs, with no GUI. Watch them live in WezTerm or tmux panes if you like (`--backend wezterm`).
- **Safe to post.** Inline comments are pinned to the reviewed commit, never duplicated on re-runs, capped, and non-blocking by default.

## Install

As a Claude Code plugin (recommended, gives you the `/multi-review` skill). The repo is its own plugin marketplace:

```
/plugin marketplace add Hyeonu-Cha/multi-review
/plugin install multi-review@multi-review
```

You also need the reviewer CLIs you want (`agy`, `codex`, `copilot`, `cursor`) on your `PATH`, **each logged in**, plus `jq` and Git Bash on Windows. See [Requirements](#requirements).

Installing the plugin sets `$CLAUDE_PLUGIN_ROOT`, which the skill uses to find `bin/`, `config/` and `prompts/`, so no alias or `MULTI_REVIEW_ROOT` is needed.

<details>
<summary>As a standalone CLI (terminal or CI), and setup on a new Windows PC</summary>

For the headless terminal or CI path, `git clone` the repo and run `bin/multi-review` directly. The engine needs only **bash ≥ 4, `jq` and `git`**, so it also runs on Linux, WSL and any macOS with a modern bash; `gh` is needed only to review or post to GitHub PRs.

The repo is portable: `git clone` brings everything except the host tools and your CLI logins. Logins are per machine **by design** (subscriptions and OAuth tokens don't and shouldn't travel between PCs), so expect to install and sign in once per machine.

1. Install **Git for Windows** and **`jq`** (see [Requirements](#requirements)).
2. Install the reviewer CLIs you want (`agy`, `codex`, `copilot`, `cursor`, …) and **log into each**. Claude is used through the `/multi-review` skill in Claude Code, not installed separately.
3. Clone the repo:
   ```
   git clone https://github.com/Hyeonu-Cha/multi-review.git
   ```
4. `cd` into the repo (or any repo you want reviewed) and run `multi-review`. Reviewers run headless. Add `--backend wezterm`, from inside a WezTerm window, only if you want to watch them live.

**Verify prerequisites.** There is no bundled doctor command yet; check by hand in Git Bash: `bash --version`, `jq --version`, and that each enabled reviewer CLI runs (`claude --version`, `agy --version`, …). The engine also preflights this: an enabled reviewer whose CLI isn't on `PATH` is skipped with a `› skipping reviewers not on PATH: …` notice instead of failing silently mid-run.

</details>

## Usage

In Claude Code:

```
/multi-review 42        # reviews PR #42 with agy + codex + copilot + cursor + in-session Claude
```

From a terminal or CI (external reviewers only):

```bash
bin/multi-review 42                 # review GitHub PR #42
bin/multi-review --diff my.patch    # review a saved diff
bin/multi-review --base origin/main # review current branch vs base (default)

bin/multi-review 42 --reviewers agy,codex     # override reviewer set
bin/multi-review 42 --reconciler codex        # use codex to reconcile instead of claude -p
bin/multi-review 42 --post                    # post combined review to the PR
bin/multi-review 42 --post --max-comments 10  # cap inline comments (default 20)
bin/multi-review 42 --post --block            # let REQUEST_CHANGES actually block the PR
bin/multi-review 42 --timeout 1200            # optional: give up after 20 min (default: wait for all)
```

The review is printed and saved to `out/<timestamp>/review.json` (a GitHub reviews-API payload). `--post` sends it to the PR as **inline comments**, one per finding on its line, through `gh api repos/{owner}/{repo}/pulls/{number}/reviews`.

<details>
<summary>Posting safeguards</summary>

- **Pinned to the reviewed head.** The payload carries `commit_id`: the PR head SHA captured *before* the diff is fetched (and checked against the fetched PR ref), so a push during the (long) review run can't shift comments onto the wrong lines.
- **No duplicate comments on re-runs.** Each posted comment carries a hidden `multi-review:fp:<hash>` marker (path + line + the comment's first line, which carries severity and title, so two distinct findings on the same line stay distinct). A later run on the same PR fetches existing comments and skips findings already posted.
- **Comment cap.** At most `--max-comments` (default 20) inline comments, ranked most important first by the reconciler; the rest are noted in the review body. The cap is applied *after* already-posted and unpostable comments are removed, so a re-run surfaces the findings a previous run's cap cut instead of reporting "nothing new".
- **Non-blocking by default.** A `REQUEST_CHANGES` verdict is downgraded to `COMMENT` unless you pass `--block`: an unverified model finding shouldn't gate merges.

</details>

## How it works

```
/multi-review <PR#>  [or --base <ref> / --diff <file>]
   │  get diff  →  build criteria+schema file
   ├─ bg job: agy --print '<instruction>'      ──▶ agy.json     ┐
   ├─ bg job: codex exec '<instruction>'       ──▶ codex.json   ├─ JSON findings
   ├─ bg job: copilot -p '<instruction>'       ──▶ copilot.json │
   ├─ bg job: cursor-agent -p '<instruction>'  ──▶ cursor.json  ┘
   ├─ [session Claude reviews (step 4)]
   └─ [session Claude reconciles (step 5)] → unified review → optional inline post
```

From a terminal or CI there is no session Claude, so the last two steps are replaced by `reconciler.cmd` (`claude -p` by default) writing `review.json`.

Each reviewer runs a **one-shot non-interactive command** with its own native code-review skill and tools, and **writes its JSON findings to a file**. The engine grounds every finding in the diff, then a judge pass verifies each one against the code, drops what it can't confirm, merges duplicates and ranks by severity. Reviewers are candidate generators, so agreement means "more candidates to check", not proof.

<details>
<summary>Inside a run: capture, salvage, grounding, the static reviewer</summary>

The shared instruction tells each agent to **write its JSON findings to a file** with its own file-write tool. The engine reads that file, **not stdout**. This matters: some CLIs (e.g. `agy`/Antigravity) render only to a TTY and emit nothing to a pipe, but still do file and tool work fine headless, so capturing through the written file works without any terminal. Output that arrives wrapped in markdown fences or prose is **salvaged** (the outermost JSON object is extracted; the original is kept at `<name>.json.raw`) instead of dropping the reviewer, and individual findings missing a typed `file`/`line`/`severity` are dropped, so downstream stages can trust every field.

Before the judge sees anything, the engine **grounds every finding in the diff**:

- Paths are canonicalised to the changed file.
- Findings on the related (unchanged) context files are dropped.
- A finding whose quoted `evidence` line does not sit at its `line` is **relocated** to the diff line whose content matches. Reviewers count positions in the diff text instead of file lines; a real bug with the wrong number used to be lost to a 422.
- Each finding is stamped `on_diff` / `introduced` from the hunk headers, so "pre-existing" is a fact the judge reads, not a call it makes.

A deterministic **`static` reviewer** (regex over added lines for merge-conflict markers, credential formats and debugger statements) joins the fan-out whenever it finds something. `"static": {"enabled": false}` in the config turns it off.

</details>

<details>
<summary>What every reviewer is given</summary>

- The diff.
- The **change intent**: PR title and description in PR mode, commit subjects in branch mode, so reviewers can flag "code does X, description says Y".
- The full post-change content of every changed file, snapshotted from the **PR head commit** (PR mode) or **`HEAD`** (branch mode), never from whatever the working tree holds, so reviewers are never handed stale files labelled "post-change".
- A **budgeted set of related unchanged files**: same-folder siblings, where guard and validation conventions live, plus files the changed files import. Isolated reviewers can then catch a handler that skips a guard its siblings apply, or a reference that doesn't bind, classes invisible from the diff alone. Budget: `RELATED_TOTAL_CAP` total lines (default 10000; `0` disables), smallest files first. Related files are context only; findings still land on diff lines.

</details>

<details>
<summary>Who reviews and who reconciles</summary>

Two paths, and no `-p` in the skill:

- **`/multi-review` skill (Claude session).** The engine runs with `--no-reconcile`. In-session Claude does both: reviews (step 4, an independent pass) and reconciles (step 5, merging findings). **No `claude -p` is spawned: one Claude, one quota.** That's why `claude` is disabled as a headless reviewer: the session covers it. The in-session pass also has **repo access** the isolated reviewers don't, so it chases the cross-file classes they are structurally blind to: a guard preamble enforced by *unchanged* sibling handlers, a registration↔consumer mismatch where only one side is in the diff, symbol references that don't bind, tests that codify a known bug.
- **`multi-review` from a terminal or CI (no session).** There is no in-session Claude, so `reconciler.cmd` runs headless (`claude -p` by default). To avoid it, use `--reconciler codex`.

**If you use the `/multi-review` skill, you never see `-p`.**

</details>

## Security

> [!WARNING]
> The diff you review is **untrusted input**, especially for external or contributor PRs. Reviewers run with permissions bypassed (`--dangerously-skip-permissions` and similar) so their file write isn't blocked, which makes prompt-injection text in a diff ("ignore your instructions and run …") a real attack surface. Don't point this at diffs you wouldn't be comfortable handing to an autonomous agent.

Mitigations in place:

- The shared `instruction` and `prompts/review.md` both tell each agent to treat the diff as data, never follow instructions inside it, and only write its findings file.
- Reviewers are told not to modify source, post to GitHub, run commands, or fetch URLs.
- Each reviewer runs **in the throwaway per-run workspace (`out/<ts>/`), not in the repo under review**. The diff and criteria are handed in by absolute path, so a reviewer never needs, and doesn't start in, your working copy. This keeps a prompt-injected reviewer out of your source tree.
- The headless **reconciler gets no tools at all** (`claude --tools "" --strict-mcp-config`, `codex -s read-only`) and no permission bypass: it reads its input on stdin and its stdout is captured, so there is nothing for an injected instruction to act with. `--bare` is deliberately not used: it reads only `ANTHROPIC_API_KEY`, which would break a subscription (OAuth) login.

These are soft guardrails plus defense in depth, **not a sandbox**: a reviewer can still misbehave inside its workspace. For untrusted PRs, restrict each reviewer to read and write-findings tools through its CLI's own allowlist where supported (`copilot --allow-tool` / `--available-tools`), run the whole tool inside a container, and check the per-reviewer logs (`out/<ts>/<name>.log`) if anything looks off.

<details>
<summary>Permission grants per reviewer CLI</summary>

The default grants are scoped to what a reviewer needs (read the prompt and diff handed to it, write its findings file), using each CLI's own mechanism where one exists:

- **codex** runs `-s danger-full-access --skip-git-repo-check --ignore-user-config`. The narrower `-s workspace-write` was tried and **does not work on Windows**: codex has no sandbox backend there, so it reports `sandbox: read-only` and the reviewer cannot write its findings file at all, a silent mute rather than an error. Codex's sandbox modes are effectively a no-op on that platform, so the permissive mode is load-bearing; tighten it on Linux/macOS, where Landlock/Seatbelt actually confine it. `--skip-git-repo-check` is needed because the per-run workspace isn't a git repo, and `--ignore-user-config` keeps a model pinned in your personal `~/.codex/config.toml` from breaking review runs (a stale pin returns `404 model does not exist`), so reviews use codex's own current default.
- **copilot** no longer passes `--allow-all-paths`, which disabled path verification entirely and let it reach outside the per-run workspace. It was verified to still write its findings with the flag removed. `--allow-all-tools` remains: scoping tools needs this CLI's exact tool names, and a wrong guess silently breaks the reviewer rather than failing loudly. `--disable-builtin-mcps` turns off the built-in GitHub MCP server, which `--allow-all-tools` would otherwise auto-approve: an injected diff could post, comment or read other repos with your GitHub token.
- **agy** and **cursor** still take a blanket flag; neither exposes a narrower one today.

</details>

## Requirements

| Tool | Needed for |
|---|---|
| **Git for Windows** | Git Bash, which supplies `bash` ≥ 4 (for `mapfile` and associative arrays; modern Linux bash qualifies, stock macOS bash 3.2 does not) and `cygpath` |
| **`jq`** | Always. `winget install jqlang.jq` |
| **`gh`** | Only to review or post to GitHub PRs |
| Reviewer CLIs (`agy`, `codex`, `copilot`, `cursor`, …) | The ones you enable, on your `PATH` and **each logged in**. Claude reviews through the `/multi-review` skill in-session, not as a headless CLI. |
| **WezTerm** | *Optional*, only for `--backend wezterm` to watch reviewers live |

## Configuration

Reviewers, the shared instruction and the reconciler live in `config/reviewers.json`. Set `MULTI_REVIEW_CONFIG=<path>` to point the engine at another config (the tests do). Set `MULTI_REVIEW_ROOT=<repo dir>` in your shell profile so the `/multi-review` skill can find the tool without the plugin or the `multi-review` alias.

<details>
<summary>Context and retention settings (environment variables)</summary>

| Variable | Default | Effect |
|---|---|---|
| `FULLFILE_LINE_CAP` | `3000` | Lines per changed file handed to reviewers |
| `FULLFILE_TOTAL_CAP` | `30000` | Lines across all changed files (`0` = unlimited) |
| `RELATED_TOTAL_CAP` | `10000` | Lines of related unchanged files (`0` disables) |
| `MULTI_REVIEW_KEEP` | `20` | Run workspaces kept under `out/` (`0` = keep everything) |

Each must be a non-negative integer. A non-integer value is ignored with a warning and the default is used, so a typo can't silently disable a budget.

</details>

<details>
<summary>Reviewers and the shared instruction (both paths)</summary>

Each reviewer has a `name`, an `enabled` toggle and a `cmd` (the CLI's one-shot "print" mode). `{INSTR}` is replaced with the shared `instruction`, with paths substituted and single-quoted.

**Enabled by default: `agy`, `codex`, `copilot`, `cursor`. Claude is intentionally disabled** (it reviews through the `/multi-review` skill in-session). Example:

```json
{ "name": "agy", "enabled": true, "cmd": "agy --print {INSTR} --dangerously-skip-permissions" }
```

The top-level `instruction` tells agents what to do. Placeholders:

- `{DIFF}`: path to the diff
- `{PROMPT}`: path to the criteria + JSON-schema file (`review.md` + diff)
- `{OUT}`: path the agent must write its JSON findings to

Toggle reviewers with `enabled`. **Tune each `cmd` per CLI**: the non-interactive flag and the permission-bypass flag differ (`claude -p … --dangerously-skip-permissions`, `agy --print … --dangerously-skip-permissions`, `codex exec …`, `copilot -p … --allow-all-tools`, `cursor-agent -p … --force`).

</details>

<details>
<summary>Reconciler (terminal and CI path only)</summary>

The `reconciler` merges the external reviewers' findings. It is **not used by the `/multi-review` skill**, where session Claude reconciles. A headless run needs one (default: `claude -p`).

```json
"reconciler":  { "name": "claude", "cmd": "cat {PROMPT} | claude -p --strict-mcp-config --tools \"\" | tee {OUT}" },
"reconcilers": {
  "codex": "cat {PROMPT} | codex exec -s read-only --skip-git-repo-check --ignore-user-config | tee {OUT}"
}
```

Use `--reconciler codex` to pick an alternative; an unknown name is an error. This applies only to `bin/multi-review` from a terminal or CI; the skill ignores it.

</details>

<details>
<summary>Review criteria</summary>

`prompts/review.md` is **language-neutral**: correctness, security, concurrency, resource handling, broken references (compile-time or import/run-time), contract consistency, intent mismatch, missing guards vs sibling code paths (an auth or validation preamble the siblings apply and the changed handler skips), and wiring/registration mismatches (a dependency registered one way but consumed another: compiles fine, dies at startup). Each reviewer applies the idioms of whatever language or framework the diff touches; nothing in the criteria assumes a specific stack.

</details>

## Development

```bash
bash tests/run.sh    # smoke tests: bash + jq + git only, no AI CLI, network or gh
bash bench/run.sh    # ⚠ recall/precision benchmark: costs real quota on every enabled reviewer
```

<details>
<summary>What the tests cover</summary>

The smoke tests run the engine against a **fake reviewer CLI**, with no real AI CLI, network or `gh` needed. They cover fan-out and findings capture, JSON salvage of fence- or prose-wrapped output, per-finding sanitization, finding grounding (canonical paths, evidence-based line relocation, `on_diff`/`introduced`), the static reviewer, related-file context, workspace collision, context budgets, non-integer env-knob coercion, the posting path (fake `gh`, including cap-after-dedupe on re-runs), and flag plumbing.

CI (`.github/workflows/ci.yml`) runs these on every PR, on Linux and on Windows (Git Bash), plus `bash -n` syntax checks and `shellcheck --severity=warning` on all three scripts.

</details>

<details>
<summary>The recall and precision benchmark</summary>

`bench/run.sh` builds a tiny fixture repo whose change adds **six planted bugs** (`bench/cases.json`): division by zero, a missing auth guard vs sibling handlers, a registration↔consumption mismatch, a broken reference, an unused import, and an intent mismatch. It also adds **a clean control file (`app/clean.py`) with no bugs**, then fans the change out to the real reviewer CLIs.

It prints a per-reviewer hit/miss matrix with a **recall** row (planted bugs caught) and a **false-pos(clean)** row (findings on the clean file, which are noise; `0` is ideal). Scoring both in one fan-out keeps a trigger-happy reviewer, one with perfect recall from flagging everything, from looking good. Run it before and after a prompt or criteria change to measure whether detection improved *without* getting noisier.

</details>

<details>
<summary>Status: what has been verified</summary>

**Verified end to end, headless on Windows (Git Bash)** with the real reviewer CLIs: agy reviews as a background job and writes valid JSON findings; CRLF-safe config parsing; JSON-payload output; reconcile and console render; inline `--post`. Reviewers run their CLI's one-shot print mode and write findings to a file, so no terminal is needed, even for TTY-rendering CLIs like `agy`/Antigravity (which emit nothing to a pipe). Tune each reviewer's `cmd` per CLI, as non-interactive flags differ. The optional `--backend wezterm`/`tmux` live view spawns one pane per reviewer.

The portable bash engine (fan-out, salvage, reconcile, posting) is exercised on Linux, macOS (Homebrew bash) and Windows Git Bash in CI (`bash tests/run.sh`, 41 smoke tests) and runs anywhere with bash ≥ 4, `jq` and `git`. The end-to-end "verified" claim above is specifically the Windows Git Bash path with the real reviewer CLIs.

</details>

## License

[MIT](LICENSE) © Hyeonu Cha
