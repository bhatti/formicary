// SPDX-License-Identifier: AGPL-3.0-or-later

package slack

import (
	"encoding/json"
	"os"
	"testing"

	"github.com/stretchr/testify/require"

	"plexobject.com/formicary/queen/config"
)

func testRoutes() []config.SlackRouteConfig {
	return []config.SlackRouteConfig{
		{Triggers: []string{"standup", "status"}, JobType: "ai-standup-jira", Description: "Daily standup"},
		{Triggers: []string{"adhoc"}, JobType: "ai-adhoc", IdVar: "Prompt", Description: "Ad-hoc task"},
		{
			Triggers:    []string{"implement"},
			JobType:     "ai-jira-implement",
			IdVar:       "IssueNumber",
			Description: "Implement issue",
			TrackerVariants: map[string]string{
				"github": "ai-gh-implement",
				"jira":   "ai-jira-implement",
			},
		},
		{
			Triggers:    []string{"review"},
			JobType:     "ai-jira-review",
			IdVar:       "PRUrl",
			Description: "Review PR",
			TrackerVariants: map[string]string{
				"github": "ai-gh-review",
				"jira":   "ai-jira-review",
			},
		},
		{
			Triggers:    []string{"risk"},
			JobType:     "ai-adhoc",
			Description: "Risk scan",
			Params:      map[string]string{"Skill": "ygs-risk-scan"},
		},
		{
			Triggers:    []string{"merge-queue", "mq"},
			JobType:     "ai-merge-queue",
			IdVar:       "RepoUrl",
			Description: "Merge queue analysis",
		},
	}
}

func Test_Should_Route_Standup_Verb(t *testing.T) {
	// GIVEN a router with standard routes
	router := NewCommandRouter(testRoutes())

	// WHEN routing "standup"
	result, isBuiltin, err := router.Route("standup")

	// THEN it maps to ai-standup-jira
	require.NoError(t, err)
	require.False(t, isBuiltin)
	require.Equal(t, "ai-standup-jira", result.JobType)
	require.Equal(t, "", result.Trailing)
}

func Test_Should_Route_Status_Alias(t *testing.T) {
	// GIVEN a router with standard routes
	router := NewCommandRouter(testRoutes())

	// WHEN routing "status" (alias for standup)
	result, isBuiltin, err := router.Route("status")

	// THEN it maps to ai-standup-jira
	require.NoError(t, err)
	require.False(t, isBuiltin)
	require.Equal(t, "ai-standup-jira", result.JobType)
	require.Equal(t, "", result.Trailing)
}

func Test_Should_Route_Adhoc_With_Trailing_Prompt(t *testing.T) {
	// GIVEN a router with standard routes
	router := NewCommandRouter(testRoutes())

	// WHEN routing "adhoc fix the login bug"
	result, isBuiltin, err := router.Route("adhoc fix the login bug")

	// THEN jobType is ai-adhoc, trailing is the prompt, IdVar is Prompt
	require.NoError(t, err)
	require.False(t, isBuiltin)
	require.Equal(t, "ai-adhoc", result.JobType)
	require.Equal(t, "fix the login bug", result.Trailing)
	require.Equal(t, "Prompt", result.IdVar)
}

func Test_Should_Route_Implement_With_Issue_ID(t *testing.T) {
	// GIVEN a router with standard routes
	router := NewCommandRouter(testRoutes())

	// WHEN routing "implement AB-42"
	result, isBuiltin, err := router.Route("implement AB-42")

	// THEN jobType is ai-jira-implement, trailing is the issue ID, IdVar is IssueNumber
	require.NoError(t, err)
	require.False(t, isBuiltin)
	require.Equal(t, "ai-jira-implement", result.JobType)
	require.Equal(t, "AB-42", result.Trailing)
	require.Equal(t, "IssueNumber", result.IdVar)
}

func Test_Should_Route_Fixed_Params_Passed_Through(t *testing.T) {
	// GIVEN a router where a route has fixed Params
	router := NewCommandRouter(testRoutes())

	// WHEN routing "risk"
	result, isBuiltin, err := router.Route("risk")

	// THEN fixed Params are present on the result unchanged
	require.NoError(t, err)
	require.False(t, isBuiltin)
	require.Equal(t, "ai-adhoc", result.JobType)
	require.Equal(t, "ygs-risk-scan", result.Params["Skill"])
}

