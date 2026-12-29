# Formicary Examples

Runnable workflow definitions and deploy scripts for common use cases.

---

## Quick Start: Run the Server

The single-container image bundles the queen, an embedded ant worker, SeaweedFS (artifact storage), and SQLite. No Redis, MinIO, or separate database needed.

### Option 1: Kubernetes (recommended)

Running inside Kubernetes gives the server in-cluster credentials automatically — no kubeconfig mount or host address rewriting needed. This is the same cluster where job pods run.

**With Google OAuth:**
```bash
# export COMMON_AUTH_GOOGLE_CLIENT_ID="<id>.apps.googleusercontent.com"
# export COMMON_AUTH_GOOGLE_CLIENT_SECRET="<secret>"
kubectl create secret generic formicary-auth \
  --from-literal=jwt-secret="$(openssl rand -base64 32)" \
  --from-literal=google-client-id="${COMMON_AUTH_GOOGLE_CLIENT_ID}" \
  --from-literal=google-client-secret="${COMMON_AUTH_GOOGLE_CLIENT_SECRET}"

kubectl apply -f ../../k8s.yaml
kubectl port-forward svc/formicary 7777:7777 19000:19000
```

**Without auth (local dev/testing):**
```bash
kubectl create secret generic formicary-auth \
  --from-literal=jwt-secret="$(openssl rand -base64 32)"

kubectl apply -f ../../k8s.yaml
kubectl port-forward svc/formicary 7777:7777 19000:19000
```

UI → `http://localhost:7777` · Artifacts → `http://localhost:19000`

Google OAuth callback URL to register in Cloud Console:
```
http://localhost:7777/auth/google/callback
```

**Stop / remove:**
```bash
kubectl delete -f ../../k8s.yaml
kubectl delete secret formicary-auth
kubectl delete pvc formicary-data   # also deletes persistent data
```

---

### Option 2: Docker

```bash
docker run -d \
  --name formicary \
  -p 7777:7777 \
  -p 19000:19000 \
  -e COMMON_AUTH_JWT_SECRET="${COMMON_AUTH_JWT_SECRET}" \
  -e COMMON_AUTH_GOOGLE_CLIENT_ID="${COMMON_AUTH_GOOGLE_CLIENT_ID}" \
  -e COMMON_AUTH_GOOGLE_CLIENT_SECRET="${COMMON_AUTH_GOOGLE_CLIENT_SECRET}" \
  -v formicary-data:/data \
  -v /var/run/docker.sock:/var/run/docker.sock \
  --restart unless-stopped \
  plexobject/formicary:latest
```

> **Note:** Kubernetes jobs will not work when running via plain `docker run` because the server has no access to the Kubernetes API. Use the Kubernetes deployment above for AI workflows.

UI → `http://localhost:7777` · Artifacts → `http://localhost:19000`

**Stop / remove data:**
```bash
docker stop formicary && docker rm formicary
docker volume rm formicary-data
```

### Get an API token

Log in at `http://localhost:7777`, go to **Profile → API Token**, copy the JWT. Set it in your shell for all deploy scripts:

```bash
export FORMICARY_TOKEN="<jwt-from-ui>"
```

---

## AI Agent Workflows

