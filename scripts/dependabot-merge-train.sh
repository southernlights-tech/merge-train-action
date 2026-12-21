#!/usr/bin/env bash
# scripts/dependabot-merge-train.sh
#
# Drives a one-merge-per-cycle train over open Dependabot PRs in $REPO.
#
# Per PR (oldest first):
#   * skip when PR is a draft or already labeled $CI_FAILED_LABEL or $UPGRADE_REVIEW_LABEL
#   * fetch check-runs for the PR's HEAD SHA (per_page=100, paginated)
#   * classify via scripts/lib/merge-train-lib.sh::classify_check_runs:
#       none / running       -> skip (no signal yet / try again next cycle)
#       failed               -> cooldown/strikes gate -> comment THEN label
#       green                -> branch on merge-conflict / review / merge
#
# GREEN path:
#   * CONFLICTING or DIRTY:
#       search PR comments for rebase_marker <HEAD_OID>
#         not found -> post "@dependabot rebase (merge-train head: <OID>)"
#                       plus one short sentence of context
#         found     -> skip silently (a request for THIS head is already
#                      pending; Dependabot is on it)
#   * CHANGES_REQUESTED -> skip (human precedence)
#   * else              -> approve (skipped when the train's own bot
#                         APPROVED review already exists on the current
#                         HEAD SHA, so a code-owner ruleset keeping
#                         reviewDecision=REVIEW_REQUIRED is not re-approved
#                         every cycle) + SHA-pinned squash merge via the
#                         Pulls REST PUT endpoint (gh api -X PUT
#                         repos/.../pulls/<N>/merge) -- the SHA parameter
#                         makes the merge fail-closed on a stale head
#                         rather than racing the train onto a moved base.
#                         Merge failures are CLASSIFIED:
#                           * BLOCKED (output matches HTTP 405, or
#                             "Repository rule violations found", or
#                             "Waiting on required approvals" -- a
#                             repository rule requires approval from a
#                             required reviewing team): post ONE deduped
#                             PR comment (marker
#                             <!-- merge-train:blocked -->; the comment is
#                             never re-posted once the marker is present),
#                             count the block, and CONTINUE to the next PR
#                             so younger PRs still merge (a blocked attempt
#                             does not consume MAX_MERGES_PER_RUN). At end
#                             of run, any blocked PR turns the run RED
#                             (::error:: annotation + exit 1) when
#                             FAIL_ON_BLOCKED is the default/any value other
#                             than the literal false or 0 (case-sensitive).
#                             Only the literal values false or 0 disable it:
#                             the blocked PR (including the conservative
#                             unknown-405 shape) still gets its deduped
#                             comment, is deferred with a ::warning:: and
#                             the run exits 0. The train still retries the
#                             PR every cycle.
#                           * TRANSIENT ruleset (405 behind base / pending
#                             required checks / unresolved threads): skip
#                             the PR and CONTINUE the queue.
#                           * TRANSIENT HTTP/network (409 head-moved, 403,
#                             5xx, gateway/connection noise): logged as a
#                             warning block and the loop ends for this
#                             cycle; the run stays GREEN (exit 0) and the
#                             next cycle retries.
#                           * UNCLASSIFIED (anything not recognised above,
#                             e.g. "unexpected end of JSON input"): logged
#                             as ::error::, ends the cycle, and the run is
#                             RED (exit 1) so a merge that never happened
#                             cannot report a false-green.
#
# FAILED path (after gate):
#   * post diagnostic comment with failing-check list (one per check,
#     html_url), THEN
#   * add $CI_FAILED_LABEL   (label application comes AFTER the comment
#     so removing the label does not erase the human-visible failure
#     evidence)
#
# MAJOR ACTION BUMP path (in the GREEN path, before approve/merge):
#   * a Dependabot github-actions PR whose title crosses a major version
#     boundary is NEVER auto-merged. The train posts a review comment,
#     adds $UPGRADE_REVIEW_LABEL, records the row and moves on; a labelled
#     PR is skipped early on every later cycle. Removing the label does not
#     re-admit the PR -- the next cycle re-flags it -- so a major bump merges
#     only if a human does it manually.
#
# The pure decision helpers live in scripts/lib/merge-train-lib.sh so
# each rule can be exercised through a fake-`gh` harness in Go.
#
# Required env:
#   REPO (e.g. owner/name); GH_TOKEN (so gh can act as the workflow).
# Optional env:
#   MAX_MERGES_PER_RUN (default 1), FAIL_COOLDOWN_MINUTES (default 120),
#   MIN_FAILED_RUNS (default 2), CI_FAILED_LABEL (default ci-failed),
#   UPGRADE_REVIEW_LABEL (default needs-upgrade-review),
#   BLOCKED_MENTION (default empty) -- mention appended to the
#     blocked-PR comment (e.g. a team handle); empty = no mention line,
#   FAIL_ON_BLOCKED (default true) -- when true a blocked PR turns the run
#     red (exit 1). Disabled only for the literal values false or 0
#     (case-sensitive); any other value (including unrecognised) keeps the
#     default red behavior. When disabled, blocked PRs (including the
#     conservative unknown-405 shape) still get the deduped comment and the
#     run exits 0 with a warning. Either way the PR is retried every cycle,
#   DRY_RUN (true|1) -- when set, every mutating gh call is replaced with
#     a [DRY_RUN] would: log line and returns 0; reads still run.
set -euo pipefail