func Test_Should_Route_Unknown_Returns_Error(t *testing.T) {
	// GIVEN a router with standard routes
	router := NewCommandRouter(testRoutes())

	// WHEN routing an unknown command
	_, isBuiltin, err := router.Route("xyzzy")

	// THEN ErrUnknownCommand is returned
	require.ErrorIs(t, err, ErrUnknownCommand)
	require.False(t, isBuiltin)
}

func Test_Should_Route_Empty_Returns_Error(t *testing.T) {
	// GIVEN a router with standard routes
	router := NewCommandRouter(testRoutes())

	// WHEN routing empty text
	_, _, err := router.Route("")

	// THEN ErrUnknownCommand is returned
	require.ErrorIs(t, err, ErrUnknownCommand)
}

func Test_Should_Identify_Setup_As_Builtin(t *testing.T) {
	// GIVEN a router with standard routes
	router := NewCommandRouter(testRoutes())

	// WHEN routing "setup"
	result, isBuiltin, err := router.Route("setup")

	// THEN isBuiltin is true and no error
	require.NoError(t, err)
	require.True(t, isBuiltin)
	require.Nil(t, result)
}

func Test_Should_Identify_Help_As_Builtin(t *testing.T) {
	// GIVEN a router with standard routes
	router := NewCommandRouter(testRoutes())

	// WHEN routing "help"
	_, isBuiltin, err := router.Route("help")

	// THEN isBuiltin is true
	require.NoError(t, err)
	require.True(t, isBuiltin)
}

func Test_Should_Route_Case_Insensitive(t *testing.T) {
	// GIVEN a router with standard routes
	router := NewCommandRouter(testRoutes())

	// WHEN routing with different casing
	r1, _, _ := router.Route("STANDUP")
	r2, _, _ := router.Route("Standup")
	r3, _, _ := router.Route("standup")

	// THEN all map to the same job type
	require.Equal(t, "ai-standup-jira", r1.JobType)
	require.Equal(t, "ai-standup-jira", r2.JobType)
	require.Equal(t, "ai-standup-jira", r3.JobType)
}

// DetectTracker tests

func Test_DetectTracker_Github_URL(t *testing.T) {
	require.Equal(t, "github", DetectTracker("implement https://github.com/bhatti/todo-sample/issues/2"))
}

func Test_DetectTracker_Github_Keyword(t *testing.T) {
	require.Equal(t, "github", DetectTracker("implement github issue #5"))
}

func Test_DetectTracker_GH_Abbreviation(t *testing.T) {
	require.Equal(t, "github", DetectTracker("fix gh #42"))
}

func Test_DetectTracker_Jira_URL(t *testing.T) {
	require.Equal(t, "jira", DetectTracker("implement https://myorg.atlassian.net/browse/PROJ-123"))
}

func Test_DetectTracker_Bitbucket_URL(t *testing.T) {
	require.Equal(t, "jira", DetectTracker("review https://bitbucket.org/myteam/myrepo/pull-requests/7"))
}

func Test_DetectTracker_Jira_Keyword(t *testing.T) {
	require.Equal(t, "jira", DetectTracker("implement jira issue ABC-42"))
}

func Test_DetectTracker_Empty(t *testing.T) {
	require.Equal(t, "", DetectTracker("implement ABC-42"))
}

func Test_DetectTracker_Github_Takes_Precedence(t *testing.T) {
	// when both appear, github wins
	require.Equal(t, "github", DetectTracker("implement github.com/repo/issues/1 jira"))
}

func Test_DetectTracker_GH_Not_Matched_As_Substring(t *testing.T) {
	// "gh" inside another word must not match
	require.Equal(t, "", DetectTracker("implement nightly build"))
	require.Equal(t, "", DetectTracker("implement highlight issue"))
}

// RouteResult.ResolveJobType tests

func Test_ResolveJobType_Uses_Variant_When_Tracker_Matches(t *testing.T) {
	result := &RouteResult{
		JobType:         "ai-jira-implement",
		TrackerVariants: map[string]string{"github": "ai-gh-implement", "jira": "ai-jira-implement"},
	}
	require.Equal(t, "ai-gh-implement", result.ResolveJobType("github"))
	require.Equal(t, "ai-jira-implement", result.ResolveJobType("jira"))
}

func Test_ResolveJobType_Falls_Back_To_Default_When_No_Match(t *testing.T) {
	result := &RouteResult{
		JobType:         "ai-jira-implement",
		TrackerVariants: map[string]string{"github": "ai-gh-implement"},
	}
	// tracker "linear" has no variant — use JobType
	require.Equal(t, "ai-jira-implement", result.ResolveJobType("linear"))
}

