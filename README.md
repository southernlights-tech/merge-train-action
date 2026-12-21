# merge-train-action

Drives a one-merge-per-cycle train over open Dependabot PRs. On each run it
approves and SHA-pinned squash-merges green Dependabot PRs (oldest first, up to
a configurable cap), quarantines failing ones by posting a diagnostic comment
and applying the `ci-failed` label, requests `@dependabot rebase` on PRs that
conflict with the base branch, and withholds auto-merge from major GitHub
Actions version bumps by flagging them with `needs-upgrade-review` for human
review.

## Usage

`GH_TOKEN` must be supplied by the caller's step (for example from an
`octo-sts` step that mints a short-lived, scoped token); the caller also owns
the trigger, `runs-on`, `permissions` and `concurrency` of the job.

```yaml
name: Dependabot Merge Train
on:
  schedule:
    - cron: '*/15 * * * *'
  workflow_dispatch:
concurrency:
  group: dependabot-merge-train
  cancel-in-progress: false
permissions:
  id-token: write
  contents: read
jobs:
  merge-train:
    runs-on: self-hosted-arm64
    timeout-minutes: 15
    steps:
      - uses: actions/checkout@v7
      - name: Generate short-lived GitHub token
        uses: octo-sts/action@v1.1.1
        id: octo-sts
        with:
          scope: acme/widgets
          identity: dependabot-merge-train
      - uses: southernlights-tech/merge-train-action@v1
        with:
          repo: acme/widgets
        env:
          GH_TOKEN: ${{ steps.octo-sts.outputs.token }}
```

## Inputs

| Input | Default | Description |
| ----- | ------- | ----------- |
| `repo` | (required) | `owner/name` of the repository whose Dependabot PRs to process. |
| `max-merges-per-run` | `1` | Maximum merges per cycle. |
| `fail-cooldown-minutes` | `120` | Minutes a failing PR must age before it is quarantined. |
| `min-failed-runs` | `2` | Failed Actions runs required on the head branch before quarantining. |
| `ci-failed-label` | `ci-failed` | Label applied to PRs quarantined for failing checks. |
| `upgrade-review-label` | `needs-upgrade-review` | Label applied to major GitHub Actions bumps withheld for human review. |
| `blocked-mention` | (empty) | Mention appended to the blocked-PR comment (e.g. a team handle). |
| `fail-on-blocked` | `true` | When true (default), a PR blocked by a repository rule (required review) turns the run red; when false the PR is deferred with a warning and the run stays green. |
| `dry-run` | `false` | When true, log decisions without approving, commenting, labelling or merging. |

## Failure semantics

Merge failures are classified:

- **Blocked** (approval-shaped HTTP 405 ruleset rejection — `Waiting on
  required approvals`, `approving review is required`, `required
  approval(s)` — or any **unknown** 405/ruleset body, kept red as the
  conservative default): the train posts one deduped comment on the PR
  explaining the ruleset block, then **continues to the next PR** so
  younger PRs still merge (a blocked attempt does not consume
  `max-merges-per-run`). If any PR was blocked, the run ends **red**
  (`::error::` annotation, exit 1) when `fail-on-blocked` is `true` (the
  default); `fail-on-blocked` is disabled only for the literal values
  `false` or `0` (case-sensitive), and any other value (including
  unrecognised) keeps the default red behavior. When disabled, blocked PRs
  (including the conservative unknown-405 shape) still get the deduped
  comment, end **green** with a `::warning::`, and the PR still retries each
  cycle. Set `blocked-mention` to notify a team in the comment.
- **Transient ruleset** (HTTP 405 `Repository rule violations found` whose
  body is branch-behind-base / not up to date, pending or expected required
  status checks, or unresolved conversation threads): the PR is **skipped**
  for the next run, the queue **continues**, the verbatim 405 body is
  logged, and the run stays **green** (exit 0) — no comment.
- **Transient** (409 head-moved, 403, 5xx, network): the current
  behaviour — a `::warning::` block, the cycle stops, and the run stays
  **green** (exit 0); the next cycle retries.
- **Unclassified merge failure** (anything not recognised as blocked /
  transient ruleset / transient HTTP/network, e.g. `unexpected end of
  JSON input`): logged as `::error::`, ends the cycle, and the run is
  **red** (exit 1) — a merge that never happened must not report a
  false-green.

The train also skips re-approving when its own bot APPROVED review already
exists on the current HEAD SHA, so a repository rule that keeps
`reviewDecision=REVIEW_REQUIRED` does not trigger a duplicate approve call
every cycle.

## Why a composite action

This is a composite action, not a reusable workflow: it runs inside the
caller's job. That keeps `runs-on`, `permissions`, `concurrency` and the
octo-sts identity in the consuming repository, and lets the caller's job use
its own self-hosted runners. A called reusable workflow owned by another org
could not use the caller's self-hosted runners.

## Development

Run the tests and lint the shell scripts:

```sh
go test ./...
shellcheck scripts/dependabot-merge-train.sh scripts/lib/merge-train-lib.sh
```