LIB_PATH="$(dirname "$0")/lib/merge-train-lib.sh"
# shellcheck source=scripts/lib/merge-train-lib.sh
source "$LIB_PATH"

MAX_MERGES_PER_RUN="${MAX_MERGES_PER_RUN:-1}"
FAIL_COOLDOWN_MINUTES="${FAIL_COOLDOWN_MINUTES:-120}"
MIN_FAILED_RUNS="${MIN_FAILED_RUNS:-2}"
CI_FAILED_LABEL="${CI_FAILED_LABEL:-ci-failed}"
UPGRADE_REVIEW_LABEL="${UPGRADE_REVIEW_LABEL:-needs-upgrade-review}"
REPO="${REPO:?REPO must be set, e.g. owner/name}"
BLOCKED_MENTION="${BLOCKED_MENTION:-}"
FAIL_ON_BLOCKED="${FAIL_ON_BLOCKED:-true}"
if [[ "$FAIL_ON_BLOCKED" == "false" || "$FAIL_ON_BLOCKED" == "0" ]]; then
  FAIL_ON_BLOCKED_ENABLED=0
else
  FAIL_ON_BLOCKED_ENABLED=1
fi

DRY_RUN="${DRY_RUN:-}"
if [[ "$DRY_RUN" == "true" || "$DRY_RUN" == "1" ]]; then
  DRY_RUN_ENABLED=1
else
  DRY_RUN_ENABLED=0
fi

SUMMARY_FILE="${GITHUB_STEP_SUMMARY:-/dev/null}"
NOW_EPOCH="$(date +%s)"

# mutating <desc> <command...>
#   Runs <command...> unless DRY_RUN is set, in which case prints
#   "[DRY_RUN] would: <desc>" on stderr and returns 0. In the real run
#   path the function propagates the inner command's exit code, so
#   callers can use `if mutating ...; then ... else ... fi` to gate the
#   train on failure exactly like a direct gh call would.
mutating() {
  local desc="$1"; shift
  if (( DRY_RUN_ENABLED )); then
    printf '[DRY_RUN] would: %s\n' "$desc" >&2
    return 0
  fi
  "$@"
}

# Count failing GitHub Actions runs for the HEAD branch. Returns 0 if no
# run history exists (or the query itself fails). Used only by the FAILED
# path's strikes gate.
failed_runs_on_branch() {
  local branch="$1" raw total=0
  if raw="$(gh run list --repo "$REPO" --branch "$branch" \
              --json conclusion --limit 20 2>/dev/null)"; then
    if [[ -n "$raw" ]]; then
      total="$(printf '%s' "$raw" | \
        jq '[.[] | select(.conclusion == "failure")] | length' 2>/dev/null || echo 0)"
    fi
  fi
  echo "${total:-0}"
}

# Is the lib's rebase marker for <sha> already present in the PR's
# issue comments? Empty result means "not present". A transport failure
# is treated as "not present" so we still post the nudge when data is
# missing -- silent loss of rebase prompts breaks the dedup contract.
rebase_marker_present() {
  local number="$1" sha="$2"
  local marker
  marker="$(rebase_marker "$sha")"
  local blob=""
  blob="$(gh pr view "$number" --repo "$REPO" --json comments \
            --jq '[.comments[].body] | join("\n")' 2>/dev/null || true)"
  [[ "$blob" == *"$marker"* ]]
}