func Test_ResolveJobType_Falls_Back_When_Tracker_Empty(t *testing.T) {
	result := &RouteResult{
		JobType:         "ai-jira-implement",
		TrackerVariants: map[string]string{"github": "ai-gh-implement"},
	}
	require.Equal(t, "ai-jira-implement", result.ResolveJobType(""))
}

func Test_ResolveJobType_Falls_Back_When_No_Variants(t *testing.T) {
	result := &RouteResult{JobType: "ai-standup-jira"}
	require.Equal(t, "ai-standup-jira", result.ResolveJobType("github"))
}

func Test_ResolveJobType_Falls_Back_When_Variant_Value_Is_Empty(t *testing.T) {
	// A misconfigured route with a blank variant value must fall back to JobType,
	// not return "" and cause a downstream validation error.
	result := &RouteResult{
		JobType:         "ai-jira-implement",
		TrackerVariants: map[string]string{"github": ""},
	}
	require.Equal(t, "ai-jira-implement", result.ResolveJobType("github"))
}

// End-to-end: route + tracker resolution

func Test_Should_Route_Github_URL_To_GH_Implement(t *testing.T) {
	// GIVEN a router with tracker_variants on the implement route
	router := NewCommandRouter(testRoutes())

	// WHEN routing a GitHub URL
	result, _, err := router.Route("implement https://github.com/bhatti/todo-sample/issues/2")
	require.NoError(t, err)

	// THEN the base job type is jira (the default)
	require.Equal(t, "ai-jira-implement", result.JobType)

	// AND resolving with the detected tracker gives the github variant
	tracker := DetectTracker("implement https://github.com/bhatti/todo-sample/issues/2")
	require.Equal(t, "github", tracker)
	require.Equal(t, "ai-gh-implement", result.ResolveJobType(tracker))
}

func Test_Should_Route_Jira_Key_To_Jira_Implement(t *testing.T) {
	router := NewCommandRouter(testRoutes())
	result, _, err := router.Route("implement ABC-42")
	require.NoError(t, err)

	tracker := DetectTracker("implement ABC-42")
	require.Equal(t, "", tracker)
	// no tracker detected, no org default → falls back to JobType
	require.Equal(t, "ai-jira-implement", result.ResolveJobType(tracker))
}

func Test_Should_Route_Github_PR_To_GH_Review(t *testing.T) {
	router := NewCommandRouter(testRoutes())
	result, _, err := router.Route("review https://github.com/org/repo/pull/99")
	require.NoError(t, err)

	tracker := DetectTracker("review https://github.com/org/repo/pull/99")
	require.Equal(t, "github", tracker)
	require.Equal(t, "ai-gh-review", result.ResolveJobType(tracker))
}

func Test_Should_Route_Org_Default_Tracker_Applied(t *testing.T) {
	// GIVEN no tracker signal in text, org default is "github"
	router := NewCommandRouter(testRoutes())
	result, _, err := router.Route("implement PROJ-5")
	require.NoError(t, err)

	// WHEN text has no tracker but org says "github"
	tracker := DetectTracker("implement PROJ-5")
	require.Equal(t, "", tracker) // no signal in text
	// caller (dispatch) would fall back to defaultTracker → "github"
	require.Equal(t, "ai-gh-implement", result.ResolveJobType("github"))
}

// "@bot setup <code>" — "setup" is a builtin verb so the router classifies it
// as builtin regardless of trailing text. dispatch() further intercepts
// "setup <code>" to do the code exchange before route lookup.
func Test_Should_Detect_Setup_With_Code_As_Builtin(t *testing.T) {
	router := NewCommandRouter(testRoutes())
	result, isBuiltin, err := router.Route("setup abc123")

	// "setup" is in builtinVerbs — must be classified as builtin, not a job route.
	require.NoError(t, err)
	require.True(t, isBuiltin)
	require.Nil(t, result)
}

// ResolveJobType must be consistent across all callers — verifies that the resolved
// job type is the same value that should be used for UNIQUE constraint lookups.
func Test_ResolveJobType_Consistent_For_Constraint_Lookup(t *testing.T) {
	result := &RouteResult{
		JobType:         "ai-jira-implement",
		TrackerVariants: map[string]string{"github": "ai-gh-implement", "jira": "ai-jira-implement"},
	}
	// Simulate what dispatch() does: resolve once, use everywhere.
	resolved := result.ResolveJobType("github")
	require.Equal(t, "ai-gh-implement", resolved)
	// The resolved type must NOT equal the raw default — callers that used
	// result.JobType directly (before this fix) would look up the wrong job.
	require.NotEqual(t, result.JobType, resolved)
}

