# AI Software Factory — Project Context

## Vision

Build an **AI software factory with a learning feedback loop**: Slack-triggered AI workflows
handle the full SDLC (implement, review, audit, standup), and each run feeds learnings back
into the shared skill library (`you-got-skills`). The goal is to continuously reduce human
review burden by improving AI skills from evidence in merged PRs.

---

## Three-Repo Architecture

Every feature spans three repos. Always edit in this order:

```
you-got-skills  →  ai-dev-tools  →  formicary
(skill protocol)   (Python scripts)   (job YAMLs + routing)
```

### 1. `formicary` — Job Orchestrator
**Path:** `<workspace>/formicary`
**Role:** Kubernetes-native workflow engine. Accepts YAML job definitions, dispatches to ant workers running in K8s pods.

Key paths:
- `docs/examples/ai-*.yaml` — Job definitions for every AI workflow
- `docs/examples/deploy-ai-workflows.sh` — Deploys all YAML definitions + org configs
- `docs/examples/setup-slack-admin.sh` — Pushes Slack route table (SET_ROUTES=true default)
- `k8s/formicary-ant.yaml` — Ant worker deployment (imagePullPolicy: Always)
- `internal/types/organization.go` / `user.go` — Concurrency defaults (now 10)

**Critical behavior — ENTRYPOINT is overridden:**
Formicary overrides the Docker container ENTRYPOINT with its own shell. `entrypoint.sh`
**never runs** in task pods. All setup (YGS clone, settings.json, credentials) must happen
inside Python scripts.

**Job variables:** `{{.VarName}}` template syntax injected at submit time.
**Credentials:** Come from `ai-dev-credentials` K8s secret (mounted via `env_from`).
**Private network:** Task pods use `host_network: true`, which is how they reach the internal LLM gateway (its address is configured in the org config, not listed here).

**Known bug — `max_limits` ignored:** `MaxLimits` in kubernetes_config.go uses
`resource.Quantity` which mapstructure can't deserialize from YAML strings. The
`max_limits` config section is always nil after load. Default was bumped to 8G in
`Validate()` as workaround.

### 2. `ai-dev-tools` — Python Workflow Scripts + Docker Image
**Path:** `<workspace>/ai-dev-tools`
**Role:** Python scripts running inside Formicary task pods. Each script implements one
workflow step.

Key paths:
- `scripts/common/claude_runner.py` — Wraps `claude` CLI; handles YGS install,
  settings.json, skill inventory injection, SKILLS_INVOKED tracking
- `scripts/common/config.py` — Env var loading, CamelCase→UPPER_SNAKE aliases, model IDs
- `scripts/review/run.py` — PR review pipeline; loads skill, inlines shared refs, runs Claude
- `scripts/standup/synthesize.py` — Standup synthesis; loads ygs-standup skill directly
- `scripts/slack/router.py` — Three-tier Slack dispatch
- `scripts/analyze/pr_fetcher.py` — Fetches PRs from GitHub/Bitbucket with comments/reviews
- `scripts/analyze/run_pr_audit.py` — PR audit analyzer
- `scripts/analyze/create_skill_pr.py` — Creates skill-improvement PRs against target repo
- `tests/test_pod_functional.py` — Pod-based functional tests (inject local scripts over image)

Docker image: `plexobject/ai-dev-tools:latest` (multi-arch amd64+arm64, Docker Hub)
Version file: `VERSION`

### 3. `you-got-skills` — Claude Skill Library
**Path:** `<workspace>/you-got-skills`
**Repo:** `https://github.com/bhatti/you-got-skills.git`
**Role:** Markdown SKILL.md files providing Claude with task-specific protocols.
Cloned into `~/.claude/skills/` inside every task pod by `_ensure_ygs_skills()`.

⚠️ **NEVER edit `~/.claude/skills/` — it is a read-only symlink cache.**
Always edit `<workspace>/you-got-skills/` then push.

Key skills:
- `skills/ygs-review-pr/SKILL.md` — PR review (4 domains)
- `skills/ygs-pr-audit/SKILL.md` — Cross-PR audit (spec, design, skills, practices)
- `skills/ygs-standup/SKILL.md` — Daily standup brief
- `skills/ygs-learn/SKILL.md` — Post-merge learnings extraction
- `skills/ygs-codebase-audit/SKILL.md` — Codebase health audit
- `skills/shared/review-scaffold.md` — Severity, finding format, quality bar
- `skills/shared/ownership-principles.md` — Review ownership protocol
- `skills/shared/tracker.md` — Credential gates + tracker abstraction
- `skills/shared/design-principles.md` — SOLID checklist, package cohesion (CCP/CRP/REP), stability metrics (I/A/D), hotspot coupling analysis, readability scoring (5 sub-dimensions)
- `skills/shared/design-metrics-table.md` — Canonical 8-row Design Quality Metrics table shared across all 5 review skills (SRP/DIP/ADP/layer/instability/hotspot/readability/ISP)

---

## Claude Model Defaults (single source)

Model ids are defined once, in `ai-dev-tools/scripts/common/models.json` (default `sonnet` = `us.anthropic.claude-sonnet-5-5`, tiers `low` = haiku 4.5, `default`, `high` = opus 4.6, plus aliases). Workflow YAMLs, org configs and `models.env` no longer define models (a Go test, `Test_AIWorkflowsDoNotDefineModels`, enforces it). `scripts/common/models.py` is the only resolver: `--model <alias|id>` / `AiModel` param > `AI_MODEL` env > `AI_MODEL_TIER` (`low`/`medium`/`default`/`high`; `low` for the router/classifier, set from `plan_complexity.txt` in implement) > the file's default. Unknown names fail fast with the alias list. Edit the JSON and push to `main`; pods with `AI_DEV_TOOLS_DEBUG=1` pick it up without an image rebuild. `python3 -m scripts.common.models --table` shows the effective values.