# Safe inclusion in a Markdown table cell.
md_escape() {
  printf '%s' "$1" | tr '|' '`' | tr -d '\r'
}

# Append one PR row to $SUMMARY_FILE (markdown table).
record_summary() {
  local number="$1" title="$2" decision="$3" detail="$4"
  printf '| #%-6s | %s | %s | %s |\n' \
    "$number" "$(md_escape "$title")" "$decision" "$(md_escape "$detail")" \
    >> "$SUMMARY_FILE"
}

# ----- Ensure the train's labels exist (idempotent) -----------------------
echo "::group::Ensure train labels exist"
# Idempotent create; an existing label is not an error. mutating() emits
# "[DRY_RUN] would:" instead of running the gh call when DRY_RUN is set.
mutating "create label $CI_FAILED_LABEL" gh label create "$CI_FAILED_LABEL" \
  --repo "$REPO" \
  --description "Auto-flagged: CI did not go green; excluded from the merge train" \
  --color D93F0B || true
mutating "create label $UPGRADE_REVIEW_LABEL" gh label create "$UPGRADE_REVIEW_LABEL" \
  --repo "$REPO" \
  --description "Auto-flagged: major GitHub Actions bump; excluded from the merge train pending human review" \
  --color FBCA04 || true
echo "::endgroup::"

# ----- Step summary scaffold ----------------------------------------------
{
  echo "## Dependabot Merge Train"
  echo
  echo "| PR      | Title | Decision | Detail |"
  echo "| ------- | ----- | -------- | ------ |"
} > "$SUMMARY_FILE"

# ----- List open dependabot PRs (oldest first) ----------------------------
echo "::group::Fetch open Dependabot PRs"
PR_JSON="$(gh pr list --repo "$REPO" --author "app/dependabot" \
             --state open --json number,title,headRefName,headRefOid,createdAt,labels,isDraft \
             --jq 'sort_by(.createdAt)')"
PR_COUNT=$(printf '%s' "$PR_JSON" | jq 'length')
echo "Found $PR_COUNT open Dependabot PR(s)."
echo "::endgroup::"

MERGES_DONE=0
BLOCKED_COUNT=0
UNCLASSIFIED_MERGE_FAILURES=0
# HTML comment marker embedded in the blocked-PR comment; used to dedup so
# the same PR never receives more than one blocked comment.
BLOCKED_MARKER="<!-- merge-train:blocked -->"