// --- Routing consistency: route-level DefaultTracker beats DetectTracker ---

// routeDefaultTrackerRoutes returns a test route table that mimics production routes
// where certain prefixed triggers hardcode DefaultTracker in Params.
func routeDefaultTrackerRoutes() []config.SlackRouteConfig {
	return []config.SlackRouteConfig{
		{
			Triggers:    []string{"jira-code-audit"},
			JobType:     "ai-codebase-audit",
			Description: "Jira codebase audit",
			Params:      map[string]string{"DefaultTracker": "jira"},
		},
		{
			Triggers:    []string{"gh-code-audit"},
			JobType:     "ai-codebase-audit",
			Description: "GitHub codebase audit",
			Params:      map[string]string{"DefaultTracker": "github"},
		},
		{
			Triggers:    []string{"pr-audit"},
			JobType:     "ai-gh-pr-audit",
			Description: "PR audit",
			TrackerVariants: map[string]string{
				"github": "ai-gh-pr-audit",
				"jira":   "ai-jira-pr-audit",
			},
		},
	}
}

func Test_RouteParams_DefaultTracker_Set_For_Explicit_Routes(t *testing.T) {
	// GIVEN routes where jira-code-audit and gh-code-audit hardcode DefaultTracker
	router := NewCommandRouter(routeDefaultTrackerRoutes())

	// WHEN routing "jira-code-audit" even with a GitHub URL in the message
	result, _, err := router.Route("jira-code-audit github.com/org/repo")
	require.NoError(t, err)

	// THEN route-level DefaultTracker is "jira"
	require.Equal(t, "jira", result.Params["DefaultTracker"])

	// AND DetectTracker sees "github" from the URL — but service.go must NOT let it
	// overwrite the route-level "jira".  Verify the conflict is observable so callers
	// know to guard against it.
	tracker := DetectTracker("jira-code-audit github.com/org/repo")
	require.Equal(t, "github", tracker)
	// The detected "github" conflicts with route Params "jira" — service.go fix skips
	// the overwrite when Params["DefaultTracker"] is already set.
	_, routeHasTracker := result.Params["DefaultTracker"]
	require.True(t, routeHasTracker, "route must have DefaultTracker set")
}

func Test_RouteParams_DefaultTracker_Not_Present_On_Generic_Route(t *testing.T) {
	// GIVEN the pr-audit route which has no hardcoded DefaultTracker (uses tracker_variants)
	router := NewCommandRouter(routeDefaultTrackerRoutes())

	// WHEN routing "pr-audit"
	result, _, err := router.Route("pr-audit")
	require.NoError(t, err)

	// THEN Params does NOT contain DefaultTracker — service.go should inject detected tracker
	_, routeHasTracker := result.Params["DefaultTracker"]
	require.False(t, routeHasTracker, "generic route must not hardcode DefaultTracker")
}

func Test_DetectTracker_Jira_Code_Audit_With_GH_URL_Returns_Github(t *testing.T) {
	// DetectTracker reads the full message text and returns "github" when it sees a GitHub URL.
	// This test documents the conflict that the service.go guard resolves: even though the
	// trigger is "jira-code-audit", the URL causes DetectTracker to return "github".
	tracker := DetectTracker("jira-code-audit github.com/org/repo")
	require.Equal(t, "github", tracker)
}

// --- PassThroughArgs tests ---

func Test_PassThroughArgs_Propagated_From_Route_Config(t *testing.T) {
	// GIVEN a route with pass_through_args: true
	routes := []config.SlackRouteConfig{
		{
			Triggers:        []string{"skill"},
			JobType:         "ai-skill",
			IdVar:           "RawArgs",
			PassThroughArgs: true,
		},
	}
	router := NewCommandRouter(routes)

	// WHEN routing a skill command with skill-specific flags
	result, _, err := router.Route("skill my-skill --head origin/feature --base stage --branch dev")
	require.NoError(t, err)

	// THEN PassThroughArgs is set on the result
	require.True(t, result.PassThroughArgs)
	// AND the full trailing text is preserved verbatim
	require.Equal(t, "my-skill --head origin/feature --base stage --branch dev", result.Trailing)
}