These workflows run [Claude Code](https://github.com/bhatti/ai-dev-tools) inside Kubernetes pods to autonomously implement GitHub/Jira issues, perform standup analysis, and clean up stale branches.

### Prerequisites

Formicary must be running in Kubernetes (see [Installation](../02-installation.md)). The embedded ant worker spawns all AI task pods — no separate setup needed.

```bash
# If not already deployed:
kubectl apply -f ../../k8s.yaml
kubectl port-forward svc/formicary 7777:7777 19000:19000
```

---

### Credentials

All AI workflow tasks read credentials from a Kubernetes secret named `ai-dev-credentials`. Create it once from your environment variables — every deploy script supports `--create-k8s-secret` for this:

```bash
# GitHub workflows
export GH_TOKEN="<github-pat>"          # needs repo + issues + pull_requests scopes
export SLACK_BOT_TOKEN="xoxb-..."
export SSH_PRIVATE_KEY="$(cat ~/.ssh/id_rsa)"
export ANTHROPIC_API_KEY="..."          # optional — omit when using Bedrock

./deploy-ai-workflows.sh --create-k8s-secret

# Jira/Bitbucket workflows (credentials auto-read from ~/.config/acli/config.json)
export JIRA_API_TOKEN="<token>"
export BITBUCKET_TOKEN="<app-password>"
export SSH_PRIVATE_KEY="$(cat ~/.ssh/id_rsa)"

./deploy-ai-jira-workflows.sh --create-k8s-secret
```

The secret is idempotent — re-running `--create-k8s-secret` updates it in place. Non-secret org config (project names, channel names, etc.) is pushed separately with `--set-configs`.

### Secrets vs Org Configs — critical distinction

**Rule**: actual secrets go in the k8s secret; everything else goes in org configs.

| Store | What belongs here |
|-------|------------------|
| k8s secret (`ai-dev-credentials`) | `BITBUCKET_TOKEN`, `GH_TOKEN`, `SLACK_BOT_TOKEN`, `SSH_PRIVATE_KEY`, `ANTHROPIC_API_KEY` |
| Org configs (`--set-configs`) | `BitbucketWorkspace`, `BitbucketRepo`, `BitbucketUsername`, `GH_ORG`, `GH_REPO`, `DefaultTracker`, `BitbucketRepoBranch`, `GitHubRepoBranch`, Slack channel, Jira URL |

**Why it matters**: In a Kubernetes pod, explicit `env:` entries override `envFrom: secretRef:` for the same key. If a YAML template `{{.BitbucketWorkspace}}` renders to `""` (because no org config is set), it silently overwrites the `BITBUCKET_WORKSPACE=xxx` value from the secret. The script then sees an empty workspace and fails. Always set non-secret config via org configs so templates render the correct values.

See [Job Definitions — Secrets vs Org Configs](../06-job-definitions.md#secrets-vs-org-configs--what-goes-where) for details.

**Models are not configured here.** Claude model ids (default, `low`/`high` tiers, aliases such as `sonnet`/`opus`/`haiku`) live in one file, `ai-dev-tools/scripts/common/models.json`; no workflow or org config defines them. Override one run with `--model <alias|id>` on the `skill`, `adhoc` and `pr-audit` routes (the queen passes it as the `AiModel` parameter), or `AI_MODEL` / `AI_MODEL_TIER` on a job. Details: [ai-dev-tools configuration](https://github.com/bhatti/ai-dev-tools/blob/main/docs/configuration.md).

**Ticket skills.** `@bot sprint-ready --sprint "<name>" --dry-run` (Jira) or `@bot gh sprint-ready --milestone "<name>"` grades every ticket and reports what is missing; `@bot enrich <url|KEY>` previews acceptance criteria and a plan, `--apply` writes them. These are shortcut routes (`args_prefix`) for the generic `ai-skill` job; the report goes to Slack as a short summary with a link to the full HTML/Markdown report. The sprint report also shows story points per lane (pending, in progress, review, done), carry-over and rollover; add `--capacity <points>` to compare the open load with the team's capacity. The standup shows the same lanes per sprint and per person. Details: `ai-dev-tools/docs/ticket-readiness.md`. **Planning and deep review.** `@bot wbs <doc-url|KEY>` breaks a PRD/TRD into dependency-ordered vertical slices (ordered by the repository's `.ygs/goals.md` and status file); `@bot deep-review <pr-url>` runs the parallel-specialist review (`ygs-review-deep`), cited by engineering-principle id and checked against the project goals. Both are `args_prefix` shortcuts for `ai-skill`. **Bug reproduction.** `@bot repro <issue-url|KEY> --baseline-url <url>` runs `ygs-qa --repro`: it proves a reported bug on one baseline and answers REPRODUCED, NOT REPRODUCED or INCONCLUSIVE (a failed control case is never REPRODUCED); the report is not posted to the ticket or a PR. Details: `ai-dev-tools/docs/qa-and-flaky-skills.md`.

**More credentials for skills.** Extra variables a skill needs (the app under test for `ygs-qa`, a private registry token, ...) go into the same secret: before `--create-k8s-secret` set `QA_USERNAME` / `QA_PASSWORD` / `QA_AUTH_HEADER` (stored automatically), `BITBUCKET_APP_PASSWORD`, or list other variable names in `EXTRA_SECRET_VARS="NPM_TOKEN FOO"` (see `secret-extras.sh`). `QA_*` and the names in `SKILL_ENV_PASSTHROUGH` are forwarded to the skill's shell; platform tokens are never given to the code under test.

**Review metrics.** PR reports (`pr-risk`, `pr-audit`, `mq`, `open-prs`, `prs`, `review`) read comments, tasks, reviewers and commits through the tracker APIs with the same `GH_TOKEN` / Bitbucket credentials (no extra scope). `PR_SIGNALS=off` disables it for very large repos; `BITBUCKET_API_BASE` points the PR-metrics/context/queue Bitbucket calls at a proxy; `DIFFSTAT_WORKERS` (default 8, max 20) sets how many per-PR calls run concurrently. See [PR metrics](https://github.com/bhatti/ai-dev-tools/blob/main/docs/pr-metrics.md).

---

### GitHub AI Agent (`ai-gh-implement` + `ai-gh-issue-picker` + `ai-gh-cleanup`)

Polls GitHub for issues labeled `ai-ready`, plans and implements them with Claude Code, opens a PR, and polls until merged or abandoned.

The implement pipeline includes two enhancements:
- **Self-review**: after `implement`, Claude runs a self-review pass (`/ygs-review-pr --mode self-review`). If it returns BLOCKED (exit 2), the job pauses before creating the PR.
- **Complexity-tiered models**: `plan` writes `plan_complexity.txt` (low/medium/high); `implement` picks Haiku/Sonnet/Opus automatically.

**Deploy:**

```bash
cd docs/examples

export FORMICARY_TOKEN="<jwt>"
export GH_TOKEN="<github-pat>"
export SSH_PRIVATE_KEY="$(cat ~/.ssh/id_rsa)"

# One-time: create K8s secret and set org configs
./deploy-ai-workflows.sh \
  --create-k8s-secret \
  --set-configs \
  --gh-org YOUR_ORG \
  --gh-repo YOUR_REPO
# With auth enabled, org-based routing is automatic — no --ant-user-tag flag needed.

# Subsequent deploys (secret already exists):
./deploy-ai-workflows.sh \
  --set-configs \
  --gh-org YOUR_ORG \
  --gh-repo YOUR_REPO
```

Use `--bedrock` to route Claude through an AWS Bedrock proxy instead of the direct Anthropic API:

```bash
./deploy-ai-workflows.sh --set-configs --gh-org ORG --gh-repo REPO \
  --bedrock --bedrock-url http://ai/bedrock
```

**Create the required GitHub labels** (one-time):

```bash
./deploy-ai-workflows.sh --setup-labels --gh-org ORG --gh-repo REPO
```

**Trigger:** Add the `ai-ready` label to any issue — the picker cron runs every 5 minutes.

---

### Jira AI Agent (`ai-jira-implement` + `ai-jira-issue-picker`)

Same flow as GitHub but sources issues from Jira and commits to Bitbucket.  
Reads credentials from `~/.config/acli/config.json` automatically.

The implement pipeline includes two enhancements:
- **Self-review**: after `implement`, Claude runs a self-review pass (`/ygs-review-pr --mode self-review`). If it returns BLOCKED (exit 2), the job pauses before creating the PR.
- **Complexity-tiered models**: `plan` writes `plan_complexity.txt` (low/medium/high); `implement` picks Haiku/Sonnet/Opus automatically.

**Deploy:**

```bash
cd docs/examples

export FORMICARY_TOKEN="<jwt>"
# Credentials auto-read from ~/.config/acli/config.json
# Override any with env vars: JIRA_API_TOKEN, BITBUCKET_TOKEN, etc.

# One-time: create K8s secret and set org configs
./deploy-ai-jira-workflows.sh \
  --create-k8s-secret \
  --set-configs \
  --jira-project MYPROJ \
  --bb-workspace myworkspace \
  --bb-repo myrepo
# With auth enabled, org-based routing is automatic — no --ant-user-tag flag needed.

# Subsequent deploys (secret already exists):
./deploy-ai-jira-workflows.sh \
  --set-configs \
  --jira-project MYPROJ \
  --bb-workspace myworkspace \
  --bb-repo myrepo
```

**Trigger:** Add the `ai-ready` label to a Jira issue.

---

### AI Standup Brief — Jira (`ai-standup-jira`)

Runs every weekday at **8:00 AM**. Gathers the active sprint from Jira, open Bitbucket PRs, and recent Slack messages, then uses Claude to produce a standup brief and risk report, and posts it to Slack. The HTML report is a dashboard (headline counts, board status, a stage tracker per ticket, the needs-review queue). `@bot standup --me` runs the same job for the requesting Slack user only: the route passes the text through (`pass_through_args`, `RawArgs`) and the gather task receives it as `SLACK_MESSAGE` with the user as `SLACK_USER_TAG`; cron runs have neither and report on the whole team. Details: `ai-dev-tools/docs/dashboards.md`.

**Deploy:**

```bash
cd docs/examples

export FORMICARY_TOKEN="<jwt>"
export SLACK_BOT_TOKEN="xoxb-..."
# Jira/Bitbucket credentials auto-read from ~/.config/acli/config.json

# One-time: create K8s secret and set org configs
./deploy-ai-standup-jira.sh \
  --create-k8s-secret \
  --set-configs \
  --jira-project MYPROJ \
  --slack-channel standup

# Optional: scope the brief to specific team members
./deploy-ai-standup-jira.sh --set-configs --jira-project MYPROJ \
  --slack-channel standup --team-members "Alice,Bob,Charlie"
```

Invite the bot to the channel first: `/invite @<bot-name>` in Slack.

**Trigger manually** (before the first 8am cron fires):

```bash
curl -X POST http://localhost:7777/api/jobs/requests \
  -H "Authorization: Bearer ${FORMICARY_TOKEN}" \
  -H "Content-Type: application/json" \
  -d '{"job_type": "ai-standup-jira"}'
```

**Artifacts produced** (visible in the UI under the job run):

| File | Retention | Contents |
|------|-----------|----------|
| `signals.json` | 24h | Raw Jira/Bitbucket/Slack data |
| `standup_brief.md` | 72h | Per-person status + risks (also posted to Slack) |
| `risk_report.md` | 72h | Full ranked risk list with recommended actions |
| `standup_report.md` | 7 days | Final combined report |

---

### AI Standup Brief — GitHub (`ai-standup-gh`)

Same as above but sources issues and PRs from GitHub instead of Jira/Bitbucket.

**Deploy:**

```bash
cd docs/examples

export FORMICARY_TOKEN="<jwt>"
export GH_TOKEN="<github-pat>"
export SLACK_BOT_TOKEN="xoxb-..."

# One-time: create K8s secret and set org configs
./deploy-ai-standup-gh.sh \
  --create-k8s-secret \
  --set-configs \
  --gh-org myorg \
  --gh-repo myrepo \
  --slack-channel standup

# Subsequent deploys (secret already exists):
./deploy-ai-standup-gh.sh \
  --set-configs \
  --gh-org myorg \
  --gh-repo myrepo \
  --slack-channel standup
```

**Trigger manually:**

```bash
curl -X POST http://localhost:7777/api/jobs/requests \
  -H "Authorization: Bearer ${FORMICARY_TOKEN}" \
  -H "Content-Type: application/json" \
  -d '{"job_type": "ai-standup-gh"}'
```

---

### PR Review (`ai-gh-review` / `ai-jira-review`)

Claude reviews a PR across four domains (correctness, security, API surface, SRE), posts findings as a Slack Block Kit message with three buttons, then pauses:

- **✅ Approve** — posts `gh pr review --approve` to the PR immediately
- **🔄 Request Changes** — posts a draft review to Slack; reply `post it` to publish as-is, or reply with your edited text; Claude posts an inline file:line review to the PR (`ai-bot` prefix so `poll_pr.py` picks up replies)
- **🔍 Verify** — Claude re-reads each flagged file to remove false positives, then re-posts the Block Kit for a fresh decision

**Deploy (GitHub):**
```bash
source ~/.zshrc
cd ~/workplace/formicary/docs/examples

./deploy-ai-workflows.sh \
  --create-k8s-secret --set-configs \
  --gh-org "$GH_ORG" --gh-repo "$GH_REPO" \
  --slack-channel "$SLACK_CHANNEL" --bedrock
```

**Deploy (Jira/Bitbucket):**
```bash
./deploy-ai-jira-workflows.sh \
  --create-k8s-secret --set-configs \
  --slack-channel "$SLACK_CHANNEL" --bedrock
```

**Trigger via curl:**
```bash
curl -s -X POST "$FORMICARY_URL/api/jobs/requests" \
  -H "Authorization: Bearer $FORMICARY_TOKEN" \
  -H "Content-Type: application/json" \
  -d "{\"job_type\":\"ai-gh-review\",\"params\":{\"PRUrl\":\"https://github.com/$GH_ORG/$GH_REPO/pull/1\",\"SlackChannel\":\"$SLACK_CHANNEL\"}}"
```

**Trigger via Slack** (Slack integration built into the queen — see [Slack Integration](#slack-integration-built-into-the-queen--no-separate-pod) below):
```
@ai-agent review https://github.com/ORG/REPO/pull/1
```

**Task Context Variables** (visible on the job request dashboard after completion):

| Key | Description |
|-----|-------------|
| `SKILL` | Skill name used for the review (e.g. `ygs-review-pr`, `ygs-review-deep`) |
| `SKILL_LOADED` | `yes` if the skill's `SKILL.md` was found; `no` if fallback prompt used |
| `YGS_SKILLS_COUNT` | Number of you-got-skills skills installed in the pod |
| `YGS_SKILLS_INSTALLED` | Comma-separated list of installed skill names |
| `YGS_SKILLS_REPO_COMMIT` | Short commit hash of the cloned you-got-skills repo |
| `SKILLS_INVOKED` | Skills Claude actually called during the review; `none` if none detected |
| `FINDINGS_COUNT` | Number of findings in the review output |
| `REVIEW_VERDICT` | Final verdict (`APPROVED`, `CONCERNS`, `REJECTED`) |
| `SELECTED_MODEL` | Model ID used for the Claude invocation |

---

### Ad-hoc Skill (`ai-adhoc`)

Run any [you-got-skills](https://github.com/bhatti/you-got-skills) skill with a free-form prompt and get the result posted to a Slack thread.

```bash
curl -s -X POST "$FORMICARY_URL/api/jobs/requests" \
  -H "Authorization: Bearer $FORMICARY_TOKEN" \
  -H "Content-Type: application/json" \
  -d "{\"job_type\":\"ai-adhoc\",\"params\":{\"Skill\":\"ygs-standup\",\"Prompt\":\"summarize open PRs\",\"SlackChannel\":\"$SLACK_CHANNEL\"}}"
```

Via Slack:
```
@ai-agent standup
@ai-agent risk
```

Deployed automatically by both `deploy-ai-workflows.sh` and `deploy-ai-jira-workflows.sh`.

---

### PR Audit (`ai-gh-pr-audit` / `ai-jira-pr-audit`)

Analyzes the last N pull requests for spec/design/skills gaps, then creates a skill-improvement PR with fixes. The pipeline runs: `audit-prs` (analyze PRs) -> `plan-skill-updates` -> `create-skill-pr` (open improvement PR) -> `poll-pr` (wait for merge/close).

Besides the gap findings, the audit **learns from review comments**: a review-learnings pass classifies the substantive human comments by category (architecture, security, SRE, testing, API compatibility, correctness, performance, style, spec) and keeps each rule *with its reason* and trigger. The result is `review_learnings.md` and, in the improvement PR, a modular `review-knowledge` skill in the audited repo (`.claude/skills/review-knowledge/`: an index, one short checklist per category, and with `--reviewers` one profile per reviewer). Existing items are never rewritten, only new ones are added.

**Deploy (GitHub):**
```bash
cd docs/examples

./deploy-ai-workflows.sh \
  --create-k8s-secret --set-configs \
  --gh-org YOUR_ORG --gh-repo YOUR_REPO
```

**Deploy (Jira/Bitbucket):**
```bash
cd docs/examples

./deploy-ai-jira-workflows.sh \
  --create-k8s-secret --set-configs \
  --jira-project MYPROJ \
  --bb-workspace myworkspace --bb-repo myrepo
```

**Trigger via curl:**
```bash
curl -s -X POST "$FORMICARY_URL/api/jobs/requests" \
  -H "Authorization: Bearer $FORMICARY_TOKEN" \
  -H "Content-Type: application/json" \
  -d "{\"job_type\":\"ai-gh-pr-audit\",\"params\":{\"SlackChannel\":\"$SLACK_CHANNEL\"}}"
```

**Trigger via Slack:**
```
@ai-agent pr-audit
@ai-agent pr-audit https://github.com/ORG/REPO
@ai-agent pr-audit https://github.com/ORG/REPO/pull/123
@ai-agent pr-audit https://bitbucket.org/WS/REPO/pull-requests/456 --model opus-5

# Team filtering is OFF unless --team is given (org-config defaults for team/board are ignored by the audit)
@ai-agent pr-audit --team                          # your default Jira team, looked up from your Slack e-mail (Jira only; nothing is filtered if it cannot be found)
@ai-agent pr-audit --team "Platform Team"  # a Jira team; quote names with spaces
@ai-agent pr-audit --team alice,bob               # scope to PRs by these GitHub logins/Jira display names
@ai-agent pr-audit --milestone sprint-5            # GitHub: scope to milestone
@ai-agent pr-audit --n-prs 40                      # max PRs to analyze (default NPrs = 50)
@ai-agent pr-audit https://github.com/ORG/REPO --reviewers alice,bob --n-prs 40 --dry-run   # flags in any order; learn what these senior reviewers look for (see below)
@ai-agent pr-audit --reviewers alice --dry-run     # same, but create no PR: reports + would-be files only
@ai-agent pr-audit --board <id>                    # Jira: scope to active sprint of board (numeric ID)
@ai-agent pr-audit --board                         # Jira: use JIRA_BOARDS org config (no ID needed)
@ai-agent pr-audit https://company.atlassian.net/.../boards/<id>   # Jira board URL also works
```

When PR URLs are included in the Slack message, the audit fetches only those specific PRs instead of the last N. Model and focus can also be overridden inline: `audit last 30 prs focus skills --model opus-5`.

**`--reviewers a,b`** narrows the audit to PRs those people reviewed (commented, approved or were assigned) and learns what they look for. Each name is resolved to people first: on Bitbucket against the workspace members (exact name or id; otherwise first or last name, nickname, initials, accents ignored), so `CJ` finds Casey Jordan, `JB` finds Joaquín Bravo and `pat` finds every Pat; on GitHub names are logins. The report shows who each name matched, and a name that matches nobody is listed as not found. **If none of the names match anyone, the audit is not narrowed**: the run succeeds, shows learnings from all reviewers, and says so in the report and the Slack line. Filtering happens on the tracker, so only matching PRs are fetched and enriched: GitHub uses search qualifiers per login (`reviewed-by:`, `commenter:`, author excluded); Bitbucket uses a BBQL query on the resolved people's assigned-reviewer ids and, only if that yields fewer than `--n-prs`, also scans PRs that have comments (bounded) to find commenters. Rate limits (429) and 5xx are retried with backoff. Their comments are given to the model in full (up to 4000 characters each) and a profile ("what X looks for") is written for each. Only what the requested reviewers said reaches the report and the knowledge base. The reviewers filter is applied on top of any configured Jira scope (`JIRA_BOARDS` / `JIRA_SPACE` / `--filter`), so PRs outside that scope do not count. Debug from the job page: task context shows `PR_AUDIT_REVIEWERS_MATCHED` / `_UNMATCHED` / `PR_AUDIT_REVIEWER_PRS`, and the log shows `reviewer 'CJ' -> Casey Jordan`.

**Changelog & Blast Radius** (always on; `--no-changelog` skips it, `--breaking-diffs N` sets how many of the riskiest PRs get their diff read, default 60): a section at the end of the report, plus `reports/changelog.{md,html,json}` and `reports/blast_radius.{md,html}`. The **High-risk changes** table lists every high/medium-risk PR with what is changing, the APIs/config it touches, what may break, who depends on it and specific tests (risk comes from evidence: sensitive source areas, migrations, breaking signals, consumers, size without tests, thin review; tests/docs/lock files do not count). Teams are the **Jira Eng Scrum Team** of the linked issue (else the author's team, else code owners). The review learnings and the changelog run as their own model runs (`MaxTurnsLearnings`, `MaxTurnsChangelog`). The changelog covers every audited PR, grouped into themes with a one-line summary and a link per PR (dependency bumps, tests, docs and CI are only counted); breaking-change candidates say in plain language what may break, with confidence, affected teams and what to do. Blast radius is a separate table per owning team (CODEOWNERS from the audited repo, else a `team/` label, else the top-level directory; a PR counts for the team owning most of its files) with its notable changes, plus tests each team can run; auth, billing, security and SRE changes are always high. `review_learnings.{md,html}` is written on every run, with or without `--reviewers`. Candidates come from diff heuristics (removed/renumbered fields, removed enum values and routes, new required properties, destructive migrations, changed defaults/limits), declared breaking changes (`feat!:`, `BREAKING CHANGE`, labels) and a model's judgement; they are a review aid, not a gate. Ownership and consumers reflect the checked-out branch, not the merge commit.

**`--dry-run`** runs the whole pipeline (audit, plan, files) but creates no branch, push or PR. Artifacts: `reports/review_learnings.md`, `reports/skill_update_plan.md`, and `reports/dry_run/` (`files/` = the exact tree that would be committed, `pr_body.md`, `diff.patch`, `files.txt`). The Slack digest says "dry run"; `poll-pr` is skipped because no PR exists.

**Artifacts (`reports/`, md + html where listed):** `pr_audit_report`, `review_learnings` (what reviewers look for, by category, plus per-reviewer profiles; `.json` too), `skill_update_plan`, `skill_updates_report` (every skill/knowledge file created or updated, with full content; written in dry-run and normal mode, the PR link is added when one exists), `skill_improvements.json`, `run_options.json` (flags handed to the later tasks, which run in separate pods). The comment budget per audit grows with `PrAuditContextChars` (default 250000 characters, 400000 with `--reviewers`).

**Team filtering is opt-in per run.** Nothing is scoped to a team unless the Slack text has `--team`: the org-config defaults `JiraSpace`/`TeamId`, `JiraBoards` and `PrAuditTeamMembers` are shared with standup and are ignored by the audit. `--team` alone means *your* default team (the team on the Jira issues recently assigned to the person who ran the command, found by their Slack e-mail; without a Slack user, e.g. an API run, the Jira credentials' account is used and the log says so). If it cannot be determined, no filter is applied and the log says why (it never guesses another person's team). `--team Name` / `--team "Two Words"` filters by that Jira team (on GitHub: a label); `--team a,b` filters PRs authored or reviewed by those logins/display names. `--board [id]` is a board filter and never implies a team; `--milestone` and `--filter` are explicit flags and unaffected. When a Jira board ID is given, the active sprint's assignees are resolved automatically and used as the team filter.

**Key job variables:**

| Variable | Default | Description |
|----------|---------|-------------|
| `NPrs` | `50` | Number of PRs to analyze (ignored when `PrUrls` is set) |
| `PrAuditFocus` | `all` | Focus: all, spec, design, skills, testing, process |
| `PrUrls` | `""` | Optional: space/comma-separated PR URLs to audit specific PRs instead of last N |
| `PrAuditTeamMembers` | `""` | GitHub logins or Jira display names to filter PRs (comma-separated) |
| `PrAuditGhMilestone` | `""` | GitHub milestone name/number to scope PRs (GH only) |
| `GHMilestone` | `""` | `ai-standup-gh` only: the milestone that is the sprint; its closed issues count as done in the story-point totals (`deploy-ai-standup-gh.sh --gh-milestone`) |
| `PrAuditJiraBoards` | `""` | Jira board IDs to resolve active-sprint team filter (Jira only) |
| `MaxTurnsAudit` | `120` | Max Claude turns for audit |
| `MaxPrAuditSize` | `10485760` | Max bytes of code to analyze (10MB) |
| `PollInterval` | `120` | Seconds between poll-pr checks |

---

### PR Resync (`ai-resync-prs`)

Merges the base branch into each of your open PRs, verifies diff integrity (before/after snapshot within 5% threshold), and pushes if clean. Reports per-PR status: synced, up-to-date, conflict, or error — with diff lines, CI status, and reviewer health.

**Safety guarantees:**
- Author guard in auto-discover mode: only processes PRs authored by the current user
- Explicit PR URLs/numbers bypass the author guard (you're targeting those PRs intentionally)
- Snapshot diff before AND after merge — aborts if file set changes or diff grows/shrinks >5%
- `git merge --abort` on conflict; `git reset --hard` on diff mismatch — never pushes bad state
- `--dry-run` runs the full check and produces the report but never pushes

**Deploy:**
```bash
cd docs/examples
./deploy-ai-workflows.sh --create-k8s-secret --set-configs
```

**Trigger via Slack:**
```
@ai-agent resync-prs                                       # auto-discover your open PRs, resync all
@ai-agent resync-prs --dry-run                            # dry-run: report what would change
@ai-agent resync-prs https://github.com/ORG/REPO/pull/42  # resync specific PR by URL
@ai-agent resync-prs 42 101 --dry-run                     # resync specific PRs by number
@ai-agent resync-prs --tracker jira                        # force Bitbucket tracker
@ai-agent sync-prs                                         # alias
```

**Trigger via curl:**
```bash
curl -s -X POST "$FORMICARY_URL/api/jobs/requests" \
  -H "Authorization: Bearer $FORMICARY_TOKEN" \
  -H "Content-Type: application/json" \
  -d "{\"job_type\":\"ai-resync-prs\",\"params\":{\"SlackMessage\":\"resync-prs --dry-run\",\"SlackChannel\":\"$SLACK_CHANNEL\"}}"
```

**Key job variables:**

| Variable | Default | Description |
|----------|---------|-------------|
| `DryRun` | `false` | `true` = verify but never push |
| `RepoUrl` | `""` | Optional repo URL override |
| `DefaultTracker` | `""` | `github` or `jira` (auto-detected from URLs if omitted) |

**Pipeline:** `resync-prs` → `post-resync-prs` → `done` (failures route to `notify-error`)

**Artifacts (72h):**

| File | Description |
|------|-------------|
| `reports/resync_prs_report.md` | Full Markdown report |
| `reports/resync_prs_report.html` | Rendered HTML (opened from Slack artifact link) |
| `reports/resync_prs_summary.json` | Structured per-PR results |

---

### Merge Queue Workflows

Scope-aware merge queue for agent-scale PR throughput. Pairs test-impact analysis (run only affected tests) with parallel scope lanes.

| Job | Purpose | Trigger |
|-----|---------|---------|
| `ai-scope-router` | Classify PR blast radius, compute risk tier, label by scope (not routed from Slack: `@bot scope` runs `ai-pr-risk`) | job API |
| `ai-pr-risk` | Read-only AI PR risk review: risk score, blast radius, findings, one metrics table — no PR changes | `@bot pr-risk <pr-url>` (alias `@bot scope <pr-url>`) |
| `ai-parallel-test` | Test-impact analysis → fan-out parallel test shards (4 CPU cores, 16G per shard) | `@bot parallel-test <pr-or-branch> [--repo <url>] [--branch <name>]` |
| `ai-merge-queue` | Cron: collect ready PRs, group by scope, launch lane jobs | `@bot merge-queue` or cron `*/3 * * * *` |
| `ai-mq-lane` | Per-scope lane: speculative batch → scoped CI → bisect on failure → merge | Forked by ai-merge-queue |
| `ai-contract-test` | API contract validation + mutation testing via api-mock-service | `@bot contract-test <pr> [--service <image>]` |

**Deploy:**
```bash
./deploy-ai-workflows.sh --create-k8s-secret --set-configs
```

All 6 jobs are included in the unified deploy script. Backing scripts live in `ai-dev-tools/scripts/mq/`.

---

### Variable Precedence (important)

Formicary resolves `{{.VarName}}` in this order — highest wins:

```
job submission params  >  org configs  >  user configs  >  job_variables (YAML defaults)
```

`job_variables` in the YAML are **defaults only**. Set them to safe fallback values.
Use org configs (`--set-configs`) or job params to override per environment.

**Example:** `BitbucketRepoBranch: "main"` in the YAML is the fallback. Setting org config `BitbucketRepoBranch=release/4.20` overrides it for every job in that org — no YAML change needed.

**Do NOT** remove variables from the environment section to work around this — the override chain is intentional.

---

**Key job variables** (configure via org configs or per-job params):

| Variable | Default | Description |
|----------|---------|-------------|
| `MaxTurnsAdhoc` | `50` | Max Claude turns; cap per skill to keep runtime predictable |
| `MaxClaudeProcessTimeout` | `1350` | Kill Claude process after N seconds (task timeout is 1500s = 25m; buffer is 150s) |
| `GitHubOrg` | `""` | GitHub org — forwarded to the skill as `$GH_ORG` |
| `GitHubRepo` | `""` | GitHub repo — forwarded to the skill as `$GH_REPO` |
| `ExtraSkillsRepos` | `""` | Extra skill repos to install (comma-separated URLs or `skills-cli:org/repo`) |
| `CodebaseRepoUrl` | `""` | Optional: shallow-clone a repo into `/workspace/repo` before the skill runs |
| `BitbucketRepoBranch` | `"main"` | Default branch for Bitbucket repos (override via org config, e.g. `release/4.20`) |
| `GitHubRepoBranch` | `"main"` | Default branch for GitHub repos (typically `main`) |

**Why `MaxClaudeProcessTimeout` matters:** without it, the Claude CLI process runs until the task timeout fires (25 minutes), with no graceful shutdown. Setting it to `task_timeout - 150s` lets Claude finish its current turn and write the status JSON before the container is killed.

---

### Slack Integration (built into the queen — no separate pod)

Slack Socket Mode is built directly into the Formicary queen. There is no separate router pod or Python process — the queen listens on an outbound WebSocket and dispatches @mentions as jobs.

**How it works:**
1. You @mention the bot in a Slack channel
2. The queen maps the verb to a job type and extracts any trailing text as a `Prompt` param
3. A job container (ai-dev-tools) runs the AI logic using you-got-skills formatting
4. The output is posted back to the same Slack thread

Formicary is a thin passthrough — it never builds prompts, invokes skills, or formats output. All AI logic lives in the job container.

---

#### One-time Slack app setup

See [full guide with screenshots](https://github.com/bhatti/ai-dev-tools/blob/main/docs/slack-setup.md). Quick summary:

1. **Socket Mode** → enable → **Generate an app-level token** → add `connections:write` scope → copy `xapp-...` → `SLACK_APP_TOKEN`
2. **OAuth & Permissions → Bot Token Scopes** → add exactly these 9 scopes:

   | Scope | Purpose |
   |-------|---------|
   | `app_mentions:read` | Receive @bot mentions in channels |
   | `channels:history` | Read public channel messages |
   | `channels:read` | List public channels |
   | `chat:write` | Post messages and replies |
   | `groups:history` | Read private channel messages |
   | `groups:read` | List private channels |
   | `im:history` | Read DMs (for `setup <token>` registration) |
   | `im:write` | Reply to DMs (required to confirm registration) |
   | `users:read` | Look up user info |

3. **Event Subscriptions** → enable → **Subscribe to bot events** → add both:
   - `app_mention` — @bot mentions in channels
   - `message.im` — DMs for `setup <token>` registration
   → Save Changes

4. **Interactivity & Shortcuts** → enable (required for Block Kit Approve/Request Changes buttons)
5. **Install App** → Install to Workspace → copy `xoxb-...` → `SLACK_BOT_TOKEN`
   > If your workspace requires admin approval, click **Request to install** and have the workspace admin approve at: Slack → Settings & administration → Manage apps → Requests
6. In Slack: `/invite @<your-bot-name>`

To find your bot's name: `curl -s "https://slack.com/api/auth.test" -H "Authorization: Bearer $SLACK_BOT_TOKEN" | python3 -c "import json,sys; print('@'+json.load(sys.stdin)['user'])"`

---

#### Admin deploy (one-time per cluster)

```bash
source ~/.zshrc   # loads SLACK_BOT_TOKEN, SLACK_APP_TOKEN, SLACK_SIGNING_SECRET, etc.

# Local Docker Desktop k8s:
./scripts/deploy-formicary.sh

# EC2 k3s (kubectl tunneled over SSH — port 6443 not open externally):
./scripts/deploy-formicary.sh --queen-ip YOUR_QUEEN_IP
./scripts/deploy-formicary.sh --queen-ip YOUR_QUEEN_IP --queen-ssh-key ~/path/to/key.pem

# All-in-one (leader + embedded ant, good for single-node):
./scripts/deploy-formicary.sh --all-in-one
```

Reads from environment (never CLI flags):

```
COMMON_AUTH_JWT_SECRET            (required)
COMMON_AUTH_GOOGLE_CLIENT_ID      (optional)
COMMON_AUTH_GOOGLE_CLIENT_SECRET  (optional)
SLACK_BOT_TOKEN                   (optional — omit to disable Slack)
SLACK_APP_TOKEN                   (optional — omit to disable Slack)
SLACK_SIGNING_SECRET              (optional)
```

**Verify the queen connected:**
```bash
# Local:
kubectl logs -l app=formicary --tail=30 | grep -i slack

# EC2:
./scripts/deploy-formicary.sh --queen-ip YOUR_QUEEN_IP --logs
# Expected: "Slack Socket Mode starting" then "connected to Slack"
```

---

#### Per-user registration (each developer, one-time)

Each developer registers their personal Formicary API token with the bot so their jobs run on their ant worker under their credentials:

```bash
# Step 1: connect your local Kubernetes cluster as an ant worker
source ~/.zshrc   # loads FORMICARY_URL, FORMICARY_TOKEN, etc. (the script also autodetects them from ~/.zshrc)

./scripts/setup-ant-worker.sh \
  --server "$FORMICARY_URL" \
  --token "$FORMICARY_TOKEN"
# Your ant registers with pod_label user=$USER — jobs route to your machine, not teammates'

# Queen behind a valid TLS certificate and/or artifacts in S3? Add optional overrides to ~/.zshrc
# (ANT_TLS_SKIP_VERIFY, ANT_S3_ENDPOINT, ANT_S3_USE_SSL, ANT_S3_BUCKET, ...), then preview with --dry-run.
# See docs/ant-worker-setup.md#connecting-to-a-queen-behind-a-real-certificate-or-external-s3

# Step 2: upload your workflow YAMLs and set your org configs
./scripts/setup-user-creds.sh                   # auto-detect tracker from env
./scripts/setup-user-creds.sh --tracker jira    # Jira + Bitbucket
./scripts/setup-user-creds.sh --tracker github  # GitHub
# setup-user-creds.sh calls deploy-ai-workflows.sh (or deploy-ai-jira-workflows.sh)
# with --create-k8s-secret --set-configs (org routing is automatic when auth is enabled)

# Step 3: register your token with the bot in Slack
# Open a DM to your bot and type:
#   setup <your-formicary-token>
# The bot confirms registration and deletes your DM so the token is not stored in chat.
# Get your token at: https://<formicary-host>/dashboard/users/tokens
```

**Invite the bot to your channel — mandatory:**
```
/invite @<your-bot-name>
```

---

#### Supported commands

Mention the bot in any channel it has been invited to:

| Command | What it does | Workflow |
|---------|-------------|---------|
| `@bot help` | List all available commands | — |
| `@bot standup` | Compact daily brief: board status, per-person status, risks, discussion | `ai-standup-jira` / `ai-standup-gh` |
| `@bot status` | Same as standup | `ai-standup-jira` |
| `@bot risk` / `@bot risks` | Ranked sprint risks: stale work, PR bottlenecks, dependency chains | `ai-adhoc` |
| `@bot prs [--reviewing] [--me]` | The active sprint's PRs (bot PRs that name a sprint ticket included), grouped by status and sorted by age; `--reviewing` adds your recently active (14 days, non-draft) review PRs; `--me` = only PRs you wrote or review | `ai-adhoc` |
| `@bot open prs` / `@bot open-prs` / `@bot pr dashboard` | Full open-PR dashboard with risk tiers, CI, blast radius, age, reviewer health | `ai-open-prs` |
| `@bot review queue` | Same as prs | `ai-adhoc` |
| `@bot resync-prs` / `@bot sync-prs` | Merge base into your open PRs, verify diff, push if clean. `--dry-run` to report without pushing | `ai-resync-prs` |
| `@bot resync-prs <pr-url\|#>` | Resync a specific PR by URL or number (bypasses author guard) | `ai-resync-prs` |
| `@bot pr comments <url>` | All comments, inline feedback, and open tasks for a PR | `ai-adhoc` |
| `@bot review <github-pr-url>` | Full PR review: correctness, security, API, SRE | `ai-gh-review` |
| `@bot review <bitbucket-pr-url>` | Same for Bitbucket | `ai-jira-review` |
| `@bot security review <pr-url>` | OWASP-style security audit | `ai-gh-review` |
| `@bot sre review <pr-url>` | Failure mode and operational risk review | `ai-gh-review` |
| `@bot implement PROJ-123` | Implement a Jira issue end-to-end | `ai-jira-implement` |
| `@bot implement 42` | Implement a GitHub issue end-to-end | `ai-gh-implement` |
| `@bot jira query <keywords>` | Search Jira issues by keyword | `ai-jira-query` |
| `@bot search jira <keywords>` | Same as jira query | `ai-jira-query` |
| `@bot jira-analyze PROJ-1,PROJ-2` | Analyze and summarize a set of Jira issues | `ai-jira-query` (Mode=analyze) |
| `@bot gh-query <keywords>` | Search GitHub issues by keyword | `ai-jira-query` (DefaultTracker=github) |
| `@bot gh-analyze #123,#456` | Analyze GitHub issues for root cause and fixes | `ai-jira-query` (Mode=analyze, DefaultTracker=github) |
| `@bot doctor` | Connectivity check against all configured services | `ai-connectivity-check` |
| `@bot pr-audit` | Analyze last N PRs for spec/design/skills gaps, create skill-improvement PR | `ai-gh-pr-audit` / `ai-jira-pr-audit` |
| `@bot pr-audit <repo-url>` | PR audit on a specific repo | `ai-gh-pr-audit` / `ai-jira-pr-audit` |
| `@bot pr-audit <pr-url> [<pr-url2> ...]` | Audit specific PRs by URL (auto-detects GH vs BB) | `ai-gh-pr-audit` / `ai-jira-pr-audit` |
| `@bot pr-audit ... --model <model-id>` | Override AI model for this audit run | `ai-gh-pr-audit` / `ai-jira-pr-audit` |
| `@bot pr-audit --reviewers a,b [--n-prs N]` | Learn what these reviewers look for; writes review learnings and a `review-knowledge` skill | `ai-gh-pr-audit` / `ai-jira-pr-audit` |
| `@bot pr-audit ... --dry-run` | Produce all reports and the would-be files as artifacts; create no PR | `ai-gh-pr-audit` / `ai-jira-pr-audit` |
| `@bot pr-risk <pr-url>` / `@bot scope <pr-url>` | PR risk review: blast radius, risk tier, findings, metrics | `ai-pr-risk` |
| `@bot merge-queue` | Run scope-aware merge queue: collect ready PRs, group by scope, parallel lanes | `ai-merge-queue` |
| `@bot parallel-test <pr-number>` | Test-impact analysis + parallel shard execution | `ai-parallel-test` |
| `@bot contract-test <pr-number> [--service <image>]` | API contract + mutation testing via api-mock-service | `ai-contract-test` |
| `@bot adhoc <free-form prompt>` | Run any you-got-skills skill with a free-form prompt | `ai-adhoc` |

Replace `@bot` with your bot's actual name (find it with `curl -s https://slack.com/api/auth.test -H "Authorization: Bearer $SLACK_BOT_TOKEN" | python3 -m json.tool | grep '"user"'`).

Thread replies on a paused job resume it — no button required.

> **If @mention does nothing**, run this diagnostic:
> ```bash
> # 1. Confirm bot identity and that the token is valid
> curl -s https://slack.com/api/auth.test \
>   -H "Authorization: Bearer $SLACK_BOT_TOKEN" | python3 -m json.tool
>
> # 2. Confirm bot is in the channel — empty output = not invited
> curl -s "https://slack.com/api/conversations.list?types=public_channel,private_channel&limit=200" \
>   -H "Authorization: Bearer $SLACK_BOT_TOKEN" | python3 -c "
> import json,sys
> data=json.load(sys.stdin)
> for c in data.get('channels',[]):
>     if c.get('is_member'): print(c['name'], c['id'])
> "
> ```
> Required scopes: `app_mentions:read`, `channels:history`, `channels:read`, `chat:write`,
> `groups:history`, `groups:read`, `im:history`, `im:write`, `users:read`
>
> Required events: `app_mention`, `message.im`
>
> If any are missing: add them in OAuth & Permissions / Event Subscriptions, then reinstall the app.
> If reinstall requires admin approval: Slack → Settings & administration → Manage apps → Requests.

---

#### Adding custom commands

Slack routes are configured via the admin API (`/api/v1/configs` with `kind=JSON`, `name=SlackRoutes`). The deploy scripts handle this with `--set-slack-routes`. Each route maps one or more trigger words to a job type and an optional variable binding:

```json
[
  {"triggers": ["standup", "status"], "job_type": "ai-standup-jira", "description": "Daily standup"},
  {"triggers": ["review"], "job_type": "ai-gh-review", "id_var": "PRUrl", "description": "Review a PR"},
  {"triggers": ["implement"], "job_type": "ai-jira-implement", "id_var": "JiraIssueKey", "description": "Implement a Jira issue"},
  {"triggers": ["security review"], "job_type": "ai-gh-review", "id_var": "PRUrl",
   "params": {"Skill": "ygs-security-review"}, "description": "Security audit a PR"}
]
```

**Field reference:**

| Field | Required | Description |
|-------|----------|-------------|
| `triggers` | yes | List of trigger phrases (matched against first word(s) of mention) |
| `job_type` | yes | Formicary job type to submit |
| `description` | yes | Shown in `@bot help` output |
| `id_var` | no | Job param name to receive the trailing text (e.g. `PRUrl`, `JiraIssueKey`) |
| `params` | no | Static params merged into every job submission (e.g. `{"Skill": "ygs-security-review"}`) |

**Important:** `SlackRouteConfig` uses `json:` struct tags — all field names are snake_case in the JSON payload (`job_type`, `id_var`, not `JobType`, `IdVar`). The deploy scripts use the correct casing.

**Upload routes:**
```bash
cd docs/examples
./deploy-ai-workflows.sh --set-configs --set-slack-routes --gh-org ORG --gh-repo REPO
# or for Jira:
./deploy-ai-jira-workflows.sh --set-configs --set-slack-routes
```

**View routes in the UI:** `https://<formicary-host>/dashboard/slack/routes` (requires Admin role)

**YAML config also works** (static config, no admin API needed):
```yaml
slack:
  routes:
    - triggers: ["standup", "status"]
      job_type: ai-standup-jira
      description: "Daily standup brief from Jira"
```
The trailing text after the trigger is bound to `id_var` (if set) or discarded — Formicary never reads or transforms the content.

---

## Deploy Script Reference

### Admin scripts (once per cluster)

| Script | What it does |
|--------|-------------|
| `../../scripts/deploy-formicary.sh` | Deploy/update the Formicary queen (auth + Slack secrets, k8s manifest) |

### Per-user scripts (once per developer)

| Script | What it does |
|--------|-------------|
| `../../scripts/setup-user-creds.sh` | Upload workflow YAMLs + push org configs for a developer |
| `deploy-ai-workflows.sh` | Upload GitHub workflow YAMLs (called by setup-user-creds.sh) |
| `deploy-ai-jira-workflows.sh` | Upload Jira workflow YAMLs (called by setup-user-creds.sh) |
| `deploy-ai-standup-jira.sh` | Upload `ai-standup-jira` YAML only | 
| `deploy-ai-standup-gh.sh` | Upload `ai-standup-gh` YAML only |

Workflow deploy scripts (`deploy-ai-workflows.sh`, `deploy-ai-jira-workflows.sh`, etc.) support:

```
--server URL           Formicary queen URL (default: http://localhost:7777)
--create-k8s-secret    Create/update the 'ai-dev-credentials' K8s secret from env vars
--set-configs          Push non-secret org configs to the server (requires FORMICARY_TOKEN)
--bedrock              Route Claude through AWS Bedrock proxy
--bedrock-url URL      Bedrock proxy URL (default: http://ai/bedrock)
--help                 Show usage
```

`setup-user-creds.sh` supports:

```
--server URL           Formicary queen URL (default: value of $FORMICARY_URL)
--tracker jira|github  Override auto-detected tracker
```

Credentials go in the `ai-dev-credentials` Kubernetes secret (via `--create-k8s-secret`). Non-secret config is pushed via `--set-configs`. Secrets are **always** passed via environment variables, never CLI flags:

```bash
FORMICARY_TOKEN        # Formicary JWT (from Profile → API Token in the UI)
GH_TOKEN               # GitHub PAT (also GITHUB_TOKEN)
JIRA_API_TOKEN         # Jira API token
BITBUCKET_TOKEN        # Bitbucket app password
SLACK_BOT_TOKEN        # Slack bot token (xoxb-...) — for Slack integration
SLACK_APP_TOKEN        # Slack app-level token (xapp-...) — for Socket Mode
SLACK_SIGNING_SECRET   # Slack signing secret — for request verification
ANTHROPIC_API_KEY      # Anthropic API key (optional when using Bedrock)
SSH_PRIVATE_KEY        # SSH key for git push (AI agent workflows)
```

---

## Other Example Workflows

| File | Description |
|------|-------------|
| `hello_world.yaml` | Minimal shell job |
| `hello_world_scheduled.yaml` | Cron-triggered shell job |
| `go-build-ci.yaml` | Go build, test, and lint CI |
| `python-ci.yaml` | Python CI with pytest |
| `maven-build.yaml` | Java/Maven build |
| `parallel-video-encoding.yaml` | Fan-out video transcoding |
| `etl-stock-job.yaml` | ETL pipeline with HTTP data source |
| `approval-unanimous.yaml` | Multi-party approval gate |
| `trivy-scan-job.yaml` | Container security scan |
| `dind-job.yaml` | Docker-in-Docker build |
| `sensor-job.yaml` | Event-driven sensor trigger |

Upload any YAML directly:

```bash
curl -X POST http://localhost:7777/api/jobs/definitions \
  -H "Authorization: Bearer ${FORMICARY_TOKEN}" \
  -H "Content-Type: application/yaml" \
  --data-binary @hello_world.yaml
```

Trigger it:

```bash
curl -X POST http://localhost:7777/api/jobs/requests \
  -H "Authorization: Bearer ${FORMICARY_TOKEN}" \
  -H "Content-Type: application/json" \
  -d '{"job_type": "hello_world"}'
```

---

## Testing AI Workflows

### Prerequisites for testing

```bash
source ~/.zshrc   # loads FORMICARY_TOKEN, FORMICARY_URL, SLACK_CHANNEL, etc.
export BASE="${FORMICARY_URL:-http://localhost:7777}"

# Confirm server is up
curl -s "$BASE/api/health" | python3 -m json.tool

# Confirm port-forward is active (Kubernetes)
kubectl port-forward svc/formicary 7777:7777 -n default &
```

---

### Test standup (Jira)

The standup is a cron job. A PENDING slot is created automatically when the job definition is registered. Trigger it manually by finding and firing that slot.

**Check for a PENDING slot:**
```bash
curl -s "$BASE/api/v1/jobs/requests?job_type=ai-standup-jira&job_state=WAITING&pageSize=5" \
  -H "Authorization: Bearer $FORMICARY_TOKEN" | python3 -c "
import json,sys
d=json.load(sys.stdin)
items = d if isinstance(d,list) else (d.get('records') or d.get('Records') or [])
print(f'{len(items)} WAITING slot(s)')
for j in items:
    print(f'  id={j[\"id\"]} cron_triggered={j.get(\"cron_triggered\")}')
"
```

**Trigger the PENDING slot** (sends output to your Slack channel):
```bash
cd /path/to/ai-dev-tools
python3 -c "
import os, sys
sys.path.insert(0, '.')
from scripts.slack.formicary_client import FormicaryClient
c = FormicaryClient(base_url=os.environ['FORMICARY_URL'], token=os.environ['FORMICARY_TOKEN'])
result = c.trigger_pending_or_submit('ai-standup-jira', {
    'SlackChannel': os.environ['SLACK_CHANNEL'],
    'SlackThreadTs': '',
})
print(result)
"
```

Expected outcomes:

| `result` contains | Meaning |
|---|---|
| `id` | Triggered — check the job at `http://localhost:7777/dashboard/jobs/requests/{id}` |
| `_already_executing: True` | A standup is already running — wait for it to finish |
| `_no_cron_slot: True` | No slot exists — redeploy to recreate it (see below) |

**If `_no_cron_slot`** — the cron slot was consumed or cancelled without a replacement being created. Redeploy to fix:
```bash
cd docs/examples
./deploy-ai-jira-workflows.sh --set-configs   # re-registers the job, recreates PENDING slot
```

**Watch job progress:**
```bash
JOB_ID=<id from above>
curl -s "$BASE/api/v1/jobs/requests/$JOB_ID" \
  -H "Authorization: Bearer $FORMICARY_TOKEN" | python3 -c "
import json,sys; d=json.load(sys.stdin)
jr=d.get('job_request',d)
print('state:', jr.get('job_state'))
print('error:', jr.get('error_message',''))
"
```

---

### Test standup (GitHub)

Same as above, but use `job_type=ai-standup-gh` and `DEFAULT_TRACKER=github`. Deploy with `deploy-ai-standup-gh.sh`.

---

### Test PR queue

The PR queue is triggered ad-hoc (not cron). It gathers sprint PRs from Jira's dev-status API and posts a formatted table to Slack.

**Trigger via curl:**
```bash
curl -s -X POST "$BASE/api/v1/jobs/requests" \
  -H "Authorization: Bearer $FORMICARY_TOKEN" \
  -H "Content-Type: application/json" \
  -d "{
    \"job_type\": \"ai-adhoc\",
    \"params\": {
      \"Skill\": \"ygs-pr-queue\",
      \"Prompt\": \"\",
      \"SlackChannel\": \"$SLACK_CHANNEL\",
      \"SlackThreadTs\": \"\",
      \"DefaultTracker\": \"jira\"
    }
  }" | python3 -c "import json,sys; d=json.load(sys.stdin); print('id:', d.get('job_request',d).get('id'))"
```

**Test the gather step locally** (no Kubernetes needed):
```bash
cd /path/to/ai-dev-tools

JIRA_BASE_URL="$JIRA_BASE_URL" \
JIRA_EMAIL="$JIRA_EMAIL" \
JIRA_API_TOKEN="$JIRA_API_TOKEN" \
JIRA_PROJECT="$JIRA_PROJECT" \
BITBUCKET_WORKSPACE="$BITBUCKET_WORKSPACE" \
BITBUCKET_REPO="$BITBUCKET_REPO" \
BITBUCKET_USERNAME="$BITBUCKET_USERNAME" \
BITBUCKET_TOKEN="$BITBUCKET_TOKEN" \
DEFAULT_TRACKER="jira" \
WORKSPACE_DIR="/tmp/pr_queue_test" \
python3 -m scripts.standup.gather_pr_queue

# Inspect the result
cat /tmp/pr_queue_test/pr_queue.json | python3 -m json.tool | head -40
```

Expected: `pr_count` > 0 and each PR entry has `jira_key`, `url`, `approved_by`, `reviewers`.

---

### Test PR resync

**Dry-run (safe — never pushes):**
```bash
curl -s -X POST "$BASE/api/v1/jobs/requests" \
  -H "Authorization: Bearer $FORMICARY_TOKEN" \
  -H "Content-Type: application/json" \
  -d "{\"job_type\":\"ai-resync-prs\",\"params\":{\"SlackMessage\":\"resync-prs --dry-run\",\"SlackChannel\":\"$SLACK_CHANNEL\",\"DryRun\":true}}" \
  | python3 -c "import json,sys; print('id:', json.load(sys.stdin).get('job_request',{}).get('id'))"
```

**Resync all your open PRs (live — pushes if clean):**
```bash
curl -s -X POST "$BASE/api/v1/jobs/requests" \
  -H "Authorization: Bearer $FORMICARY_TOKEN" \
  -H "Content-Type: application/json" \
  -d "{\"job_type\":\"ai-resync-prs\",\"params\":{\"SlackMessage\":\"resync-prs\",\"SlackChannel\":\"$SLACK_CHANNEL\"}}" \
  | python3 -c "import json,sys; print('id:', json.load(sys.stdin).get('job_request',{}).get('id'))"
```

**Resync a specific PR by URL:**
```bash
curl -s -X POST "$BASE/api/v1/jobs/requests" \
  -H "Authorization: Bearer $FORMICARY_TOKEN" \
  -H "Content-Type: application/json" \
  -d "{\"job_type\":\"ai-resync-prs\",\"params\":{\"SlackMessage\":\"resync-prs https://github.com/$GH_ORG/$GH_REPO/pull/42\",\"SlackChannel\":\"$SLACK_CHANNEL\",\"DryRun\":true}}" \
  | python3 -c "import json,sys; print('id:', json.load(sys.stdin).get('job_request',{}).get('id'))"
```

**Pod functional test (no full deploy needed):**
```bash
source ~/.zshrc
cd /path/to/ai-dev-tools
python3 tests/test_pod_functional.py --tests resync-prs-dry-run
```

The job produces an HTML report in artifacts and posts a per-PR digest to Slack. Check:
- `reports/resync_prs_report.html` — rendered report
- `reports/resync_prs_summary.json` — per-PR results (`status`, `diff_verified`, `dry_run`)
- Each PR entry shows: status, diff lines before→after, CI status, reviewer health

---

### Test PR review

**GitHub:**
```bash
curl -s -X POST "$BASE/api/v1/jobs/requests" \
  -H "Authorization: Bearer $FORMICARY_TOKEN" \
  -H "Content-Type: application/json" \
  -d "{\"job_type\":\"ai-gh-review\",\"params\":{\"PRUrl\":\"https://github.com/$GH_ORG/$GH_REPO/pull/1\",\"SlackChannel\":\"$SLACK_CHANNEL\"}}" \
  | python3 -c "import json,sys; print(json.load(sys.stdin).get('job_request',{}).get('id'))"
```

**Bitbucket:**
```bash
curl -s -X POST "$BASE/api/v1/jobs/requests" \
  -H "Authorization: Bearer $FORMICARY_TOKEN" \
  -H "Content-Type: application/json" \
  -d "{\"job_type\":\"ai-jira-review\",\"params\":{\"PRUrl\":\"https://bitbucket.org/$BITBUCKET_WORKSPACE/$BITBUCKET_REPO/pull-requests/1\",\"SlackChannel\":\"$SLACK_CHANNEL\"}}" \
  | python3 -c "import json,sys; print(json.load(sys.stdin).get('job_request',{}).get('id'))"
```

The job pauses after posting findings to Slack. Click **Approve** or **Request Changes** in Slack to resume it.

---

### Test Slack commands — interactive REPL (no Slack workspace needed)

The fastest way to test all Slack commands locally is the interactive REPL from `ai-dev-tools`:

```bash
source ~/.zshrc   # loads FORMICARY_URL, FORMICARY_TOKEN, SLACK_CHANNEL, DEFAULT_TRACKER
cd /path/to/ai-dev-tools

# Live mode — submits real jobs to your Formicary server:
python3 scripts/slack/slack_repl.py

# Dry-run — no network calls, prints what would be submitted:
python3 scripts/slack/slack_repl.py --dry-run
```

> **TLS note:** If your server uses a self-signed cert (e.g. `*.nip.io`), the REPL auto-sets `FORMICARY_TLS_VERIFY=false` for nip.io URLs. For other hosts, `export FORMICARY_TLS_VERIFY=false` before launching.

**Full command test matrix:**

| Slack message | Expected job | Key params |
|---|---|---|
| `@bot standup` | `ai-standup-jira` | `SlackChannel`, `SlackThreadTs` |
| `@bot status` | same as standup | — |
| `@bot prs [--reviewing] [--me]` | `ai-adhoc` (ygs-pr-queue) | `Skill=ygs-pr-queue`, `DefaultTracker`, `RawArgs` (pass-through) |
| `@bot risk` / `@bot risks` | `ai-adhoc` (ygs-risk-scan) | `Skill=ygs-risk-scan` |
| `@bot review <github-pr-url>` | `ai-gh-review` | `PRUrl=<url>` |
| `@bot review <bitbucket-pr-url>` | `ai-jira-review` | `PRUrl=<url>` |
| `@bot security review <pr-url>` | `ai-gh-review` | `PRUrl=<url>`, `Skill=ygs-security-review` |
| `@bot sre review <pr-url>` | `ai-gh-review` | `PRUrl=<url>`, `Skill=ygs-sre-review` |
| `@bot implement PROJ-123` | `ai-jira-implement` | `JiraIssueKey=PROJ-123` |
| `@bot implement 42` | `ai-gh-implement` | `GitHubIssueNumber=42` |
| `@bot jira query <keywords>` | `ai-jira-query` | `Query=<keywords>` |
| `@bot search jira <keywords>` | `ai-jira-query` | `Query=<keywords>` |
| `@bot jira-analyze PROJ-1` | `ai-jira-query` | `Mode=analyze`, `Query=PROJ-1` |
| `@bot gh-query <keywords>` | `ai-jira-query` | `Query=<keywords>`, `DefaultTracker=github` |
| `@bot gh-analyze #123` | `ai-jira-query` | `Mode=analyze`, `DefaultTracker=github` |
| `@bot doctor` | `ai-connectivity-check` | `SlackChannel` |

#### Issue analysis — git archaeology and skill matching

`jira-analyze` and `gh-analyze` (Mode=analyze) perform root-cause analysis beyond reading issue text:

**Git archaeology** — when a repo is configured, the analyze step clones it at depth 50 and runs:
- Commits whose message references the issue key (`git log --grep`)
- File volatility ranking: change count per file across the last 50 commits
- Recent commits to the most-changed files

**Skill matching** — before running plain analysis the workflow checks for a matching skill across three locations (repo `.claude/skills/`, `EXTRA_SKILLS_REPOS` paths, `~/.claude/skills/you-got-skills/skills/`). If a skill matches by keyword overlap it is invoked instead, giving Claude full tool access (`max_turns=20`). This powers active investigation workflows like running a flaky test N times, checking coverage, or any task covered by a SKILL.md.

**Required org configs for git archaeology:**

| Property (CamelCase) | Env var | Purpose |
|----------------------|---------|---------|
| `BitbucketWorkspace` | `BITBUCKET_WORKSPACE` | Bitbucket workspace |
| `BitbucketRepo` | `BITBUCKET_REPO` | Bitbucket repo name |
| `BitbucketToken` | `BITBUCKET_TOKEN` | ATATT token (HTTPS clone) |
| `GitHubOrg` | `GH_ORG` | GitHub org |
| `GitHubRepo` | `GH_REPO` | GitHub repo name |
| `GitHubToken` | `GH_TOKEN` | GitHub personal access token |
| `ExtraSkillsRepos` | `EXTRA_SKILLS_REPOS` | Extra skill repos (JSON array or colon-separated) |

Set these once via `--set-configs` and they apply to every analyze job. The workflow gracefully degrades — if no repo is configured or the clone fails, analysis continues with issue text only.

**Standup "no scheduled slot" error** — the cron PENDING slot was consumed. Fix:
```bash
cd docs/examples
./deploy-ai-jira-workflows.sh --set-configs   # re-registers the job, recreates PENDING slot
```

### Test Slack commands (built-in queen integration)

After deploying with `scripts/deploy-formicary.sh` and registering via `@bot setup`, test via real Slack:

```bash
# Local:
kubectl logs -l app=formicary --tail=50 -f | grep -i slack

# EC2:
./scripts/deploy-formicary.sh --queen-ip YOUR_QUEEN_IP --logs
```

**Verify job was submitted:**
```bash
curl -s "$FORMICARY_URL/api/v1/jobs/requests?pageSize=5" \
  -H "Authorization: Bearer $FORMICARY_TOKEN" | python3 -c "
import json,sys
d=json.load(sys.stdin)
items = d if isinstance(d,list) else (d.get('records') or d.get('Records') or [])
for j in items[:5]:
    print(f'{j[\"id\"]:26s} {j[\"job_type\"]:30s} {j[\"job_state\"]}')
"
```

---

### Test the implement pipeline

**GitHub:**
```bash
# 1. Label an issue ai-ready, then run picker
curl -s -X POST "$BASE/api/v1/jobs/requests" \
  -H "Authorization: Bearer $FORMICARY_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"job_type":"ai-gh-issue-picker"}' \
  | python3 -c "import json,sys; print(json.load(sys.stdin).get('job_request',{}).get('id'))"

# 2. Or trigger implement directly on a known issue
curl -s -X POST "$BASE/api/v1/jobs/requests" \
  -H "Authorization: Bearer $FORMICARY_TOKEN" \
  -H "Content-Type: application/json" \
  -d "{\"job_type\":\"ai-gh-implement\",\"params\":{\"GitHubIssueNumber\":\"42\",\"SlackChannel\":\"$SLACK_CHANNEL\"}}" \
  | python3 -c "import json,sys; print(json.load(sys.stdin).get('job_request',{}).get('id'))"
```

**Jira:**
```bash
curl -s -X POST "$BASE/api/v1/jobs/requests" \
  -H "Authorization: Bearer $FORMICARY_TOKEN" \
  -H "Content-Type: application/json" \
  -d "{\"job_type\":\"ai-jira-implement\",\"params\":{\"JiraIssueKey\":\"PROJ-123\",\"SlackChannel\":\"$SLACK_CHANNEL\"}}" \
  | python3 -c "import json,sys; print(json.load(sys.stdin).get('job_request',{}).get('id'))"
```

---

### Inspect job artifacts

After any job completes, artifacts are visible in the UI at `http://localhost:7777/dashboard/jobs/requests/{id}` and downloadable via the API.

> **TLS note:** All curl commands below use `-sk` to skip certificate verification for self-signed certs on `*.nip.io` / EC2 deployments. Omit `-k` for localhost.

```bash
# Set these once from your shell (loaded from ~/.zshrc on EC2 deployments):
BASE="${FORMICARY_URL:-https://YOUR_QUEEN_IP.nip.io}"   # or http://localhost:7777
TOKEN="${FORMICARY_TOKEN}"
JOB_ID="<job-request-id>"
```

**List all artifacts for a job** (returns name + SHA-256 digest for each file):
```bash
curl -sk -H "Authorization: Bearer ${TOKEN}" \
  "${BASE}/api/artifacts?job_request_id=${JOB_ID}" | python3 -m json.tool
```

**Get job details** (state, error_message, task results):
```bash
curl -sk -H "Authorization: Bearer ${TOKEN}" \
  "${BASE}/api/jobs/requests/${JOB_ID}" | python3 -c "
import json,sys; d=json.load(sys.stdin)
jr=d.get('job_request',d)
print('state:', jr.get('job_state'))
print('error:', jr.get('error_message',''))
"
```

**Download a specific artifact by SHA-256 digest** — use the SHA from the artifact list above:
```bash
SHA="<sha256-from-artifact-list>"
# Download to stdout:
curl -sk -H "Authorization: Bearer ${TOKEN}" \
  "${BASE}/api/artifacts/${SHA}/download"

# Download to a file:
curl -sk -H "Authorization: Bearer ${TOKEN}" \
  "${BASE}/api/artifacts/${SHA}/download" -o findings.json
```

**Get the console log for a task** — the console log SHA is in `.task_executions[].tasks[].console_sha`:
```bash
# Step 1: extract console SHA for each task
curl -sk -H "Authorization: Bearer ${TOKEN}" \
  "${BASE}/api/jobs/requests/${JOB_ID}" | python3 -c "
import json,sys
d=json.load(sys.stdin)
jr=d.get('job_request',d)
for te in jr.get('task_executions') or []:
    for t in te.get('tasks') or []:
        sha = t.get('console_sha','')
        typ = t.get('task_type','?')
        if sha:
            print(f'{typ}: {sha}')
"

# Step 2: download the log (same /api/artifacts/<sha>/download endpoint)
curl -sk -H "Authorization: Bearer ${TOKEN}" \
  "${BASE}/api/artifacts/<CONSOLE_SHA>/download"
```

**One-liner: tail the console log of the most-recent job of a given type**:
```bash
JOB_TYPE="ai-jira-review"
curl -sk -H "Authorization: Bearer ${TOKEN}" \
  "${BASE}/api/jobs/requests?job_type=${JOB_TYPE}&pageSize=1" | python3 -c "
import json,sys,subprocess,os
d=json.load(sys.stdin)
items=d.get('records') or d.get('Records') or (d if isinstance(d,list) else [])
if not items: sys.exit('no jobs found')
jr=items[0]
print('job:', jr['id'], 'state:', jr.get('job_state'))
for te in jr.get('task_executions') or []:
    for t in te.get('tasks') or []:
        sha=t.get('console_sha','')
        if sha:
            print(f'--- task: {t[\"task_type\"]} ---')
            subprocess.run(['curl','-sk','-H',f'Authorization: Bearer {os.environ[\"FORMICARY_TOKEN\"]}',
                f'{os.environ[\"FORMICARY_URL\"]}/api/artifacts/{sha}/download'])
"
```

Key artifact files by workflow:

| Workflow | Files produced |
|---|---|
| `ai-standup-jira/gh` | `signals.json`, `standup_brief.md`, `risk_report.md`, `standup_report.md` |
| `ai-adhoc` (pr-queue) | `adhoc_result.json` |
| `ai-gh-review` / `ai-jira-review` | `findings.json`, `review_result.json` |
| `ai-gh-implement` / `ai-jira-implement` | `issue.json`, `plan.md`, `pr.json`, `learnings.md` (combined PR health + learnings report, posted to PR and issue after merge) |

---

### Troubleshooting

**Standup shows "already running"** — A cron slot is currently EXECUTING. Check:
```bash
curl -s "$BASE/api/v1/jobs/requests?job_type=ai-standup-jira&job_state=EXECUTING&pageSize=1" \
  -H "Authorization: Bearer $FORMICARY_TOKEN" | python3 -c "
import json,sys; d=json.load(sys.stdin)
items = d if isinstance(d,list) else (d.get('records') or d.get('Records') or [])
for j in items: print(j['id'], j['job_state'])
"
```

**Standup shows "no scheduled slot"** — Cron slot was consumed without replacement. Re-run the deploy script to recreate the PENDING slot:
```bash
./deploy-ai-jira-workflows.sh --set-configs
```

**PR queue shows 0 results** — Check that `DEFAULT_TRACKER=jira` is set and `JIRA_PROJECT` is configured. Run the gather script locally (see Test PR queue above) to see errors before submitting a job.

**Job stuck in EXECUTING** — View pod logs:
```bash
kubectl logs -l formicary-job-id=$JOB_ID --tail=100
```

**Read console log via API** (when kubectl isn't available):
```bash
# Get console SHA from job details, then download it
curl -sk -H "Authorization: Bearer ${FORMICARY_TOKEN}" \
  "${FORMICARY_URL}/api/jobs/requests/${JOB_ID}" | python3 -c "
import json,sys
d=json.load(sys.stdin)
jr=d.get('job_request',d)
for te in jr.get('task_executions') or []:
    for t in te.get('tasks') or []:
        sha=t.get('console_sha','')
        if sha: print(t['task_type'], sha)
"
# Then: curl -sk -H "Authorization: Bearer ${FORMICARY_TOKEN}" "${FORMICARY_URL}/api/artifacts/<SHA>/download"
```

**Slack bot does nothing** — Slack I/O is built into the queen; there is no separate router pod. Check queen logs and confirm the bot is in the channel:
```bash
# Local:
kubectl logs -l app=formicary --tail=50 | grep -i slack

# EC2 (kubectl tunneled over SSH):
./scripts/deploy-formicary.sh --queen-ip YOUR_QUEEN_IP --logs
# Expected: "Slack Socket Mode starting"

# Confirm bot is invited: /invite @<bot-name> in the channel
# Confirm the user has registered: DM the bot with "setup <formicary-token>"
```

---

## Further Reading

- [Architecture](../04-architecture.md)
- [Job YAML schema](../06-job-definitions.md)
- [Executors (Kubernetes, Docker, Shell)](../07-executors.md)
- [Scheduling and triggers](../08-scheduling-and-triggers.md)
- [Artifacts and caching](../09-artifacts-and-caching.md)
- [AI agents guide](../ai-agents.md)
- [Ant worker setup](../ant-worker-setup.md)