for ((i = 0; i < PR_COUNT; i++)); do
  # Cap is checked at the top of every iteration BEFORE doing any work,
  # so any PR that would attempt a merge is rejected once MAX is hit.
  if (( MERGES_DONE >= MAX_MERGES_PER_RUN )); then
    echo "Reached MAX_MERGES_PER_RUN=$MAX_MERGES_PER_RUN; ending the train."
    break
  fi

  NUMBER=$(printf '%s' "$PR_JSON" | jq -r ".[$i].number")
  TITLE=$(printf '%s' "$PR_JSON" | jq -r ".[$i].title")
  HEAD_REF=$(printf '%s' "$PR_JSON" | jq -r ".[$i].headRefName")
  HEAD_OID=$(printf '%s' "$PR_JSON" | jq -r ".[$i].headRefOid")
  CREATED_AT=$(printf '%s' "$PR_JSON" | jq -r ".[$i].createdAt")
  IS_DRAFT=$(printf '%s' "$PR_JSON" | jq -r ".[$i].isDraft")
  LABELED_FAILED=$(printf '%s' "$PR_JSON" | \
    jq --arg lbl "$CI_FAILED_LABEL" -r \
      ".[$i].labels | map(.name) | (index(\$lbl) // null) | tostring")
  LABELED_UPGRADE=$(printf '%s' "$PR_JSON" | \
    jq --arg lbl "$UPGRADE_REVIEW_LABEL" -r \
      ".[$i].labels | map(.name) | (index(\$lbl) // null) | tostring")

  echo
  echo "::group::PR #$NUMBER: $TITLE"

  if [[ "$LABELED_FAILED" != "null" ]]; then
    echo "skip: labeled $CI_FAILED_LABEL; excluded from train"
    record_summary "$NUMBER" "$TITLE" "skipped-ci-failed" "already labeled"
    echo "::endgroup::"
    continue
  fi

  if [[ "$LABELED_UPGRADE" != "null" ]]; then
    echo "skip: labeled $UPGRADE_REVIEW_LABEL; awaiting human upgrade review"
    record_summary "$NUMBER" "$TITLE" "skipped-upgrade-review" "already labeled"
    echo "::endgroup::"
    continue
  fi

  if [[ "$IS_DRAFT" == "true" ]]; then
    echo "skip: PR is a draft"
    record_summary "$NUMBER" "$TITLE" "skipped-draft" "draft PR"
    echo "::endgroup::"
    continue
  fi

  # ----- Inspect check-runs against HEAD_OID (per_page=100, paginated)
  echo "Checking CI for $HEAD_OID..."
  # `gh api --paginate --jq` emits ONE array PER PAGE, so a PR with more than one
  # page of check-runs would hand classify_check_runs a concatenated `[…][…]`
  # payload instead of a single array -- which mis-parses. Slurp every page into
  # one array before classifying.
  CHECKS_JSON="$(gh api "repos/$REPO/commits/$HEAD_OID/check-runs?per_page=100" \
                   --paginate --jq '.check_runs // []' | jq -s 'add // []')"
  CLASSIFICATION="$(classify_check_runs "$CHECKS_JSON")"

  case "$CLASSIFICATION" in
    none)
      echo "skip: zero check-runs for HEAD; no CI signal yet"
      record_summary "$NUMBER" "$TITLE" "skipped-no-ci" "no check-runs on $HEAD_OID"
      echo "::endgroup::"
      continue
      ;;
    running)
      echo "skip: a check is still running"
      record_summary "$NUMBER" "$TITLE" "skipped-running" "CI still running on $HEAD_OID"
      echo "::endgroup::"
      continue
      ;;
    failed)
      AGE_MIN="$(pr_age_minutes "$CREATED_AT" "$NOW_EPOCH")"
      FAIL_COUNT="$(failed_runs_on_branch "$HEAD_REF")"
      if [[ "$(cooldown_allows "$AGE_MIN" "$FAIL_COUNT" "$NOW_EPOCH")" == "deny" ]]; then
        DOUBLE_COOLDOWN=$(( FAIL_COOLDOWN_MINUTES * 2 ))
        if (( FAIL_COUNT == 0 )); then
          echo "skip: failed PR with no Actions run history (need ${DOUBLE_COOLDOWN}m, age ${AGE_MIN}m)"
          record_summary "$NUMBER" "$TITLE" "skipped-no-history" \
            "${AGE_MIN}m elapsed on $HEAD_REF, no run history"
        elif (( AGE_MIN < FAIL_COOLDOWN_MINUTES )); then
          echo "skip: failed PR within cooldown (${AGE_MIN}m < ${FAIL_COOLDOWN_MINUTES}m)"
          record_summary "$NUMBER" "$TITLE" "skipped-cooldown" \
            "${AGE_MIN}m elapsed (cooldown ${FAIL_COOLDOWN_MINUTES}m)"
        else
          echo "skip: only $FAIL_COUNT failed run(s) on $HEAD_REF (need $MIN_FAILED_RUNS; age ${AGE_MIN}m < ${DOUBLE_COOLDOWN}m)"
          record_summary "$NUMBER" "$TITLE" "skipped-strikes" \
            "${FAIL_COUNT} failed runs on $HEAD_REF"
        fi
        echo "::endgroup::"
        continue
      fi

      # ----- FAILED path: comment THEN apply label ------------------------
      FAILING=$(printf '%s' "$CHECKS_JSON" | jq -r '
        [ .[]
          | select(.conclusion == "failure"
                   or .conclusion == "timed_out"
                   or .conclusion == "cancelled"
                   or .conclusion == "action_required"
                   or .conclusion == "startup_failure"
                   or .conclusion == "stale") ]
        | sort_by(.name)
        | .[] | "- " + .name + " \u2014 " + .html_url')

      COMMENT_BODY="$(cat <<EOF
This PR has failing checks and has been excluded from the merge train.

Failing checks:
$FAILING

This PR will remain OPEN. Remove the \`$CI_FAILED_LABEL\` label to put it back in line.
EOF
)"

      echo "Posting diagnostic comment and applying $CI_FAILED_LABEL..."
      # comment BEFORE label (unchanged ordering) so removing the label
      # does not erase the human-visible evidence of the failure.
      # IMPORTANT: --body must receive the WHOLE heredoc-built string as
      # ONE single quoted argument. The body contains spaces, newlines
      # and backticks; never inline-unquote "$COMMENT_BODY" or pass an
      # unquoted expansion -- that would word-split it into multiple
      # argv tokens and "gh pr comment" would receive a one-word body.
      mutating "post ci-failed comment on #${NUMBER}" gh pr comment "$NUMBER" \
        --repo "$REPO" --body "$COMMENT_BODY"
      mutating "add label $CI_FAILED_LABEL to #${NUMBER}" gh pr edit "$NUMBER" \
        --repo "$REPO" --add-label "$CI_FAILED_LABEL"
      record_summary "$NUMBER" "$TITLE" "labeled-ci-failed" \
        "comment posted, label applied"
      echo "::endgroup::"
      continue
      ;;
    green)
      # ----- GREEN path: conflicts, review, then approve + merge ----------
      echo "All CI checks passed; evaluating merge-readiness..."
      PR_STATE_JSON="$(gh pr view "$NUMBER" --repo "$REPO" \
                         --json mergeable,mergeStateStatus,reviewDecision)"
      MERGEABLE="$(printf '%s' "$PR_STATE_JSON" | jq -r '.mergeable // ""')"
      MERGE_STATE="$(printf '%s' "$PR_STATE_JSON" | jq -r '.mergeStateStatus // ""')"
      REVIEW="$(printf '%s' "$PR_STATE_JSON" | jq -r '.reviewDecision // ""')"

      if [[ "$MERGEABLE" == "CONFLICTING" || "$MERGE_STATE" == "DIRTY" ]]; then
        if rebase_marker_present "$NUMBER" "$HEAD_OID"; then
          echo "skip: rebase marker for $HEAD_OID already present; mergeable=$MERGEABLE state=$MERGE_STATE"
          record_summary "$NUMBER" "$TITLE" "skipped-conflict" \
            "rebase already requested for $HEAD_OID"
          echo "::endgroup::"
          continue
        fi
        MARKER="$(rebase_marker "$HEAD_OID")"
        # Build the rebase nudge body in a local var so the entire
        # multi-line string -- with spaces, parentheses, and the
        # embedded HEAD OID -- is forwarded as ONE single quoted
        # argument through mutating(). If "$NUDGE_BODY" were expanded
        # unquoted (or the body inlined), the spaces would word-split
        # the body into separate argv tokens and "gh pr comment" would
        # receive only the first word ("@dependabot"). Build locally,
        # pass double-quoted, every time.
        NUDGE_BODY="$(printf '@dependabot rebase (merge-train head: %s)\n\n%s' \
          "$HEAD_OID" \
          'This is the Dependabot merge train asking for a rebase because a merge into the base branch conflicts on this HEAD.')"
        mutating "post @dependabot rebase nudge #${NUMBER} (marker $MARKER)" \
          gh pr comment "$NUMBER" --repo "$REPO" --body "$NUDGE_BODY"
        record_summary "$NUMBER" "$TITLE" "rebased" \
          "marker $MARKER posted (mergeable=$MERGEABLE, state=$MERGE_STATE)"
        echo "::endgroup::"
        continue
      fi

      if [[ "$REVIEW" == "CHANGES_REQUESTED" ]]; then
        echo "skip: reviewDecision=CHANGES_REQUESTED (human precedence)"
        record_summary "$NUMBER" "$TITLE" "skipped-changes-requested" "human precedence"
        echo "::endgroup::"
        continue
      fi

      # ----- Major GitHub Actions bump: human review, never auto-merge -----
      # Actions do not guarantee SemVer, and a major bump can rename
      # inputs/outputs or change defaults. A green CI run may not even exercise
      # the workflow that uses the action (build/deploy workflows run on push,
      # not on PRs), so a major bump is withheld from the train and flagged for
      # a human -- the same shape as the failing-checks ($CI_FAILED_LABEL) path.
      if [[ "$(is_github_actions_pr "$HEAD_REF")" == "yes" \
            && "$(is_major_bump "$TITLE")" == "yes" ]]; then
        UPGRADE_BODY="$(printf '%s\n\n%s\n\n%s' \
          "This PR is a **major** version bump of a GitHub Action, so the Dependabot merge train will not auto-merge it." \
          "Actions do not guarantee SemVer, and a major bump can rename inputs/outputs or change defaults. A green CI run may not exercise the workflow that uses this action (build/deploy workflows run on push, not on PRs). Removing the \`$UPGRADE_REVIEW_LABEL\` label does not re-admit the PR -- the next cycle re-flags it. Review the action's release notes, then merge manually." \
          "Bump: \`$TITLE\`")"
        echo "Flagging #$NUMBER for human upgrade review..."
        mutating "post upgrade-review comment on #${NUMBER}" gh pr comment "$NUMBER" \
          --repo "$REPO" --body "$UPGRADE_BODY"
        mutating "add label $UPGRADE_REVIEW_LABEL to #${NUMBER}" gh pr edit "$NUMBER" \
          --repo "$REPO" --add-label "$UPGRADE_REVIEW_LABEL"
        record_summary "$NUMBER" "$TITLE" "upgrade-review" \
          "major action bump; human review required"
        echo "::endgroup::"
        continue
      fi

      # ----- Approve -----------------------------------------------------
      # --body here is a literal quoted string (no variables, no
      # expansions); the closing " ... --body \"...\"" pattern is
      # identical to the two other --body sites above so a future
      # reader sees the same single-quoted-arg invariant everywhere.
      # Skip the approve call when GitHub already reports the PR as approved, so a
      # PR that is green but cannot yet merge (a blocking rule, a pending queue) is
      # not re-approved on every cycle.
      if [[ "$REVIEW" == "APPROVED" ]]; then
        echo "Already approved (#$NUMBER); skipping the approve call."
      else
        # The train runs as a GitHub App installation (user.type == "Bot").
        # When a code-owner ruleset keeps reviewDecision=REVIEW_REQUIRED even
        # after the bot's APPROVED review, do not re-post the approve call on
        # every cycle for the same HEAD. A failed fetch degrades to the old
        # behaviour (approve).
        REVIEWS_JSON=""
        if ! REVIEWS_JSON="$(gh api "repos/$REPO/pulls/$NUMBER/reviews?per_page=100" --paginate | jq -s 'add // []' 2>/dev/null)"; then
          REVIEWS_JSON="[]"
        fi
        if [[ "$(has_existing_bot_approval "$REVIEWS_JSON" "$HEAD_OID")" == "yes" ]]; then
          echo "Train bot already approved #$NUMBER on $HEAD_OID; skipping the duplicate approve call."
        elif ! mutating "approve #${NUMBER}" gh pr review "$NUMBER" --repo "$REPO" \
              --approve --body "All CI checks passed; auto-merge via merge train."; then
          echo "::warning::approve failed for #$NUMBER; ending this cycle, next cycle will retry"
          echo "WARNING: decision=approve pr=$NUMBER" >&2
          echo "WARNING: action=next-cycle-will-retry" >&2
          record_summary "$NUMBER" "$TITLE" "approve-failed" "gh pr review failed"
          echo "::endgroup::"
          break
        fi
      fi

      # Cap is checked again before the merge PUT -- a parallel evaluation
      # could (in theory, on a future change) have raised MERGES_DONE.
      if (( MERGES_DONE >= MAX_MERGES_PER_RUN )); then
        echo "Reached MAX_MERGES_PER_RUN=$MAX_MERGES_PER_RUN between approve and merge; ending the train."
        echo "::endgroup::"
        break
      fi

      # ----- SHA-pinned merge via REST PUT --------------------------------
      # The PUT must capture BOTH stdout and stderr so we can echo the
      # API failure message verbatim in the structured WARNING block; we
      # therefore inline the call here instead of going through mutating()
      # (whose "$@" expansion quotes "2>&1" as a literal arg, breaking
      # the redirect). DRY_RUN still skips the actual invocation.
      COMMIT_TITLE="$(printf '%s (#%s)' "$TITLE" "$NUMBER")"
      COMMIT_MESSAGE="$(printf 'Auto-merged by Dependabot merge train (PR #%s).' "$NUMBER")"
      echo "Squash-merging #$NUMBER (sha=$HEAD_OID)..."
      MERGE_OUT=""
      if (( DRY_RUN_ENABLED )); then
        printf '[DRY_RUN] would: merge PUT #%s sha=%s\n' \
          "$NUMBER" "$HEAD_OID" >&2
      elif ! MERGE_OUT="$(gh api -X PUT "repos/$REPO/pulls/$NUMBER/merge" \
            -f merge_method=squash \
            -f sha="$HEAD_OID" \
            -f commit_title="$COMMIT_TITLE" \
            -f commit_message="$COMMIT_MESSAGE" 2>&1)"; then
        # ----- Classify the merge failure --------------------------------
        # Log the verbatim 405 body FIRST so every repository-ruleset
        # rejection shows its true violation in the run log, whatever the
        # classification turns out to be.
        case "$MERGE_OUT" in
          *"HTTP 405"*|*"Repository rule violations found"*)
            echo "Repository rule violations (HTTP 405) for #$NUMBER; verbatim rejection body:"
            echo "$MERGE_OUT"
            ;;
        esac
        if [[ "$(is_ruleset_blocked "$MERGE_OUT")" == "yes" ]]; then
          # BLOCKED: a repository rule requires approval from a required
          # reviewing team. Only a human can clear this, so retrying does
          # not help -- but younger PRs behind this one can still merge.
          # Post ONE deduped comment, count the block, continue the queue;
          # the run turns RED at the end of the script.
          echo "PR #$NUMBER is blocked by a repository rule (required review); deferring and continuing the queue."
          # Dedup guard: post the comment only if the marker is not yet on
          # the PR. A failed comment fetch is treated as "marker present"
          # so a transport error can never cause comment spam (skip, not
          # post, is the safe direction -- the ::error:: at the end of the
          # run still reports the block).
          if ! COMMENT_BLOB="$(gh pr view "$NUMBER" --repo "$REPO" \
                 --json comments \
                 --jq '[.comments[].body] | join("\n")' 2>/dev/null)"; then
            COMMENT_BLOB="$BLOCKED_MARKER"
          fi
          if [[ "$COMMENT_BLOB" != *"$BLOCKED_MARKER"* ]]; then
            BLOCKED_NOTE="$(printf '%s\n\n%s\n\n%s' \
              "$BLOCKED_MARKER" \
              'The Dependabot merge train deferred this PR: GitHub rejected the merge (HTTP 405) because a repository rule requires approval from a required reviewing team.' \
              'The train will retry this PR on every cycle. Once the required team (or a maintainer) approves it, the train will merge it automatically.')"
            if [[ -n "$BLOCKED_MENTION" ]]; then
              BLOCKED_NOTE="$(printf '%s\n\n%s' "$BLOCKED_NOTE" \
                "Notification: $BLOCKED_MENTION")"
            fi
            # --body receives the WHOLE heredoc-built string as ONE single
            # quoted argument (same single-quoted-arg invariant as the
            # other --body sites above).
            if ! mutating "post blocked-required-review comment on #${NUMBER}" \
                 gh pr comment "$NUMBER" --repo "$REPO" --body "$BLOCKED_NOTE"; then
              echo "::warning::failed to post blocked comment on #$NUMBER; next cycle will retry"
            fi
          fi
          BLOCKED_COUNT=$((BLOCKED_COUNT + 1))
          record_summary "$NUMBER" "$TITLE" "blocked-required-review" \
            "HTTP 405 ruleset; awaiting required review (comment posted)"
          echo "::endgroup::"
          continue
        fi
        # TRANSIENT ruleset rejection: branch behind base / required status
        # checks pending / unresolved threads. The PR clears on its own, so
        # skip it (leave it for the next run) and CONTINUE the queue -- no
        # red run, no comment (the verbatim body was already logged above).
        if [[ "$(is_transient_ruleset_block "$MERGE_OUT")" == "yes" ]]; then
          echo "PR #$NUMBER rejected by a repository rule that is transient (base/threads/checks); skipping, next run will retry."
          record_summary "$NUMBER" "$TITLE" "transient-ruleset-skip" \
            "HTTP 405 ruleset; transient condition (see verbatim body above), deferred"
          echo "::endgroup::"
          continue
        fi
        if [[ "$(is_transient_merge_failure "$MERGE_OUT")" == "yes" ]]; then
          # Known-transient HTTP/network shape (409, 403, 5xx, gateway or
          # connection noise): the next cycle retries, so the run stays green.
          echo "::warning::merge failed for #$NUMBER (sha=$HEAD_OID); ending this cycle, next cycle will retry"
          echo "WARNING: decision=merge pr=$NUMBER sha=$HEAD_OID" >&2
          echo "WARNING: gh output: $MERGE_OUT" >&2
          echo "WARNING: action=next-cycle-will-retry-after-base-stabilises" >&2
          record_summary "$NUMBER" "$TITLE" "merge-failed" \
            "merge PUT failed (sha=$HEAD_OID, see run log)"
          echo "::endgroup::"
          break
        fi
        # Unclassified merge failure (e.g. `unexpected end of JSON input`):
        # we cannot prove the merge will clear on its own, so do NOT report a
        # false-green. End this cycle and turn the run red via
        # UNCLASSIFIED_MERGE_FAILURES below.
        echo "::error::merge failed for #$NUMBER (sha=$HEAD_OID): unclassified failure (see gh output below); ending this cycle red"
        echo "WARNING: decision=merge pr=$NUMBER sha=$HEAD_OID" >&2
        echo "WARNING: gh output: $MERGE_OUT" >&2
        UNCLASSIFIED_MERGE_FAILURES=$((UNCLASSIFIED_MERGE_FAILURES + 1))
        record_summary "$NUMBER" "$TITLE" "merge-error" "unclassified merge PUT failure (sha=$HEAD_OID, see run log)"
        echo "::endgroup::"
        break
      fi

      MERGES_DONE=$((MERGES_DONE + 1))
      # In DRY_RUN the merge PUT above is skipped, so report the decision honestly
      # as `would-merge` rather than claiming a merge that never happened.
      if (( DRY_RUN_ENABLED )); then
        record_summary "$NUMBER" "$TITLE" "would-merge" \
          "DRY_RUN: merge PUT skipped (sha=$HEAD_OID)"
        echo "DRY_RUN: would merge #$NUMBER (count: $MERGES_DONE/$MAX_MERGES_PER_RUN)"
      else
        record_summary "$NUMBER" "$TITLE" "merged" \
          "squash-merged by merge train (sha=$HEAD_OID)"
        echo "Merged #$NUMBER (count: $MERGES_DONE/$MAX_MERGES_PER_RUN)"
      fi
      echo "::endgroup::"
      ;;
  esac
done

echo
SUMMARY_LINE="Merge train finished. Merged ${MERGES_DONE}/${MAX_MERGES_PER_RUN} PR(s)."
if (( BLOCKED_COUNT > 0 )); then
  SUMMARY_LINE="$SUMMARY_LINE $BLOCKED_COUNT PR(s) blocked awaiting required review."
fi
if (( UNCLASSIFIED_MERGE_FAILURES > 0 )); then
  SUMMARY_LINE="$SUMMARY_LINE $UNCLASSIFIED_MERGE_FAILURES PR(s) had unclassified merge failures."
fi
echo "$SUMMARY_LINE"
RED_RUN=0
if (( BLOCKED_COUNT > 0 )); then
  if (( FAIL_ON_BLOCKED_ENABLED )); then
    echo "::error::Merge train: $BLOCKED_COUNT PR(s) blocked by repository rules (required review); the queue was still processed and the run is red."
    RED_RUN=1
  else
    echo "::warning::Merge train: $BLOCKED_COUNT PR(s) blocked by repository rules (required review); deferred (fail-on-blocked=false)."
  fi
fi
if (( UNCLASSIFIED_MERGE_FAILURES > 0 )); then
  echo "::error::Merge train: $UNCLASSIFIED_MERGE_FAILURES PR(s) had unclassified merge failures; the run is red."
  RED_RUN=1
fi
if (( RED_RUN )); then
  exit 1
fi
exit 0