func Test_PassThroughArgs_False_By_Default(t *testing.T) {
	router := NewCommandRouter(testRoutes())
	result, _, err := router.Route("review https://github.com/org/repo/pull/1 --branch main")
	require.NoError(t, err)
	require.False(t, result.PassThroughArgs)
}

// --- ArgsPrefix tests ---

func Test_ArgsPrefix_Propagated_And_Joined_With_The_Trailing_Text(t *testing.T) {
	// GIVEN a shortcut route for one skill
	router := NewCommandRouter([]config.SlackRouteConfig{{
		Triggers: []string{"sprint-ready"}, JobType: "ai-skill", IdVar: "RawArgs", PassThroughArgs: true, ArgsPrefix: "ygs-sprint-ready",
	}})

	// WHEN routing the shortcut with quoted flag values
	result, _, err := router.Route(`sprint-ready --sprint "Sprint 12" --dry-run`)
	require.NoError(t, err)

	// THEN the prefix is carried and the trailing text is untouched
	require.Equal(t, "ygs-sprint-ready", result.ArgsPrefix)
	require.Equal(t, `--sprint "Sprint 12" --dry-run`, result.Trailing)
	require.Equal(t, `ygs-sprint-ready --sprint "Sprint 12" --dry-run`, result.BoundArgs(result.Trailing))
}

func Test_Trailing_Text_Survives_Leading_Punctuation_Around_The_Trigger(t *testing.T) {
	router := NewCommandRouter([]config.SlackRouteConfig{{
		Triggers: []string{"enrich"}, JobType: "ai-skill", IdVar: "RawArgs", PassThroughArgs: true, ArgsPrefix: "ygs-enrich-ticket",
	}})
	for _, text := range []string{`"enrich PROJ-123 --apply`, "'enrich PROJ-123 --apply", "  \u201cenrich PROJ-123 --apply", "enrich PROJ-123 --apply"} {
		result, _, err := router.Route(text)
		require.NoError(t, err, text)
		require.Equal(t, "ygs-enrich-ticket PROJ-123 --apply", result.BoundArgs(result.Trailing), text)
	}
}

func Test_BoundArgs_Handles_Missing_Prefix_And_Missing_Trailing(t *testing.T) {
	require.Equal(t, "just the trailing", (&RouteResult{}).BoundArgs("just the trailing"))
	require.Equal(t, "ygs-enrich-ticket", (&RouteResult{ArgsPrefix: "ygs-enrich-ticket"}).BoundArgs(""))
	require.Equal(t, "", (&RouteResult{}).BoundArgs(""))
}

// --- extractFlags tests ---

func TestExtractFlags_ModelBecomesAiModelParam(t *testing.T) {
	remaining, flags := extractFlags("--model high what is new")
	require.Equal(t, "what is new", remaining)
	require.Equal(t, map[string]string{"AiModel": "high"}, flags)
}


func Test_ExtractFlags_No_Flags(t *testing.T) {
	remaining, flags := extractFlags("42")
	require.Equal(t, "42", remaining)
	require.Empty(t, flags)
}

func Test_ExtractFlags_Single_Flag(t *testing.T) {
	remaining, flags := extractFlags("--repo https://github.com/org/repo main")
	require.Equal(t, "main", remaining)
	require.Equal(t, "https://github.com/org/repo", flags["Repo"])
}

func Test_ExtractFlags_Multiple_Flags(t *testing.T) {
	remaining, flags := extractFlags("--repo https://github.com/org/repo --branch develop main")
	require.Equal(t, "main", remaining)
	require.Equal(t, "https://github.com/org/repo", flags["Repo"])
	require.Equal(t, "develop", flags["Branch"])
}

func Test_ExtractFlags_Kebab_Case_Flag(t *testing.T) {
	remaining, flags := extractFlags("--base-branch develop 42")
	require.Equal(t, "42", remaining)
	require.Equal(t, "develop", flags["BaseBranch"])
}

func Test_ExtractFlags_Flag_At_End(t *testing.T) {
	remaining, flags := extractFlags("42 --model sonnet")
	require.Equal(t, "42", remaining)
	require.Equal(t, "sonnet", flags["AiModel"])
}

func Test_ExtractFlags_Empty_Input(t *testing.T) {
	remaining, flags := extractFlags("")
	require.Equal(t, "", remaining)
	require.Empty(t, flags)
}