## Pod parity gotchas (entrypoint.sh does not run in Formicary tasks)
- Formicary overrides the container ENTRYPOINT, so anything `entrypoint.sh` sets up is absent in job pods. The acli/jira CLI profiles are therefore written by `scripts/common/atlassian_cli.write_cli_configs` (called from `run_skill._setup_environment` and from the entrypoint); a repo-local skill that runs `acli -p bitbucket ...` failed with "profile not found" before this.
- **Default branch is `main` (2026-12-22).** Bitbucket `dev`/`stage` no longer exist. Never hardcode a branch: scripts and skills read `BB_REPO_BRANCH` / `GH_REPO_BRANCH` (org configs `BitbucketRepoBranch` / `GitHubRepoBranch`; every job YAML defaults to `main`; `ai-skill.yaml` used to default to `dev`). Both are in `claude_runner.CLAUDE_ENV_VARS` so the model's Bash sees them. A skill tries the ticket's own branches first and the default branch as the fallback.
- **LLM gateway must be a fully qualified name (2026-12-22).** A skill run died with `API Error: Can't reach the API server ... (ENOTFOUND)` while the same job had completed days earlier. The org config's `AnthropicBedrockBaseUrl` comes from the deployer's shell (`ANTHROPIC_BEDROCK_BASE_URL`, read by `deploy-ai-workflows.sh --set-configs`) and was a short hostname (`http://<name>/bedrock`). A short name resolves only where the host's DNS search domain applies (a VPN/tailnet on the developer's laptop): from a job pod (host network, the Docker VM's resolver) it was NXDOMAIN, while `<name>.<tailnet-domain>` resolved and answered. Fix is config, not code: export the FQDN and redeploy the org configs. The CLI retries an unresolvable host for ~4 minutes before failing. Two diagnosis traps fixed in `claude_runner`: Slack shows only the first 500 characters of the error, which used to be the CLI's harmless `Permission allow rule "Read(*)" ...` warnings (Slack mrkdwn also eats the `*`, so they looked like `Read()`); the cause was on stdout and never shown. `_failure_message` now leads with the cause (+ a DNS hint) and drops those warnings; pod settings use the bare `Bash/Read/Write/Edit` rules so the warnings are not printed at all. Pod test: `gateway-dns-failure`.
- The model's Bash gets only the variables in `claude_runner.CLAUDE_ENV_VARS`. A variable a skill or script needs (DOCKER_HOST, DEFAULT_TRACKER, BITBUCKET_APP_PASSWORD...) must be listed there.
- Credentials come from the `ai-dev-credentials` secret (`env_from`). Add more with `EXTRA_SECRET_VARS` / `QA_*` / `SKILL_ENV_PASSTHROUGH` when running `deploy-ai-workflows.sh --create-k8s-secret` (see `docs/examples/secret-extras.sh`); `claude_runner` forwards `QA_*` and the names in `SKILL_ENV_PASSTHROUGH` to the skill shell.
- Extra-skills repo clones resolve credentials with `git_utils.host_clone_auth`, the same rules as the target-repo clone (ATATT tokens need the `x-token-auth` username, not the email).

## PR Metrics and `pr-risk`

`gate-review`/`review-gate` were renamed **`pr-risk`** (job `ai-pr-risk`, skill `ygs-pr-risk`; `scope`/`scope-router` are aliases of the same route). The old Slack triggers are gone. Deploying creates a new `ai-pr-risk` job definition; the old `ai-gate-review` stays in the Formicary DB until deleted. Re-run `--set-slack-routes` and restart the queen (org `SlackRoutes` configs win over the file).

Every PR report shows the same review metrics (comments human/bot, tasks human/bot/open, major/critical issues by source, reviewers incl. bots that only commented, commits without merge commits) as **one** table, GitHub and Bitbucket alike. Definition: `you-got-skills/skills/shared/pr-metrics.md`; code: `ai-dev-tools/scripts/common/{actors,severity,pr_signals,pr_metrics}.py` (`docs/pr-metrics.md`). Gotchas: the GitHub GraphQL query must page every connection (`parents(first:2)`) and must not ask for `Team.name` (needs `read:org`); unavailable metrics render `—`/`n/a`, never 0; `PR_SIGNALS=off` disables the fetch; the gate decision (`scripts.mq.gate_check`) runs inside the `review` task before the report (a separate pod never saw the report's inputs, so the report's Gate Decision section used to be empty), reads `reports/findings.json` (the old inline step read `review_result.json`, which holds no findings) and treats missing/unreadable findings as needs-approval; Bitbucket partial-response `fields=` need full paths (`author.display_name,author.account_type`).

## Data Flow

```
Slack message
  → formicary queen (Go) — routes via SlackRoutes table
    → formicary ant (K8s pod) — runs plexobject/ai-dev-tools:latest
      → Python script
        → _ensure_ygs_skills() clones you-got-skills → ~/.claude/skills/
        → _load_skill_md("ygs-review-pr") reads + inlines shared refs
        → run_claude() invokes `claude --print --dangerously-skip-permissions`
          → Claude executes skill with Bash/Read/Write tools
        → ::add-task-context markers parsed from stdout → Formicary context vars
        → Slack post_findings / notify script posts result to thread
```

**Skill loading in ai-dev-tools:**
- Always embed SKILL.md content directly in the Claude prompt (NOT via Skill tool)
- Use `_inline_shared_refs()` to resolve `read shared/X.md` backtick references before
  passing to Claude — without this, Claude skips the reads due to "start immediately" rules
- The inlined skill grows from ~9KB to ~25KB (review-scaffold, ownership, tracker included)

**EXTRA_SKILLS_REPOS:** Org config lets teams inject skills from private repos
(Bitbucket/GitHub) via sparse-checkout. Repo-local `.claude/skills/review-pr/SKILL.md`
overrides take priority over the generic `ygs-review-pr`.

---

## Mandatory Testing Pyramid

**NEVER skip levels. NEVER go to e2e without passing pod tests.**

```
1. Unit tests (fast, no network, no K8s)
   cd <workspace>/ai-dev-tools
   python3 -m pytest tests/test_<module>.py -v

2. Pod functional tests (real K8s pod, local scripts injected over image)
   source ~/.zshrc
   cd <workspace>/ai-dev-tools
   PYTHONPATH=. python3 tests/test_pod_functional.py --tests <test-name>
   # Add --list to see all test names
   # SKIP_COPY=1 to test scripts from the docker image (no local inject)

3. E2E job (full formicary job submission, slow)
   source ~/.zshrc
   bash <workspace>/formicary/docs/examples/deploy-ai-workflows.sh --set-configs
   # then submit job via API
```

**Never skip or exclude tests (user rule, 2026-12-21).** "Unit tests passed" means the WHOLE `tests/` tree ran, including `tests/test_*_integration.py`, `tests/integration/` and the pod tests that cover the change; never `--ignore` / `-k` / `-x` away a slow or failing file to get green, and never call a failure "unrelated" or "environmental" without reproducing it and reading the assertion. Integration tests use the real credentials already in the shell environment (`BITBUCKET_*`, `GH_*`/`GITHUB_TOKEN`, `JIRA_*`, `SLACK_*`; they skip silently when absent, so check `env | grep -E '^(BITBUCKET|GH|JIRA)_'` first and say if a test skipped). A failing test is either a product bug or a stale test: find out which and fix it (example: `test_mq_integration` assumed every lane was `<branch>/<tier>` and failed on live data once `stacked/<branch>` lanes existed). Slow runs go in one background process and are waited for, not dropped. In the final report list every test level run, its counts, and any skip.

**Local Python:** the system `python3` may be a newer interpreter without `pytest`, and a repo `.venv` can dangle after an upgrade. Create a throwaway venv with a supported Python (3.12) outside the repo, install `requirements*.txt` and run `python -m pytest tests/<file> -p no:cacheprovider` from it.

**Pod test mechanics:** Creates pod → copies local scripts over image → runs steps via
kubectl exec → parses `::add-task-context KEY::VALUE` markers → asserts → deletes pod.
Each test is self-contained and cleans up after itself.

---

## Deploy Sequence

```bash
# 1. Rebuild ai-dev-tools image (when scripts change)
cd <workspace>/ai-dev-tools
make docker-build NO_CACHE=1       # forces full rebuild, ~15 min, multi-arch

# 2. Restart ant (picks up new image — Always pull policy)
kubectl rollout restart deployment/formicary-ant -n default
kubectl rollout status deployment/formicary-ant -n default --timeout=120s

# 3. Redeploy workflows (when YAML job definitions change)
source ~/.zshrc
bash <workspace>/formicary/docs/examples/deploy-ai-workflows.sh \
  --create-k8s-secret --set-configs

# 4. Validate with pod tests (no Docker rebuild needed — copies local scripts)
cd <workspace>/ai-dev-tools
PYTHONPATH=. python3 tests/test_pod_functional.py \
  --tests review-skill-loading,jira-query,gh-query
```

**Shortcut for script-only changes:** Pod tests inject local scripts into the existing
image — no docker rebuild needed. Only rebuild when:
- New dependencies added to requirements.txt
- New files added that aren't injected by pod tests

---

## Sprint Load, Lanes and Standup Points (2026-10-26)

Story points are shown the same way in sprint prep (`ygs-sprint-ready`) and the standup (`ygs-standup`): one lane model, **pending** (not started, or blocked) / **in progress** / **review** / **done**, in `ai-dev-tools/scripts/common/sprint_load.py`. The tracker's status category decides pending / in progress / done and the status name splits review (In Review, Code Complete, QA, ...) out of in progress; other workflow names are listed once in `.ygs/readiness.yml` (`lanes:`) or `SPRINT_LANES` (JSON; malformed is an error). Totals are computed by the tools and quoted by the model, never added by it: sub-tasks are excluded (their points live on the parent), unpointed tickets are named per lane (also done), and points the tracker could not return are unknown, never 0.
- Sprint prep: `scripts.tickets.fetch` reads finished tickets for a sprint/milestone scope (graded only with `--include-done`), computes carry-over (Jira Sprint field history; GitHub has none and says so) and hidden rollover (unfinished in the active sprint of the same series, absent from a future target); `readiness --capacity N` compares the open load with capacity. `fetch --check` verifies credentials first. Report: lane table, carry-over, rollover, decisions to take, owner action items. Docs: `ai-dev-tools/docs/ticket-readiness.md`.
- Standup: `scripts/standup/points.py`; `gather_jira.py` / `gather_gh.py` add `lane`, `story_points`, `points_known` to each issue (and `done_issues` for GitHub) to `signals.json`; the tables and the prompt compute the totals from them; `post.py` and `render_html.py` show a per-lane board table and a points-by-person table; the synthesis prompt carries the computed totals ("STORY POINTS"). GitHub has no sprint board: one "Current scope" row; closed milestone issues are counted as done (signals `done_issues`, kept out of the stale/silence logic) only when `GH_MILESTONE` is set (`GHMilestone` job variable of `ai-standup-gh`).
- Skill side (`you-got-skills`): `shared/ticket-readiness.md` (lanes, flags, questions with recommendations, still-needed check), `shared/ac-format.md`, `ygs-sprint-ready`, `ygs-enrich-ticket`, `ygs-standup`. Keep private-repo specifics (names, test runners, ticket keys) out of all three repos.

---

## Dashboard Reports and `--me` (2026-12-21)

Reports render through one kit: `ai-dev-tools/scripts/common/dashboard/` (`theme.py` single stylesheet, light/dark, no JS because report CSP is `script-src 'none'`; `components.py` pure escaping components, unknown = `—` never 0), signals in `scripts/common/progress/stages.py` (ticket stage from lane + the PR naming the key; needs-review rows), skill definition `you-got-skills/skills/shared/progress-signals.md`, docs `ai-dev-tools/docs/dashboards.md`. Standup is migrated (`standup/render_html.py` is the kit; the old inline CSS/table builders are deleted: no legacy path) and now has tracker, needs-review, deadlines (`DEADLINE_LABELS`), weekly insights (`INSIGHTS=off` skips the fetch) and an activity feed. Every `render_simple_html` report shares the theme via `theme.document`, and the mq heatmap is rebuilt on kit cards. **Scope of `--me`** (user decision, 2026-12-21): only `standup` and `prs`; `open-prs`, `sprint-ready`, `pr-audit` (has `--team`), `mq`, `pr-risk`, `review` and `code-audit` are team/repo/PR views, so do not add it. **Not built, assistant's call (open to reversal)**: a stage tracker or needs-review card inside `prs` (its PRs carry no ticket lane and the report already groups by review status) and per-ticket Block Kit stage lines (noise; the HTML report has the tracker). Fixed gotcha: the `open-prs` route used to be `id_var: RepoUrl` without pass-through, so `--repo/--target-branch/--label` never reached `run_open_prs` (the YAML read an empty `SlackMessage`); it is now `id_var: RawArgs` + `pass_through_args` and the script accepts a bare repo URL. Known limits: Bitbucket's PR list has no CI/approvals (`—`), insights are partial on busy repos, and the GitHub token in the shell env is invalid (401), so GitHub paths are fixture-tested only.

`--me` (`standup` and `prs`; `prs` = the sprint's PRs (dev-status links + any open PR whose title/branch names a sprint ticket, bot PRs included) + with `--reviewing` only (opt-in, default is sprint-only) the Slack requester's review PRs (listed reviewer, non-draft, updated in the last 14 days: without the window it was 282 PRs because a bot adds the whole team as reviewers; Bitbucket's own dashboard rule is not exposed by the API). All queried server-side with `q=` because the repo has >1000 open PRs and the plain listing returns only the newest 250; standup's team filter (sprint assignees) was the wrong basis for `prs`. `scope.apply_queue` narrows `pr_queue.json`, `ai-adhoc.yaml` carries `RawArgs`/`UserTag` -> `SLACK_MESSAGE`/`SLACK_USER_TAG`): `scripts/common/scope.py` narrows `signals.json` to the requester's tickets and the PRs they wrote or review; unresolvable = team view plus a visible `scope_note`. Plumbing that was missing and is easy to forget: the standup routes were not pass-through, so the Slack text never reached the job (same for `prs`). They now have `id_var: RawArgs` + `pass_through_args: true`, the YAMLs declare `RawArgs`/`UserTag` and set `SLACK_MESSAGE`/`SLACK_USER_TAG` on the gather task. `@bot help` is generated from each route's `description` in `slack-routes.json`, so a new flag must be added there. `jira_api.resolve_user` is the one e-mail -> account lookup (`resolve_user_team` uses it).

---

## Flow Metrics and Control Charts (2026-12-28)

`ai-dev-tools/scripts/common/flow/` computes DORA rows (`dora.rows`) and Shewhart XmR charts for pr-audit, mq, open-prs and standup; `compute_throughput_metrics` is deleted. Bitbucket `merged_at` now comes from the PR activity feed (`merge_time.py`); `updated_on` is a low-confidence fallback. Measured on a real repo, `updated_on` differed from the real merge by >1h on only 3 of 48 older PRs (worst 10 days), so the old error was real but small. Cycle time = Jira created → shipped (release tag → fixVersion → merge date). Charts are inline SVG injected via the `<!--html:flow-charts-->` marker and `render_simple_html(blocks=)` (report_renderer escapes raw HTML). Optional env: `SHIP_DATE_SOURCE`, `RELEASE_TAG_PATTERN`, `FLOW_CHANGE_POINTS`, `FLOW_HISTORY_PRS`; tags need `CODEBASE_DIR`. Details: `ai-dev-tools/docs/flow-metrics.md`; skill side: `you-got-skills/skills/shared/flow-metrics.md`, `empirical-method.md`, `engineering-principles.md`. Pod and e2e not run yet.

---

## Pending Requests of Disabled Job Definitions (2026-12-28)

`Disabled` on a job definition is runtime state (`yaml:"-"`), set only through the dashboard/API (`POST /api/jobs/definitions/:id/{enable,disable}`); re-uploading the YAML (`deploy-ai-workflows.sh`) does not change it. A request submitted for a disabled definition (for example from Slack) is accepted, stays `PENDING` with no error and no execution, and is scheduled once the definition is enabled. `JobManager.GetJobRequest` now sets a read-time `pending_reason` (`types.JobRequest.PendingReason`, `gorm:"-"`, never stored) for that case; the dashboard request page (`public/views/jobs/req/view.html`) shows it as a red alert linking to the definition, and the API returns it. There is deliberately no Enable button on the request page: enabling is global (every queued request and the cron schedule), so it stays on the definitions page. When a job is `PENDING` and nothing runs, check `disabled` on the definition first.

---

## PR Report Consistency (2026-10-27)

All PR reports (`pr-risk`, `prs`, `open-prs`, `mq`, `pr-audit`, `code-audit`) render through `pr_metrics` (per-PR table and single-PR table) and `pr_classify.build_metrics_dashboard` (the one multi-PR dashboard). Rules: no Title/description column in per-PR tables (the title is the hover text of the PR link, the Jira summary that of the Jira link: `[#12](url "title")`); the DORA rows are always present and say `n/a` + why without 3+ merged PRs (open-PR reports never have them; they get Defect Rate (proxy) and Feature:Bug instead); a `null` model-assessed metric is "not assessed" (`—`), never 0 and never dropped. Gotchas: `code-audit` used to skip the PR-level dashboard rows whenever the model wrote its own dashboard table (it is now stripped and regenerated, like pr-audit); `design_metrics` nulls used to render as green zeros; verbosity/erosion thresholds live in `you-got-skills/skills/shared/sloppiness-metrics.md` and the audit scripts must follow it. Bug/CFR numbers separate escaped (post-release) from pre-release defects: `scripts/common/defect_origin.py` assumes a defect fix fixes released code (confidence low, "assumed") unless labels, branch names, wording or a feature-branch target say otherwise, and reports show the confidence counts; CFR counts escaped merged defects only. Single-PR reports take `sloppiness` (`verbosity_pct`, `high_cc_functions`) from `findings.json`. Docs: `ai-dev-tools/docs/pr-metrics.md`.

---

## Review Core

**Shared review core** (`you-got-skills/skills/shared/`, each used by `Read`, never copied): `review-scaffold.md` (stance, scale, finding format, verdict; pulls in `review-signal-rules.md` and `review-proof.md`), `review-intent.md`, `review-synthesis.md` (discard rules + `reports/findings_discarded.md`, adjacent issues = problems in files outside the PR, never in the verdict), `review-env-matrix.md`, `review-feedback-loop.md` (agreed / dismissed / missed, promote at 3 repeats), `findings-schema.md` (the one findings.json shape, with `in_pr`, `evidence`, `comment`, `claims`, base/head SHAs). Proof standard: pin base/head SHAs, reproduce on unmodified base and head or it is a Question, steelman the author, benchmarks at least 3 runs, claim ledger. `ygs-review-deep` has 13 specialists (new: state-machines, data-migration, api-contract, red-team, simplification). Reviews never post; they write `reports/review.md` and `findings.json`.

**Review lessons from an external review-practice RFD (2026-12-15):** folded into the single shared home, not into each skill: `review-scaffold.md` stance gained essential-vs-accidental complexity (+ "why" comments) and blast radius / rollback, and the verdict says what was not reviewed; `review-intent.md` checks PR orientation/size and unread LLM output; `ai-failure-modes.md` pattern 2 (Hollow Tests) gained tautological code+test pairs (no new pattern, skills say "all eight"); `ygs-receive-review` replies are written by the author. The repo checklist is `formicary/REVIEW-GUIDELINES.md` (author obligations, reliability, risk, reviewer discipline).

**Principles, goals and one loader (2026-12-29):** `shared/engineering-principles.md` holds all 24 pstack principles as one table with stable ids (`| Id | Rule | Signal | Used when |`), the enforcement ladder (architecture/types/lint/test/docs) and the shift-left rule: a defect class found late gets a pre-merge gate. A review violation is P2 by default and P1 only with a reproduced failure (no third severity vocabulary). It is read once through `review-scaffold.md`, so code-review, review-pr, review-deep, pr-risk and pr-audit inherit it; builders read it directly (never add it again to a skill that already reads the scaffold). The registry in code is `ai-dev-tools/scripts/common/principles.py` (`PRINCIPLES`, `GATES`), tested against the md table; the learnings schema, `kb_writer.CATEGORIES` and `review-knowledge-format.md` share one category list (a test fails if they drift). pr-audit learnings carry `principle` and `gate`, and the `principles` category writes the repo's system principles (type-system rules such as brand ids, parse once at the edge) to `review-knowledge/principles.md` through the existing pipeline (no separate file). **Project goals:** `shared/project-goals.md` defines `.ygs/goals.md` (ordered goals, verification bars, non-goals) plus the status file (`PROJECT_TRACKER.md`, else `PROJECT_CONTEXT.md`; overridable in `.ygs/tracker.yml`); `scripts/common/project_goals.py:block()` returns it as a fenced, size-capped data block, appended by the loader whenever the inlined skill reads `project-goals.md` (review-intent, wbs, plan, enrich, interview, sprint-ready/plan, merge-queue, pr-audit). **One loader:** `scripts/common/skills.py:load_skill_md` is the only way to load a skill; the six private `_load_skill_md` copies are gone, so every route (mq, standup, ai-skill, review, audits) now inlines shared files. Inlining grows prompts (ygs-merge-queue 11K to 73K characters, standup 7K to 44K, pr-risk 109K): `tests/test_skill_prompt_size.py` holds the budgets. **Slide metrics:** `flow/substance.py` (Work Mix, Tests Carried, Clean Landings, Reverts, Pre-merge Catches, Self-approved PRs) and `flow/velocity.py` + `charts.velocity_chart` (landings per day, cumulative, events) go through `flow/report.section`, so every flow report gets them; review rounds are not reported (not in the fetched data). New Slack routes `wbs` and `deep-review` (`ai-skill` with `args_prefix`). `ai-dev-tools/docs/slack-router.md` was deleted (it described a retired Python router; routing is in the queen).

**Skill-library guards** (`ai-dev-tools/tests/test_ygs_skill_library.py`, runs over EVERY skill): description starts with "Use when" (internal formatters with `disable-model-invocation: true` exempt), 260-line budget (ceilings for the five old oversize skills can only go down), README registration, and the key gotcha: **the inliner only resolves `Read \`...shared/x.md\``; the text after the path up to the first period is swallowed, so put the explanation after the period. A bare mention never reaches the prompt** (the test runs the real inliner). Also: no private words in the public library, no restated reviewer stance, no unused shared file.

**QA** (`ygs-qa`, `scripts/qa`): `--repro` mode (issue + one baseline; cases carry `repro_phase` setup/control/upgrade/defect and `repro_gating`; REPRODUCED only if every gating case passed with evidence, else INCONCLUSIVE; `repro: true` was removed), FIX VERIFIED/FIX NOT VERIFIED/BASELINE_GAP deltas, Gate 1 (HTTP codes in `expected` need assertions, `evidence_apis`, problem+solution, `--instructions` coverage) and Gate 2 (a PASS without recorded evidence is inconclusive), `required_checkpoints`, `fixed_patterns`, `scripts/qa/run_common.py` (rotation to `previous/`, `.lock`, `failure.json`, `prepare`), Slack route `repro <issue-url> --baseline-url ...` (args_prefix `ygs-qa --repro`). Gotchas found by the pod tests: (1) a UI `expect_*` that times out was classified as a baseline-infrastructure timeout, so a baseline missing the feature could never be FIXED; `ui_runner` now records "expectation not met" (a product failure), while an action timeout stays "step failed"; (2) `--repro` is the first argument after the skill name, so `flags.infer_repo_url` clones no repo for it: `--baseline-ref` runs need `--repo`.

**Workflow fixes:** `ygs-implement` used to write tests after the code; it is test-first now through `shared/tdd-loop.md` (new `ygs-tdd`, `ygs-plan` with `shared/task-plan.md` and a mandatory Out of scope list, subagent-driven mode in `ygs-parallel`).

**Guard rail** (`ai-dev-tools/scripts/guard`, `docs/guard.md`, `ygs-guard`): a Claude Code PreToolUse hook (exit 2 blocks) that stops destructive Bash and Write/Edit outside `/workspace` and `/tmp`. `write_bedrock_settings` installs it in task pods only: the command is `cd /app && ...`, and `/app` exists only in the image, so on a developer machine it is NOT installed (it once broke every Bash call locally with "cd: /app: No such file or directory" because tests wrote it into the real `~/.claude/settings.json`). The policy is a trusted file (`YGS_GUARD_POLICY`, `~/.claude/ygs-guard.json`), never the cloned repo's `.ygs/guard.json`; a malformed trusted policy blocks everything. `YGS_GUARD=0` disables it.

**Test hermeticity:** `tests/conftest.py` autouse `_hermetic_home` gives every test a throwaway HOME, marks skills as installed (no network clone, no settings write) and sets `GIT_CONFIG_GLOBAL=/dev/null` so no test can reach the developer's `~/.claude` or git credential helper (the macOS keychain helper ignores HOME).

**Process gotchas:** never let a delegated agent rewrite a file with a slice-to-end-of-file edit (one truncated `post_pr_audit.py`; it was recovered from the published image because git is off limits; verify the tail against your own working tree). Pod tests must be run after unit tests, they caught three bugs unit tests could not. The pod test `review-skill-loading` clones skills from GitHub `main`, so it checks the pushed skills, not local ones.

---

## Slack Routing

Three-tier dispatch in `scripts/slack/router.py`:
1. `parse_verb` — exact verb lookup (no LLM)
2. `scan_triggers` — full-text scan against all trigger arrays in SlackRoutes (no LLM)
3. `classify_intent` — LLM fallback only when both fail

Route table managed via `setup-slack-admin.sh` (SET_ROUTES=true default).

**Tracker disambiguation:** Use explicit keyword prefixes in route triggers:
- `"gh review"`, `"github review"` → `ai-gh-review`
- `"jira review"`, `"bb review"` → `ai-jira-review`
- Bare `"implement"` falls to `ai-jira-implement` (org's DefaultTracker)

**NEVER use `{{.DefaultTracker}}` in tracker-specific YAMLs.** Org config overrides it,
causing GH jobs to use Jira and vice versa. Hardcode the tracker in each YAML variant:
`DEFAULT_TRACKER: "github"` in `ai-gh-*.yaml`, `DEFAULT_TRACKER: "jira"` in `ai-jira-*.yaml`.

### `pass_through_args` — When to use it

Routes where the *target script* owns its own flag parser must set `pass_through_args: true`
in `slack-routes.json`. Without it, `service.go`'s `extractFlags()` strips every `--key value`
pair from the trailing text before binding it to `IdVar`, and the target script never sees them.

```json
{"triggers":["skill"],"job_type":"ai-skill","id_var":"RawArgs","pass_through_args":true, ...}
```

**Set `pass_through_args: true` when:**
- The route's `id_var` is `RawArgs` (or similar "pass everything as-is")
- The target script (e.g. `run_skill.py`) calls its own `parse_skill_flags()` / `argparse`
- Any `--head`, `--base`, `--branch` or other domain flags must reach the script verbatim

**Leave `pass_through_args` unset (defaults false) when:**
- The route wants formicary to extract `--repo`, `--branch`, `--model` into job params
  automatically (most routes: implement, review, pr-audit, etc.)

The flag is propagated: `SlackRouteConfig.PassThroughArgs` → `RouteResult.PassThroughArgs`
→ `service.go` skips `extractFlags` for that request.

---

## AI Workflows

| Workflow | Job Types | Description |
|----------|-----------|-------------|
| Implement | `ai-gh-implement`, `ai-jira-implement` | Full TDD implementation from GitHub/Jira issue |
| Review | `ai-gh-review`, `ai-jira-review` | PR review using ygs-review-pr skill |
| PR Audit | `ai-gh-pr-audit`, `ai-jira-pr-audit` | Cross-PR audit: spec/design/skills/practices gaps |
| Codebase Audit | `ai-gh-codebase-audit`, `ai-jira-codebase-audit` | Codebase health and technical debt |
| Standup | `ai-standup-jira`, `ai-standup-gh` | Daily standup brief from Jira/GitHub + Slack; story points per lane (pending / in progress / review / done) per sprint and per person |
| Query | `ai-jira-query`, `ai-gh-query` | Ad-hoc queries against Jira/GitHub |
| Adhoc | `ai-adhoc` | Run any skill with `--skill` and `--prompt` args |
| PR risk / merge queue | `ai-pr-risk`, `ai-merge-queue`, `ai-mq-lane`, `ai-scope-router` | Read-only PR risk review, merge-queue lanes |
| Contract test | `ai-contract-test` | Record and fuzz an API through api-mock-service |
| Skill | `ai-skill` | Generic skill invocation with flag parsing, repo cloning, optional services. Slack: `skill <name> [--repo] [--branch] [--tracker] [--model] [--service] [-- instructions]` |

**PR Audit options and learnings:** `--n-prs N` (max PRs), `--reviewers a,b` (scope to PRs those people reviewed, give their comments in full, write a profile per reviewer) and `--dry-run` (everything except the PR; files land in `reports/dry_run/`). The pr-audit Slack routes set `pass_through_args: true` (like `ai-skill`), so the whole text after the trigger reaches the job unmodified as `RepoUrl`, the YAML hands it to the pod as `SLACK_MESSAGE` (`| yamlq`), and `run_pr_audit._parse_slack_flags` is the only flag parser (repo URL, PR URLs, board URL, `--reviewers`, `--dry-run`, `--n-prs`, `--team`, ...). Gotcha: without pass-through the queen's `extractFlags` turns every `--key value` into a job param and removes it from the text, so flags like `--team` never reached the script, and a valueless `--dry-run` swallowed the next word. `audit-prs` writes `reports/run_options.json` because the later tasks run in other pods (`scripts/analyze/audit_options.py`). Gotchas (found in real runs): (1) with a Jira scope active, `_supplement_from_dev_status` appends PRs fetched without any reviewer filter, so the reviewers filter must be the LAST filter in `fetch_*_prs`; (2) `--reviewers CJ,pat,JB` are not Bitbucket nicknames: names are resolved to people first (`reviewer_scope.resolve` + `scripts/common/person_match.py` over the workspace members API, exact name/id, then first/last name, nickname, initials, accents ignored) and the PR filter uses all of a person's identities; (3) a request that matches nobody must not fail or silently audit unrelated PRs: `_fetch_prs_for_audit` refetches without the filter, `_scope_reviewers` drops the restriction, and the report/Slack line say the names were not found; (4) a BBQL query on an array field returns a PR once per matching element, so `_bb_list_prs` dedupes by id. Learnings are restricted to the requested reviewers in `learnings_report.load_learnings` (names tied back through `reviewer_aliases` in `run_options.json`; the file is authoritative, job variables are not re-read). Reviewer filtering is server-side (GitHub search qualifiers; Bitbucket BBQL `reviewers.nickname|uuid|account_id`, which Bitbucket Cloud matches case-insensitively, plus a bounded `comment_count>0` scan for non-assigned commenters; BBQL cannot filter on participants or display_name). Reports in `reports/` (md+html): `review_learnings`, `skill_update_plan`, `skill_updates_report`. Gotcha: `plan-skill-updates` artifacts must list its refined JSON files, otherwise `create-skill-pr` silently falls back to the raw ones. Learnings: the review-learnings specialist writes `reports/review_learnings.json`; `kb_writer.py` builds a merge-only `.claude/skills/review-knowledge/` (index + one checklist per category + reviewer profiles) that `create_skill_pr.py` adds to the PR. Why skills used to be shallow: `build_pr_context` kept 5 comments x 300 chars per PR; it now uses `scripts/common/comment_select.py` (ranked, budgeted, reviewers' comments never cut) and a larger context budget.

**PR Audit team scope is opt-in:** `run_pr_audit._apply_scope` clears `JIRA_SPACE`, `JIRA_BOARDS` and `PR_AUDIT_TEAM_MEMBERS` (org configs shared with standup, injected by the job YAML) and restores them only from the Slack text: `--team a,b` (members), `--team Name` / `--team "Two Words"` (Jira team), bare `--team` (default team of the Slack user: `SLACK_USER_TAG` = the reserved `UserTag` param, looked up with `jira_api.resolve_user_team`; credentials' account when there is no Slack user; no filter when unresolvable), `--board [id]` (never implies a team: the fetcher no longer auto-detects a team for a board). Before this, an org `JiraBoards` default silently put every audit on the requester-independent auto-detected team. Verified against real Jira/Bitbucket by `tests/test_pr_audit_team_integration.py` (`pytest -m integration`) and the pod test `pr-audit-team-scope-bb`.

**PR Audit (2026-11-11 rework):** root cause of the empty learnings at 500 PRs: `build_pr_context` gave each PR `max_chars // n` = 500 chars and cut the section before the comments. Now PRs that do not fit at ~2500 chars are one-line rows, and learnings/changelog are separate model runs inside `audit-prs` (`MAX_TURNS_LEARNINGS`, `MAX_TURNS_CHANGELOG`); `review_learnings_stats.json` records what existed so an empty report says why. Teams come from `scripts/common/team_resolver.py` (Jira Eng Scrum Team of the linked issue, batched; else author's team; else CODEOWNERS/label/directory) and are attached to PRs in pr-audit, mq `collect_ready`, `prs` and open-prs; "high" blast is now evidence-based (`pr_classify.assess_blast`), not size-or-modules-or-keyword.

**PR Audit changelog:** `change_impact.build_facts` (CODEOWNERS teams, blast radius, breaking-change signals, bounded `git grep` for consumers) feeds the `changelog-blast-radius` specialist; `changelog_report.merge` lets the facts win over the model, writes `reports/changelog.{json,md,html}` (themes, one line + link per PR, plain-language breaking changes) and `reports/blast_radius.{md,html}` and appends both to the main report; a PR counts for the team owning most of its files (max 3 teams listed); the model sees every PR but a skipped PR is still listed; "bot-authored" is NOT a chore signal (AI-agent PRs are real changes): chores come from title prefix/labels only; `review_learnings.{md,html}` is always written; the Slack digest gets one line and `--full` drops the long section. Gotchas found while building it: `enrich_pr_with_metrics` defaulted `blast_radius` to "low" for every audited PR (now derived from the files via `pr_classify.blast_level`); `gh pr list --json files` stops at ~100 files and Bitbucket diffstat paginates (both now handled, `files_truncated` is recorded); the CODEOWNERS parser is now shared (`scripts/common/codeowners.py`, real gitignore-style globbing) and the merge-queue scope router uses it.

**PR Audit feedback loop:**
```
audit N merged PRs → findings report → create PR with skill improvements
→ poll PR for human feedback → apply feedback → re-audit → repeat
```

---

### EC2 host: queen stuck Pending after a stop/start (k3s Traefik)
The queen requests hostPorts 443 and 4443. k3s deploys its bundled Traefik unless disabled, and Traefik's ServiceLB pod (`svclb-traefik`) then holds hostPort 80/443, so after a stop/start the queen sits in `Pending` ("didn't have free ports for the requested pod ports") and `rollout status` just times out. `scripts/k3s-host-prep.sh` (run by `deploy-formicary.sh` and `bootstrap-ec2.sh`, idempotent) writes `/etc/rancher/k3s/config.yaml.d/10-formicary.yaml` (`disable: [traefik]`), restarts k3s only if that changed, deletes the Traefik helm charts and waits for the ports. `deploy-formicary.sh` also prints pod events and the pods holding the ports when the rollout fails. `SKIP_HOST_PREP=1` skips it. Tests: `make test-scripts`.

## Lessons Learned / Mistakes to Avoid

### Skills
- ❌ **NEVER edit `~/.claude/skills/`** — it's a symlink cache, edits are lost on next sync
- ✅ Always edit `<workspace>/you-got-skills/` and push
- ❌ **NEVER invoke skills via the Skill tool in scripts** — use `_load_skill_md()` to read
  SKILL.md directly and embed in the Claude prompt
- ✅ Use `_inline_shared_refs()` to resolve `read shared/X.md` refs before passing to Claude

### Job Variables & Trackers
- ❌ `{{.DefaultTracker}}` in tracker-specific YAMLs gets overridden by org config
- ✅ Hardcode `DEFAULT_TRACKER: "github"` or `"jira"` in each YAML variant
- ❌ Don't put Jira env vars in GH YAMLs or GH env vars in Jira YAMLs

### Tracker Resolution — Prompt Always Wins
**Any Slack prompt/message can override `DEFAULT_TRACKER` from the YAML config.**
Effective tracker is resolved in this strict priority order (highest → lowest):

```
1. Explicit --tracker flag in message  →  --tracker jira  /  --tracker github
2. Derived from PR URL in message       →  github.com/... → github
                                           atlassian.net/... → jira
3. DEFAULT_TRACKER from job config/env  →  set in YAML environment block
```

This is implemented by `_resolve_effective_tracker(config, slack_flags)` in
`scripts/analyze/run_pr_audit.py`. The resolved tracker is written back to
`config["DEFAULT_TRACKER"]` before any filter or branch logic runs, so ALL downstream
code (board filter, branch selection, PR fetch dispatch) sees the same value.

**Rules when adding new scripts/flags that depend on tracker:**
- ✅ Call `_resolve_effective_tracker()` (or the equivalent helper) BEFORE using tracker
- ✅ Parse `--tracker` in `_parse_slack_flags` so prompts can always override
- ❌ NEVER check `config.get("DEFAULT_TRACKER")` before resolving effective tracker from prompt
- ❌ NEVER gate a filter/flag on a tracker value derived only from the YAML default

### `resolve_tracker` URL Override — `scripts/mq/_shared.py`

`scripts/mq/_shared.py:resolve_tracker(config, repo_url="")` resolves the effective
tracker for MQ scripts (clone, PR fetch, etc.) using the same priority as above:

```python
# URL domain overrides DEFAULT_TRACKER from config
tracker = resolve_tracker(config, repo_url=repo or "")
# → "github" if repo_url contains "github.com"
# → "bitbucket" if repo_url contains "bitbucket.org"
# → from config["DEFAULT_TRACKER"] otherwise
```

**Always pass `repo_url` when a `--repo` flag is present.** Without it, a config with
`DEFAULT_TRACKER=jira` will call `clone_by_tracker` with "bitbucket" even for a GitHub URL,
cloning the wrong org's repo.

This mirrors `scripts/skill/flags.py:resolve_tracker(flags, config)` — the pattern is DRY
across both paths. The MQ version takes `(config, repo_url)` to match its calling convention.

### Pod / Docker / Entrypoint
- ❌ Formicary overrides Docker ENTRYPOINT — `entrypoint.sh` never runs in pods
- ✅ All setup (YGS clone, settings.json, credential setup) must be in Python scripts
- ❌ `AiDevToolsDebug=1` clones from GitHub main — if local changes aren't pushed, pod runs old code
- ✅ Always push before e2e testing when using AiDevToolsDebug mode

### Poll-PR Task
- ❌ `poll-pr` expects per-issue directories: `/workspace/{issue_id}/pr.json`
- ✅ Any new workflow using poll-pr must create `/workspace/{issue_id}/` and copy files there
- The implement workflow uses per-issue directories; pr-audit does NOT (bug to fix)

### Testing
- ❌ Never jump to e2e without passing unit + pod tests first
- ❌ Pod tests don't catch multi-task pipeline issues (e.g., poll-pr directory structure)
- ✅ Pod tests catch 90% of script failures in 30-60s without needing a full job submit
- ❌ Don't use sleep or timing-based test assertions — use condition variables or polling

### Artifact Paths & Cross-Task Data Flow
- ❌ Formicary only collects files listed in `artifacts.paths:` in the YAML
- ✅ Always add new output files to the relevant task's artifact list

**Each task runs in its own pod with its own empty volumes.** Data only flows between
tasks via artifacts:
1. **Upload:** The producing task lists files in `artifacts.paths:` → formicary zips and
   uploads them to S3/seaweedfs at task completion.
2. **Download:** A consuming task lists the producer in `dependencies:` → formicary
   downloads and extracts the producer's artifact zip into the consumer's workspace
   **before** the consumer's script runs.
3. **Transitive:** If task C depends on B which depends on A, C gets B's artifacts but
   NOT A's. To get A's artifacts in C, list both: `dependencies: [A, B]`.

**Common mistake:** A `report` task depends only on the last pipeline task but needs
`scope.json` from an earlier task. Fix: add all data-producing tasks to `dependencies`.

**Report tasks need these env vars** for Slack artifact links:
- `FORMICARY_PUBLIC_URL: "{{.FormicaryPublicURL}}"` — base URL for artifact download links
- `JOB_ID: "{{.JobID}}"` — used to build artifact download URLs
- Both must also be declared in `job_variables:` with empty defaults

**Report viewer — inline HTML/MD in Formicary dashboard:**
- HTML and Markdown files in `artifacts.paths` are auto-detected at upload time and stored
  as `report_files` metadata on the artifact. The job summary page shows a "Reports" card.
- Reports are served inline via: `GET /dashboard/artifacts/by-job/:id/download/raw?file=<path>`
- Relative image/CSS references in HTML are rewritten to route through the same endpoint.
- Markdown is rendered to HTML with GFM extensions (tables, task lists).
- CSP: `default-src 'self'; script-src 'none'; object-src 'none'` on all report responses.
- New EC2 installs: GORM AutoMigrate adds `report_files_serialized` column automatically.
  Existing EC2 DB: `ALTER TABLE formicary_artifacts ADD COLUMN report_files_serialized TEXT;`

**Slack report links — `build_artifact_links()` in `slack_format.py`:**
- Returns `({job_url}#reports, {job_url})` — a single link to the job's Reports card.
- `post_report()` appends `📎 <url|View reports>` to the Slack message.
- No HTML file upload to Slack; users click the link to view reports in the browser.
- `filename`, `task_type` params are accepted for backwards-compatibility but ignored.
- Existing patterns: standup→`report.html`, audit→`audit_report.html`,
  pr-audit→`pr_audit_report.html`, mq-report→`report.html`.

**Tracker-agnostic tasks** (any script using `_shared.resolve_tracker`) need:
- `DEFAULT_TRACKER: "{{.DefaultTracker}}"`
- `BITBUCKET_WORKSPACE: "{{.BitbucketWorkspace}}"`
- `BITBUCKET_REPO: "{{.BitbucketRepo}}"`
- `GH_ORG: "{{.GitHubOrg}}"` / `GH_REPO: "{{.GitHubRepo}}"`

**PRNumber with Jira tracker:** When `DefaultTracker=jira`, Slack routes set PRNumber
to a Jira ticket ID (e.g. `PROJ-913`), not a numeric PR number. Scripts must call
`resolve_pr_number()` from `scripts.mq._shared` to search Bitbucket for the actual
numeric PR ID before calling any Bitbucket PR API.

### Concurrency
- Formicary `max_concurrency` defaults were 1 (effectively serialized all jobs)
- Fixed: `organization.go` → 10, `user.go` → 10
- If jobs queue unexpectedly, check the SQLite directly:
  ```
  /var/lib/rancher/k3s/storage/pvc-*/formicary.db
  UPDATE formicary_orgs SET max_concurrency = 10;
  ```

### Exit Codes
- ❌ Scripts that fail silently with exit 0 hide failures from Formicary
- ✅ Always `sys.exit(1)` on meaningful failures; verify exit codes during e2e

### API Verification
- ❌ Formicary's PUT API may return HTTP 200 but not persist (validation may reset)
- ✅ Always verify with GET after PUT; fall back to SQLite for critical config

---

## Infrastructure

- **Formicary queen + ant:** Running on EC2 (K3s cluster)
- **LLM gateway:** an internal address reachable from the task pods (set in the org config / `ai-dev-credentials`; not listed here)
- **K8s credentials secret:** `ai-dev-credentials` (all tokens: Jira, Bitbucket, Slack, GitHub)
- **SQLite location:** `/var/lib/rancher/k3s/storage/pvc-*/formicary.db`
- **Settings.json:** Written by `_ensure_ygs_skills()` if missing (Bedrock config + permissions)
- **Docker Hub:** `plexobject/ai-dev-tools:latest`

---

## ai-contract-test Workflow (added 2026-09)

Contract recording + fuzzing pipeline via api-mock-service proxy.
Slack: `contract-test <repo-url> --service <docker-image>`

**Task pipeline:** `record` → `fuzz` → `report` → `done` (on failure: `notify-error`)

**Key files:**
- `formicary/docs/examples/ai-contract-test.yaml` — Job definition
- `ai-dev-tools/scripts/contract/record.py` — Wait for AMS + service, drive endpoints through proxy
- `ai-dev-tools/scripts/contract/fuzz.py` — Replay contracts, run security probes, write JUnit XML
- `ai-dev-tools/scripts/contract/_shared.py` — `wait_for_service`, `probe_through_proxy`, `run_security_probes`, `discover_endpoints`

**Bugs found and fixed during setup (2026-09-25/26):**

**Bug 1 — `ServiceImage` vs `Service` param mismatch (`proxy_used: false`)**
- `--service <image>` → `flagToPascal("service")` = `"Service"`, not `"ServiceImage"`
- All `{{.ServiceImage}}` references in YAML + Go test used wrong name → services never spawned → AMS never started → proxy_used always false
- Fix: renamed `ServiceImage` → `Service` everywhere in YAML and Go test

**Bug 2 — `challenge_` keyword false positive in cred_leak check**
- `"challenge_"` substring matched `challenge_id`, `challenge_name` in `/api/Challenges` response
- WrongSecrets normal challenge listing flagged as credential exposure
- Fix: replaced `"challenge_"` with `"challenge_answer"` and `"wrongsecrets_flag"` in `_shared.py`

**Bug 3 — Bootstrap double clone → pod OOM (root cause took 4 days)**
The bootstrap step calls `ensure_debug_mode()` via `python -c "..."`. When `AI_DEV_TOOLS_DEBUG=1`,
`ensure_debug_mode()` calls `os.execv(sys.executable, [sys.executable] + sys.argv)` to re-exec.
From a `-c` invocation, `sys.argv = ["-c"]` so the re-exec becomes `python -c` (no code) → fails silently.
This means the marker in `bootstrap.py` (written before `os.execv`) IS written — but only in the
new bootstrap.py. The OLD docker image runs OLD `bootstrap.py` (no marker logic), clones the code,
then os.execv fails. `/app/scripts` is updated but marker is never written.
When the next script step (`python -m scripts.contract.record`) runs, it calls `ensure_debug_mode()`
again via `load_config()` — `DEBUG=1`, no marker → clones AGAIN → two concurrent clones + JVM
startup = OOM → pod evicted.

**Wrong fixes attempted:**
- ❌ Inline `.touch()` after `ensure_debug_mode()` in the `-c` command: `os.execv` replaces
  the process — the `.touch()` is dead code and never executes
- ❌ Increasing `ServiceMemoryLimit` to 3G without fixing the double clone: pod still OOMed

**Correct fix:**
Add a SEPARATE script line `touch /tmp/.adt_bootstrap_done` AFTER the bootstrap line.
Formicary spawns each script line as an independent process — the touch runs in a new process
unaffected by `os.execv` in the previous step. All 17 other YAMLs updated the same way.

```yaml
script:
  - python -c "from scripts.common.bootstrap import ensure_debug_mode; ensure_debug_mode()" 2>/dev/null || true
  - touch /tmp/.adt_bootstrap_done   # ← this is a separate process; os.execv in step above cannot kill it
  - python -m scripts.contract.record
```

**Bug 4 — record.py probed WrongSecrets before JVM was ready → OOM**
- record.py waited for AMS (fast Go binary) but NOT for WrongSecrets (Spring Boot JVM, 30-90s startup)
- Once AMS was ready, `probe_through_proxy` hit WrongSecrets during peak startup memory → OOM
- Fix: added `wait_for_service(service_url, "service-under-test", retries=45, delay=2.0)` in
  `record.py` after the AMS wait — ensures WrongSecrets is serving before any probes start

**Memory budget (final):**
- WrongSecrets service: `4G` limit (Spring Boot peaks at 2-2.5G at startup; 4G gives headroom)
- AMS service: `512Mi` (Go binary)
- Record main container: `512Mi` (pure HTTP — was 2G, wasted node memory WrongSecrets needed)
- Fuzz main container: `2G` (HTTP + YAML processing — was 4G)
- Total record pod: ~5G; fuzz pod: ~6.5G

**Bug 5 — AMS service cannot write recordings to main container's workspace (pod test passes, e2e fails)**

This is the most dangerous class of bug: pod functional tests pass but the real Kubernetes job is silently broken.

**Root cause:** In the pod functional test (`_POD_MANIFEST_WITH_SERVICES`), all containers (`main`, `wrongsecrets`, `api-mock-service`) explicitly mount the same `workspace` emptyDir at `/workspace`. AMS writes recordings to `/workspace/recordings` and the main container reads them — works fine.

In the formicary YAML, `volumes:` is only defined under `container:` (main container). Services get their volume mounts from `adapter.go` as:
```go
volumeMounts := service.GetKubernetesVolumes().AddVolumeMounts(u.config.Kubernetes.Volumes.GetVolumeMounts())
```
This starts from the ant config's global volumes + the service's OWN declared volumes. It does NOT include the main container's volumes. So the AMS container starts without `/workspace` mounted, writes recordings to its own local overlay filesystem, and the main container's `/workspace/recordings` stays empty.

The fuzz task then downloads an empty recordings directory, discovers 0 endpoints, runs 0 probes, and always reports `findings=0` regardless of what the service exposes.

**Fix:** Add `volumes:` to the AMS service definition in the YAML. `addVolumes` deduplicates by name (no-op if `workspace` already exists in pod spec from main container), but `AddVolumeMounts` still adds the mount to the AMS container — both share the same emptyDir.

```yaml
    - name: api-mock-service
      ...
      volumes:
        empty_dir:
          - name: workspace        # same name as main container's workspace
            mount_path: /workspace # AMS now shares /workspace with main container
```

**Lesson:** The pod test manifest MUST mirror the formicary YAML's volume configuration exactly. If the pod test shares volumes that the YAML doesn't, the pod test gives a false green.

**Key gotchas:**
- `args:` under services in YAML is silently ignored — no `Args` field in formicary `Service` struct. Only `Command []string` is passed to `ToContainer`. AMS works without args because it uses default ports.
- `env:` on services also not supported — no `Env` field. To pass JVM flags, increase memory limit instead.
- Template `{{default "2G" .ServiceMemoryLimit}}` and `job_variables.ServiceMemoryLimit` must be kept in sync or the `default` fallback creates confusion (variable wins, but inconsistency is misleading).
- `Service` struct in `internal/types/service.go` only passes `Command` to the Kubernetes container — `Args`, `Env`, `WorkingDirectory` are parsed but NOT passed through in `ToContainer`.
- **Service containers do NOT automatically inherit the main container's volumes.** Always add `volumes:` to any service that needs to share a filesystem with the main container.

---

### Completed — ai-skill / ai-parallel-test Fan-Out Fixes (2026-09-24)

Two bugs fixed in the fan-out workflow:

**Bug 1 — Wrong tracker for `--repo` GitHub URL (`scripts/mq/_shared.py`)**
- Root cause: `DEFAULT_TRACKER=jira` caused `resolve_tracker()` to return "bitbucket",
  so `clone_by_tracker` cloned a Bitbucket org repo instead of the GitHub URL given.
- Fix: `resolve_tracker(config, repo_url="")` — URL domain overrides config value.
  Pass `repo_url=repo` in `clone_pr.py:main()`.
- Tests: `tests/test_mq_shared.py::TestResolveTracker` (6 URL override cases)
          `tests/test_mq_clone_pr.py::TestTrackerOverrideFromRepoUrl`

**Bug 2 — `extractFlags` stripping skill args before `RAW_ARGS` (`queen/slack/service.go`)**
- Root cause: `extractFlags()` (added in `1bbf2aa`) consumed ALL `--key value` pairs from
  any route's trailing text, including `--head`, `--base`, `--branch` needed by `run_skill.py`.
  These flags were extracted into job params (unknown keys → discarded) before `RawArgs` was set.
- Fix: `pass_through_args: true` on the `ai-skill` route; `service.go` skips `extractFlags`
  when `result.PassThroughArgs` is true, binding full trailing text to `IdVar` verbatim.
- Tests: `queen/slack/command_router_test.go::Test_PassThroughArgs_Propagated_From_Route_Config`
          `queen/slack/command_router_test.go::Test_PassThroughArgs_False_By_Default`

---

## Org Config Reference

```
AiDevToolsDebug = 1/0   (1 = clone ai-dev-tools from GitHub main instead of using image)
DefaultTracker = jira   (overrides {{.DefaultTracker}} in all job YAMLs)
GitHubOrg = bhatti
GitHubRepo = todo-sample
BitbucketWorkspace = my-org
BitbucketRepo = my-repo
```

---

## Formicary Auth Configuration

Auth is **disabled by default** in formicary queen. No flags or env vars needed.

**Source:** `queen/config/server_config.go:164`
```go
viper.SetDefault("common.auth.enabled", "false")
```

When `auth.enabled=false`, `nonSessionMiddleware` fires on every request and sets
`web.AuthDisabled=true`. All `/api/*` endpoints accept requests without a JWT token.

**To enable auth** (production), add to the queen config YAML:
```yaml
common:
  auth:
    enabled: true
    jwt_secret: "<secret>"
```

Or via env: `COMMON_AUTH_ENABLED=true`.

**Health / reachability check (no auth required regardless of setting):**
`GET /api/health` — returns `{"status":"ok"}`.
`GET /api/metrics` — Prometheus metrics endpoint.

---

## Formicary Combined Mode (Queen + Embedded Ant)

Formicary supports three deployment modes:

| Mode | How | Use case |
|------|-----|----------|
| **Queen only** | `formicary queen --config queen.yaml` | Standalone leader, no workers |
| **Ant only** | `formicary ant --config ant.yaml` | Worker only, connects to queen |
| **Combined (queen + ant)** | Add `embedded_ant:` section to queen config YAML | All-in-one; queen runs built-in ant worker |

**Enabling combined mode** — add `embedded_ant:` to the queen YAML config:

```yaml
# queen-combined.yaml
common:
  id: queen1
  http_port: 7777
  auth:
    enabled: false       # auth off by default; omit for same effect

embedded_ant:            # presence of this block activates the embedded ant
  tags:
    - embedded
    - default
  methods:
    - KUBERNETES
    - SHELL
    - HTTP_POST_JSON
```

**Source:** `queen/config/server_config.go:219-221`
```go
if config.EmbeddedAnt != nil {
    config.EmbeddedAnt.Common = config.Common
    config.EmbeddedAnt.Common.ID = config.Common.ID + "_embedded_ant"
```

**`HasEmbeddedAnt()`** (`server_config.go:392`) returns `config.EmbeddedAnt != nil`.

There is **no** `--standalone` CLI flag. Combined mode is config-only.

**Using formicary as a service sidecar (for integ-tests):**
Submit the job with `ServiceImage=plexobject/formicary:latest` and a config file
mounted or generated at startup. Since auth is off by default, no credentials needed:
```bash
ServiceCommand: "formicary queen --config /tmp/queen.yaml"
# Or generate a minimal config inline:
ServiceCommand: "sh -c 'printf \"common:\\n  http_port: 7777\\nembedded_ant:\\n  tags: [embedded]\\n\" > /tmp/q.yaml && formicary queen --config /tmp/q.yaml'"
```

---

## ai-skill Workflow (added 2026-09)

Generic skill invocation job. Slack: `skill <name> [--repo] [--branch] [--tracker github|jira] [--model <alias|id>] [--service <image>] [--dind] [-- instructions]`

**Task pipeline:** `run` → `post` → `done` (on failure: `notify-error`)

**Key files:**
- `formicary/docs/examples/ai-skill.yaml` — Job definition with service sidecar support
- `ai-dev-tools/scripts/skill/run_skill.py` — Parses RAW_ARGS, clones repo, runs Claude, writes reports
- `ai-dev-tools/scripts/skill/flags.py` — Flag parser (`--service`, `--service-port`, `--service-cmd`, `--service-args`, `--dind`)
- `ai-dev-tools/scripts/skill/post.py` — Post task: reads `skill_result.json` + `reports/report.md`, posts HTML report to Slack
- `ai-dev-tools/.claude/skills/integ-tests/SKILL.md` — Integration test skill (service health check + test runner discovery)
- `formicary/docs/examples/slack-routes.json` — Route entry has `"pass_through_args": true`

**`pass_through_args: true` is MANDATORY on this route.** `run_skill.py` owns its own flag
parser via `scripts/skill/flags.py`. All args (including `--head`, `--base`, `--branch`,
`--repo`, custom flags) must reach `RAW_ARGS` verbatim. If this is removed, skill-specific
flags will be consumed by formicary and lost before `run_skill.py` sees them.

**integ-tests skill lives in `ai-dev-tools/.claude/skills/`, NOT you-got-skills.**
It is infrastructure, not a general-purpose skill. Copied into pods via `_DIRS_TO_COPY`.

**Service sidecar:** Set `ServiceImage` job variable at submission time. The sidecar is
started before the `run` task. Flags `--service-cmd`/`--service-args` from Slack are
**parsed into the prompt context only** — the actual command must be set via `ServiceCommand`/
`ServiceArgs` job variables. To pass env vars to the sidecar, embed them in `ServiceCommand`:
`env KEY=VAL formicary queen --config /tmp/q.yaml`.

**k8s executor limitation:** Per-service env injection (`ServiceEnvVars`) is not supported
by the formicary k8s executor (no `Env` field on the `Service` struct). Workaround above.

**Quoted multi-word flags:** `--service-cmd "formicary queen"` works — the regex in
`flags.py` matches `"[^"]*"|\S+` and strips surrounding quotes.

**Docker-in-Docker (DinD):** Use `--dind` from Slack, or set `DockerEnabled=true` at API submission time, when a skill needs to build or run containers. A `docker:dind` sidecar starts alongside the task (8G memory, `privileged: true`). `DOCKER_HOST=tcp://localhost:2375` and `DOCKER_TLS_CERTDIR=""` are injected automatically. The YAML detects the flag two ways: (1) `DockerEnabled` job variable, (2) ` --dind` substring in `RawArgs` via `contains`. The Python flag parser uses exact token match to avoid false-positives. Claude is given a `## Docker Daemon` context block so it knows docker commands are available.

**DinD image store (2026-11-06):** the sidecar runs `dockerd-entrypoint.sh --feature containerd-snapshotter=false` (classic overlay2). Unpinned `docker:dind` is Docker 29+, which defaults to the containerd image store; its `docker save` of a multi-arch image leaves out the other platforms' blobs, so `kind load` / `bleat hedge install` failed with `ctr: content digest sha256:... not found` while loading the cluster images (job 01M6SEZ9..., `qa-regression --dind`). Reproduced and fixed in a pod (`skill-dind-kind-import`). `args:` on services are ignored by the executor, so the flag lives in `command:`.

**Docker preflight (2026-10-15):** `run_skill.py` checks the Docker daemon before running Claude when `--dind` is passed or the instructions use `--image` / `--baseline-image` / `--compose`. With `--dind` it probes `DOCKER_HOST` (default `tcp://localhost:2375`, where the sidecar listens) for up to 90s; otherwise it waits 10s. If the daemon is unreachable the job fails fast with `skill_result.json` `{"status":"ERROR","signal":"BLOCKED"}` and a reason ("re-run with `--dind`" when it was not requested, "check the docker-dind sidecar" when it was). An ambient `DOCKER_HOST` alone never blocks a skill that does not need Docker. Previously a missing daemon let the skill run to the end and report CLEAN with 0 tests. `--dind` is still required: nothing infers it, because the sidecar must be in the pod spec at submission time. Pod tests: `skill-dind-flag` asserts the BLOCKED path (it used to fake `DOCKER_HOST`); `skill-dind-real` and `qa-regression-docker` run in a pod that mirrors the Formicary spec (host network, privileged main container, `DOCKER_HOST`, `docker:dind` sidecar via `env -u DOCKER_HOST dockerd-entrypoint.sh`). hostNetwork makes port 2375 node-wide: run them when no `--dind` job is running (the tests check).

**QA and flaky-test skills** (`ygs-qa`, `ygs-flaky-test` in you-got-skills; tooling in `ai-dev-tools/scripts/{flaky,qa}` and `scripts/common/{pr_context,redact,env_scrub,report_bundle,docker_check}.py`; docs in `ai-dev-tools/docs/qa-and-flaky-skills.md`):
- `skill ygs-flaky-test <test | ticket-url>` reruns the test, gives a verdict with statistics and diagnoses likely causes; no code changes. Tracker comments only with `--comment`.
- `skill ygs-qa <pr-url | issue-key> [--url U] [--baseline-url U | --baseline-image I --image I --dind] (a baseline flag switches verify to regression)` derives test cases from the PR/issue acceptance criteria, runs API (curl) and UI (Playwright) checks and reports an AC traceability matrix. Environment tiers: deployed URL, container image/compose (needs `--dind`), git worktree + start command. API and UI run inside one `env_manager run` wrapper per side.
- **QA gates (2026-10-18, from a private skill's postmortem of a run that reported CLEAN after executing zero tests):** `scripts.qa.model --pr-context --tests` refuses a plan with no UI case for a UI change, a case id that is in no test file (whole-token match) and shell syntax errors; `scripts.qa.report` is Not ready when an automated case recorded nothing and Blocked when a UI change has no UI case; `env_manager run --command-timeout` (default 3600) kills a hung test command (exit 124, finished results kept) and teardown failures print the manual command; `helpers.sh` retries HTTP 429 after `Retry-After` (`QA_RETRY_429`) and a persistent 429 is infrastructure; the UI runner strips ANSI codes, takes a final screenshot per case and supports `login.dismiss` for dialogs that cover the page after login. Pod tests: `qa-plan-gates`, and `qa-regression-docker` (also covers the architecture guard). Gotcha behind the guard: the dind sidecar and any kind cluster in it run on the node's architecture (arm64 on a laptop node) with Docker's containerd image store; pulling a non-native platform then makes a plain `docker save` fail with `content digest … not found` and `kind load image-archive` with `mismatched image rootfs and manifest layers`, and `docker image inspect --format {{.Architecture}}` prints nothing for such an image. A hardcoded `linux/amd64` in a skill causes exactly this. The private skill's own design doc is not part of any public repo: keep it out of formicary, ai-dev-tools and you-got-skills.
- **QA sync (2026-10-29), from fixes made in a private QA skill:** a skipped or inconclusive automated case is Not ready (was a concern); `required: true` on a plan case (a scenario the PR/issue spells out) that does not execute blocks the report; baseline equal to candidate blocks; a baseline failure that is a timeout/connection error/502-504 is INCONCLUSIVE, never FIXED; `scripts.qa.model --tests` follows `source`d helpers when tracing case ids (`read_test_sources`); plans carry `summary` (problem/solution) and per-UI-case `look_for`, and the report lists both and embeds the screenshots. Shared `you-got-skills/skills/shared/gate-integrity.md` (a diff that weakens its own proof is ASK, never auto-fixed) is applied by code-review, review-pr, review-deep, review-ready and ship; a test run that executes zero tests is a failed lane (`shared/test-runner.md`). Pod tests were not run for this change; run `qa-verify-url,qa-regression-url,qa-plan-gates,qa-skills-load` before the image build (fixtures with UI cases need `look_for` to stay GO).
- **Ticket readiness (2026-10-19):** `sprint-ready --sprint "<name>" [--dry-run|--apply]` (GitHub: `gh sprint-ready --milestone <name>`) and `enrich <url|KEY> [--apply]` are shortcut routes (new route field `args_prefix`: it is put in front of the pass-through args, so the route needs no workflow of its own) for the generic `ai-skill` job (`skill ygs-sprint-ready ...` is equivalent; known gap: the gRPC `SlackService` route converters in `queen/service/slack_service_grpc_impl.go` copy only some fields and drop `args_prefix` (and, already before, `pass_through_args` and `tracker_variants`), so routes must be deployed as the admin `SlackRoutes` config (`deploy-ai-workflows.sh --set-slack-routes`), not saved through that gRPC API, until the proto carries them); reporting: `readiness` writes `reports/{report.md,report.html,result.json,slack.md}`, `scripts.skill.post` sends `slack.md` (a short mrkdwn summary; tables do not render in Slack) when present, `run_skill` no longer overwrites a tool's `result.json` and fails the job when these two skills finish without the tool's `reports/result.json`; tooling in `ai-dev-tools/scripts/tickets` (`fetch`, `readiness`, `write`; docs `docs/ticket-readiness.md`), shared definition `you-got-skills/skills/shared/ticket-readiness.md`. Gotchas: Jira descriptions are Atlassian Document Format, so a write must add or swap one ADF `panel` node (it ends with a "Generated by you-got-skills" footer, which is how the tool knows a panel is its own) in the document (never plain text; `acli issue edit --description` flattened them; a section's end must never be inferred from heading levels) and "plan present" is found by heading or marker (HTML comments do not exist in Jira); story points live in a site-specific custom field found by name (`JIRA_STORY_POINT_FIELDS` overrides), on GitHub in labels (`sp:3`) or a Projects number field (`GH_PROJECT_NUMBER`); unreadable points are `known: false`, never "unset"; the fetch never truncates descriptions or comments (a clipped AC is a wrong verdict; Jira embeds one page of comments and `gh issue list` caps at 100, both are read in full; a ticket whose comments cannot be read completely is UNREADABLE); nothing is written without `--apply` (a headless run, `YGS_HEADLESS=1`, previews), `write` itself refuses finished / In Review / blocked tickets and sub-tasks, ACs are not written while points are unset, every write is read back; Slack strips quotes, so a sprint name with spaces is the text after `--sprint` up to the next `--flag`; an explicit GitHub `--repo` is exported as `GH_ORG`/`GH_REPO` by `run_skill`, and `CODEBASE_DIR` is visible to the model's shell so `.ygs/readiness.yml` is found in the checked-out repository. **`PYTHONPATH` was missing from the model shell's environment** (`claude_runner.CLAUDE_ENV_VARS`): `python3 -m scripts.*` run by any skill from `/workspace` failed with ModuleNotFoundError until it was forwarded (pod test `tickets-model-shell`). Pod tests: `tickets-pipeline`, `tickets-gh-readonly`.
- A PR/issue URL as the first argument names the repo (`flags.infer_repo_url`); a link inside free text never changes it. Slack `<url|label>` wrappers are stripped in `parse_skill_flags`.
- Bitbucket access uses REST (`BITBUCKET_USERNAME`/`BITBUCKET_TOKEN`) first; `acli` is only an optional fallback (`scripts/common/acli_fallback.py`) when those tokens are absent and an acli profile works. Only planned cases count: a run that executed none is BLOCKED, and `ERROR`/`BLOCKED` fails the job instead of printing CLEAN.
- Safety: PR text is untrusted. Code under test (reruns, build/start commands, test scripts, installs via `python3 -m scripts.common.env_scrub -- <cmd>`) runs without credentials: platform tokens and any variable named like one are removed from its environment (`env_scrub`, `--keep NAME` to allow one), and the clone's origin URL no longer carries the token (`git_utils.drop_stored_credentials`; a repo-local credential helper reads the token from the environment of whoever runs git); API helpers refuse other hosts and non-GET methods; the UI runner aborts other origins; reports and evidence are redacted and HTML-escaped.
- New skills are cloned from `you-got-skills` `main` in the pod: push before an e2e run; scripts come from `ai-dev-tools` main at run time. UI checks need Chromium: the Dockerfile now installs it to `/opt/ms-playwright` (**rebuild needed**; older images self-install on first use, slower).

**Container image override (`RunImage`):** The `run` task defaults to `plexobject/ai-dev-tools:latest`.
Override at job submission by passing `RunImage` as a job param:
- API: `"RunImage":"node:22-bookworm"` in `params`
- Slack: add a new route in `deploy-ai-workflows.sh` with `params: {RunImage: "<image>"}` — no code changes needed.
The image must be set at submission time (before the container starts); it cannot be a RAW_ARGS flag.

---

## Useful Commands

```bash
# Pod functional tests
source ~/.zshrc
cd <workspace>/ai-dev-tools
PYTHONPATH=. python3 tests/test_pod_functional.py --list
PYTHONPATH=. python3 tests/test_pod_functional.py --tests review-skill-loading
PYTHONPATH=. python3 tests/test_pod_functional.py --tests pr-audit-gh-fetch,gh-query,jira-query

# E2E functional tests
PYTHONPATH=<workspace>/ai-dev-tools \
  python3 <workspace>/ai-dev-tools/tests/test_functional_workflows.py \
  --tests standup --timeout 900

# Docker rebuild
cd <workspace>/ai-dev-tools
make docker-build NO_CACHE=1

# Ant restart
kubectl rollout restart deployment/formicary-ant -n default

# Deploy workflows
source ~/.zshrc
bash <workspace>/formicary/docs/examples/deploy-ai-workflows.sh \
  --create-k8s-secret --set-configs

# Submit e2e job via API (example: pr audit)
curl -sk -X POST "${FORMICARY_URL}/api/jobs/requests" \
  -H "Authorization: Bearer $FORMICARY_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"job_type":"ai-gh-pr-audit","params":{"NPrs":"20","PrAuditFocus":"all"}}'

# Trigger a cron job (DO NOT resubmit — use /trigger on the existing job request ID)
# Cron jobs are singletons: resubmitting fails with UNIQUE constraint because the
# cron entry already exists. Use the trigger endpoint to fire it immediately:
#
#   POST /api/v1/jobs/requests/:id/trigger
#
# To find the cron job ID:
JOB_TYPE="ai-standup-jira"
CRON_ID=$(curl -sk -H "Authorization: Bearer $FORMICARY_TOKEN" \
  "${FORMICARY_URL}/api/v1/jobs/requests?job_type=${JOB_TYPE}&job_state=PENDING&page_size=1" \
  | python3 -c "import sys,json; recs=json.load(sys.stdin).get('records',[]); print(recs[0]['id'] if recs else '')")
# Then trigger it:
curl -sk -X POST -H "Authorization: Bearer $FORMICARY_TOKEN" \
  "${FORMICARY_URL}/api/v1/jobs/requests/${CRON_ID}/trigger"
#
# test_functional_workflows.py::trigger_cron_job() already implements this correctly.

# Verify image contents (check if scripts made it in)
docker pull plexobject/ai-dev-tools:latest
docker run --rm --entrypoint grep plexobject/ai-dev-tools:latest \
  -n 'clone_by_tracker' /app/scripts/analyze/create_skill_pr.py
```