func Test_ExtractFlags_Only_Flags_No_Positional(t *testing.T) {
	remaining, flags := extractFlags("--repo https://github.com/org/repo --branch main")
	require.Equal(t, "", remaining)
	require.Equal(t, "https://github.com/org/repo", flags["Repo"])
	require.Equal(t, "main", flags["Branch"])
}

func Test_ExtractFlags_Consecutive_Dashes_Skipped(t *testing.T) {
	// --flag without a value (followed by another --flag) is treated as positional
	remaining, flags := extractFlags("--repo --branch main")
	require.Equal(t, "--repo", remaining)
	require.Equal(t, "main", flags["Branch"])
}

func Test_ExtractFlags_Slack_Mrkdwn_URL_With_Display(t *testing.T) {
	// Slack wraps typed URLs as <https://example.com|example.com> — must unwrap
	remaining, flags := extractFlags("--repo <https://github.com/org/repo|github.com/org/repo> main")
	require.Equal(t, "main", remaining)
	require.Equal(t, "https://github.com/org/repo", flags["Repo"])
}

func Test_ExtractFlags_Slack_Mrkdwn_URL_Bare(t *testing.T) {
	// Slack may also produce <https://example.com> without display text
	remaining, flags := extractFlags("--repo <https://github.com/org/repo> main")
	require.Equal(t, "main", remaining)
	require.Equal(t, "https://github.com/org/repo", flags["Repo"])
}

func Test_StripSlackURL_With_Display(t *testing.T) {
	require.Equal(t, "https://github.com/org/repo", stripSlackURL("<https://github.com/org/repo|github.com/org/repo>"))
}

func Test_StripSlackURL_Bare(t *testing.T) {
	require.Equal(t, "https://github.com/org/repo", stripSlackURL("<https://github.com/org/repo>"))
}

func Test_StripSlackURL_Plain(t *testing.T) {
	require.Equal(t, "https://github.com/org/repo", stripSlackURL("https://github.com/org/repo"))
}

func Test_IsReservedSlackParam_Blocked(t *testing.T) {
	require.True(t, isReservedSlackParam("SlackChannel"))
	require.True(t, isReservedSlackParam("SlackThreadTs"))
	require.True(t, isReservedSlackParam("SlackUserId"))
	require.True(t, isReservedSlackParam("UserTag"))
}

func Test_IsReservedSlackParam_Allowed(t *testing.T) {
	require.False(t, isReservedSlackParam("Repo"))
	require.False(t, isReservedSlackParam("Branch"))
	require.False(t, isReservedSlackParam("Model"))
	require.False(t, isReservedSlackParam("DefaultTracker"))
}

func Test_FlagToPascal_Simple(t *testing.T) {
	require.Equal(t, "Repo", flagToPascal("repo"))
	require.Equal(t, "Branch", flagToPascal("branch"))
	require.Equal(t, "Model", flagToPascal("model"))
}

func Test_FlagToPascal_Kebab(t *testing.T) {
	require.Equal(t, "BaseBranch", flagToPascal("base-branch"))
	require.Equal(t, "PrNumber", flagToPascal("pr-number"))
}

func Test_ExtractFlags_TargetAlias(t *testing.T) {
	// --target is a short alias for --target-branch; must produce TargetBranch job var
	remaining, flags := extractFlags("--target stage some-repo")
	require.Equal(t, "some-repo", remaining)
	require.Equal(t, "stage", flags["TargetBranch"])
	require.Empty(t, flags["Target"], "--target must not also set Target")
}

func Test_ExtractFlags_TargetBranchFull(t *testing.T) {
	// --target-branch long form still works
	remaining, flags := extractFlags("--target-branch prod")
	require.Equal(t, "", remaining)
	require.Equal(t, "prod", flags["TargetBranch"])
}

func Test_ExtractFlags_SlackURLWithTargetBranch(t *testing.T) {
	// Simulates actual Slack message: URL already unwrapped by extractSlackURL,
	// followed by --target-branch flag
	remaining, flags := extractFlags("https://bitbucket.org/ws/repo/src/dev/ --target-branch stage")
	require.Equal(t, "https://bitbucket.org/ws/repo/src/dev/", remaining)
	require.Equal(t, "stage", flags["TargetBranch"])
}

func Test_ExtractFlags_SlackWrappedURLWithTargetBranch(t *testing.T) {
	// Simulates raw Slack mrkdwn URL + flags (extractSlackURL didn't unwrap because
	// the string doesn't start+end with angle brackets)
	remaining, flags := extractFlags("<https://bitbucket.org/ws/repo/src/dev/|bitbucket.org/ws/repo/src/dev/> --target-branch stage")
	require.Equal(t, "<https://bitbucket.org/ws/repo/src/dev/|bitbucket.org/ws/repo/src/dev/>", remaining)
	require.Equal(t, "stage", flags["TargetBranch"])
}

func Test_MQ_Route_TargetBranch_EndToEnd(t *testing.T) {
	// Simulates the full Slack flow for: @bot mq <url> --target-branch stage
	// After stripMention, the text is: mq <https://bitbucket.org/ws/repo/src/dev/> --target-branch stage
	router := NewCommandRouter(testRoutes())

	text := "mq <https://bitbucket.org/ws/repo/src/dev/> --target-branch stage"
	result, isBuiltin, err := router.Route(text)
	require.NoError(t, err)
	require.False(t, isBuiltin)
	require.Equal(t, "ai-merge-queue", result.JobType)
	require.Equal(t, "RepoUrl", result.IdVar)

	// Simulate service.go lines 694-716: extractSlackURL then extractFlags
	cleanTrailing := extractSlackURL(result.Trailing)
	remaining, flags := extractFlags(cleanTrailing)

	// TargetBranch must be extracted
	require.Equal(t, "stage", flags["TargetBranch"], "TargetBranch must be extracted from --target-branch")

	// Remaining text (positional) becomes the RepoUrl via IdVar binding
	// stripSlackURL should unwrap the angle-bracket URL
	repoUrl := stripSlackURL(remaining)
	require.Equal(t, "https://bitbucket.org/ws/repo/src/dev/", repoUrl, "RepoUrl must be the unwrapped URL")
}

func Test_MQ_Route_TargetAlias_EndToEnd(t *testing.T) {
	// Same flow but with --target alias
	router := NewCommandRouter(testRoutes())

	text := "mq <https://bitbucket.org/ws/repo/src/dev/> --target stage"
	result, _, err := router.Route(text)
	require.NoError(t, err)

	cleanTrailing := extractSlackURL(result.Trailing)
	remaining, flags := extractFlags(cleanTrailing)

	require.Equal(t, "stage", flags["TargetBranch"], "--target alias must produce TargetBranch")
	repoUrl := stripSlackURL(remaining)
	require.Equal(t, "https://bitbucket.org/ws/repo/src/dev/", repoUrl)
}

// TestShippedRoutes_TicketSkills loads the real docs/examples/slack-routes.json: the sprint-ready, enrich and repro shortcuts run the
// ai-skill job with the right skill name in front of the user's arguments, for each tracker.
func TestShippedRoutes_TicketSkills(t *testing.T) {
	b, err := os.ReadFile("../../docs/examples/slack-routes.json")
	require.NoError(t, err)
	var routes []config.SlackRouteConfig
	require.NoError(t, json.Unmarshal(b, &routes))
	router := NewCommandRouter(routes)

	cases := []struct{ text, skill, tracker string }{
		{`sprint-ready --sprint "Sprint 12" --dry-run`, "ygs-sprint-ready", ""},
		{`sprint ready --sprint "Sprint 12"`, "ygs-sprint-ready", ""},
		{`gh sprint-ready --milestone "Sprint 12"`, "ygs-sprint-ready", "github"},
		{`jira sprint-ready --sprint "Sprint 12" --apply`, "ygs-sprint-ready", "jira"},
		{`enrich PROJ-123 --apply`, "ygs-enrich-ticket", ""},
		{`enrich-ticket https://github.com/acme/widgets/issues/42`, "ygs-enrich-ticket", ""},
		{`gh enrich 42 --repo acme/widgets`, "ygs-enrich-ticket", "github"},
		{`jira enrich PROJ-123`, "ygs-enrich-ticket", "jira"},
		{`repro PROJ-123 --baseline-url https://staging.example.com`, "ygs-qa --repro", ""},
	}
	for _, c := range cases {
		result, builtin, err := router.Route(c.text)
		require.NoError(t, err, c.text)
		require.False(t, builtin, c.text)
		require.Equal(t, "ai-skill", result.JobType, c.text)
		require.Equal(t, "RawArgs", result.IdVar, c.text)
		require.True(t, result.PassThroughArgs, c.text)
		require.Equal(t, c.skill, result.ArgsPrefix, c.text)
		require.Equal(t, c.tracker, result.Params["DefaultTracker"], c.text)
	}
	result, _, err := router.Route(`repro PROJ-123 --baseline-url https://staging.example.com`)
	require.NoError(t, err)
	require.Equal(t, "ygs-qa --repro PROJ-123 --baseline-url https://staging.example.com", result.BoundArgs(result.Trailing))
}

// TestShippedRoutes_PrRisk loads the real docs/examples/slack-routes.json: pr-risk (and its scope aliases) run
// ai-pr-risk; the retired gate-review names are not routes any more.
func TestShippedRoutes_PrRisk(t *testing.T) {
	b, err := os.ReadFile("../../docs/examples/slack-routes.json")
	require.NoError(t, err)
	var routes []config.SlackRouteConfig
	require.NoError(t, json.Unmarshal(b, &routes))
	router := NewCommandRouter(routes)
	for _, text := range []string{"pr-risk https://github.com/org/repo/pull/24", "scope 24", "scope-router 24"} {
		res, builtin, err := router.Route(text)
		require.NoError(t, err, text)
		require.False(t, builtin)
		require.Equal(t, "ai-pr-risk", res.JobType, text)
		require.Equal(t, "PRNumber", res.IdVar, text)
	}
	for _, text := range []string{"gate-review 24", "review-gate 24"} { // retired names
		_, _, err := router.Route(text)
		require.ErrorIs(t, err, ErrUnknownCommand, text)
	}
}

// TestShippedRoutes_PrAudit loads the real docs/examples/slack-routes.json: every pr-audit route hands the whole text
// after the trigger to the workflow unmodified (run_pr_audit owns its flag parser), so --reviewers, --dry-run and
// friends are never split into job params or lost.
func TestShippedRoutes_PrAudit(t *testing.T) {
	b, err := os.ReadFile("../../docs/examples/slack-routes.json")
	require.NoError(t, err)
	var routes []config.SlackRouteConfig
	require.NoError(t, json.Unmarshal(b, &routes))
	router := NewCommandRouter(routes)

	args := "https://github.com/org/repo --reviewers alice,bob --n-prs 20 --dry-run"
	cases := []struct{ text, jobType string }{
		{"pr-audit " + args, "ai-gh-pr-audit"},
		{"gh-pr-audit " + args, "ai-gh-pr-audit"},
		{"jira-pr-audit " + args, "ai-jira-pr-audit"},
	}
	for _, c := range cases {
		res, builtin, err := router.Route(c.text)
		require.NoError(t, err, c.text)
		require.False(t, builtin, c.text)
		require.Equal(t, c.jobType, res.JobType, c.text)
		require.Equal(t, "RepoUrl", res.IdVar, c.text)
		require.True(t, res.PassThroughArgs, c.text)
		require.Equal(t, args, res.Trailing, c.text)
	}
}

// TestShippedRoutes_FlagsReachTheJob loads the real docs/examples/slack-routes.json: prs, standup and open-prs hand the whole
// text after the trigger to the job as RawArgs (their scripts own the flag parsing), so --me, --reviewing, --repo, --label and
// --target-branch are never split into job params or dropped.
func TestShippedRoutes_FlagsReachTheJob(t *testing.T) {
	b, err := os.ReadFile("../../docs/examples/slack-routes.json")
	require.NoError(t, err)
	var routes []config.SlackRouteConfig
	require.NoError(t, json.Unmarshal(b, &routes))
	router := NewCommandRouter(routes)

	cases := []struct{ text, jobType, trailing string }{
		{"prs", "ai-adhoc", ""},
		{"prs --reviewing", "ai-adhoc", "--reviewing"},
		{"prs --me --reviewing", "ai-adhoc", "--me --reviewing"},
		{"open prs --reviewing", "ai-adhoc", "--reviewing"},
		{"gh prs --me", "ai-adhoc", "--me"},
		{"jira pr queue --reviewing --me", "ai-adhoc", "--reviewing --me"},
		{"standup --me", "ai-standup-jira", "--me"},
		{"open-prs --repo https://bitbucket.org/o/r --label ready --target-branch main", "ai-open-prs", "--repo https://bitbucket.org/o/r --label ready --target-branch main"},
	}
	for _, c := range cases {
		res, builtin, err := router.Route(c.text)
		require.NoError(t, err, c.text)
		require.False(t, builtin, c.text)
		require.Equal(t, c.jobType, res.JobType, c.text)
		require.Equal(t, "RawArgs", res.IdVar, c.text)
		require.True(t, res.PassThroughArgs, c.text)
		require.Equal(t, c.trailing, res.Trailing, c.text)
	}
}
