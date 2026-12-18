package test

import (
	"os"
	"regexp"
	"slices"
	"testing"
	"time"

	"github.com/google/go-github/v88/github"
	"github.com/runs-on/terraform-aws-runs-on/modules/flex/test/internal/validationimage"
)

func TestGetTestID(t *testing.T) {
	t.Run("per-job suffix in CI", func(t *testing.T) {
		t.Setenv("GITHUB_RUN_ID", "24502906202")
		t.Setenv("GITHUB_RUN_ATTEMPT", "1")
		t.Setenv("GITHUB_JOB", "terraform-deploy-smoke")
		smokeID := GetTestID()

		t.Setenv("GITHUB_JOB", "terraform-integration-e2e")
		integrationID := GetTestID()

		if smokeID == integrationID {
			t.Fatalf("GetTestID() produced the same id for different jobs: %q", smokeID)
		}
	})

	t.Run("local format", func(t *testing.T) {
		t.Setenv("GITHUB_RUN_ID", "")
		t.Setenv("GITHUB_RUN_ATTEMPT", "")
		t.Setenv("GITHUB_JOB", "")

		id := GetTestID()
		if !regexp.MustCompile(`^\d+-[0-9a-f]{8}$`).MatchString(id) {
			t.Fatalf("GetTestID() = %q, want unix-seconds plus 8 hex digits", id)
		}
	})
}

// The janitor's run-scoped cleanup (tools/terratest-janitor) parses this
// layout to find the stacks of one CI job.
func TestTerratestStateKeyScopesCIStacksToTheirJob(t *testing.T) {
	t.Setenv("GITHUB_RUN_ID", "24502906202")
	t.Setenv("GITHUB_JOB", "terraform-deploy-smoke")
	if got, want := terratestStateKey("test-24502906202-82a60efe", "module"), "terratest/24502906202/terraform-deploy-smoke/test-24502906202-82a60efe/module.tfstate"; got != want {
		t.Errorf("CI key = %q, want %q", got, want)
	}

	t.Setenv("GITHUB_RUN_ID", "")
	t.Setenv("GITHUB_JOB", "")
	if got, want := terratestStateKey("test-1776289229-0a1b2c3d", "vpc"), "terratest/local/test-1776289229-0a1b2c3d/vpc.tfstate"; got != want {
		t.Errorf("local key = %q, want %q", got, want)
	}
}

func TestGetGithubOrg(t *testing.T) {
	tests := []struct {
		name      string
		githubOrg string
		testRepo  string
		want      string
	}{
		{name: "prefers explicit org", githubOrg: "explicit-org", testRepo: "runs-on/monorepo", want: "explicit-org"},
		{name: "falls back to test repo owner", githubOrg: "", testRepo: "runs-on/monorepo", want: "runs-on"},
		{name: "missing source returns empty", githubOrg: "", testRepo: "", want: ""},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("GITHUB_ORG", tc.githubOrg)
			t.Setenv("RUNS_ON_TEST_REPO", tc.testRepo)
			if got := getGithubOrg(); got != tc.want {
				t.Fatalf("getGithubOrg() = %q, want %q", got, tc.want)
			}
		})
	}
}

func TestRequiredValidationEnvRequiresGithubOrgSource(t *testing.T) {
	t.Setenv("GITHUB_ORG", "")
	t.Setenv("RUNS_ON_TEST_REPO", "")

	required, err := requiredValidationEnvVars("basic", validationimage.EnvModeDirect)
	if err != nil {
		t.Fatalf("requiredValidationEnvVars() error = %v", err)
	}

	missing := validationimage.MissingEnvVars(required, os.Getenv)
	if !slices.Contains(missing, "GITHUB_ORG or RUNS_ON_TEST_REPO") {
		t.Fatalf("missing env vars = %#v, want GITHUB_ORG or RUNS_ON_TEST_REPO", missing)
	}
}

func TestWorkflowRunMatches(t *testing.T) {
	startTime := time.Date(2026, 4, 27, 19, 19, 24, 0, time.UTC)
	tests := []struct {
		name      string
		createdAt time.Time
		path      string
		stackEnv  string
		want      bool
	}{
		{
			name:      "matches successful integration run",
			createdAt: startTime.Add(2 * time.Minute),
			path:      ".github/workflows/terraform-integration-runner.yml",
			stackEnv:  "test-25014300664-e564af50",
			want:      true,
		},
		{
			name:      "ignores old runs",
			createdAt: startTime.Add(-3 * time.Minute),
			path:      ".github/workflows/terraform-integration-runner.yml",
			stackEnv:  "test-25014300664-e564af50",
			want:      false,
		},
		{
			name:      "ignores wrong workflow path",
			createdAt: startTime.Add(time.Minute),
			path:      ".github/workflows/e2e-test.yml",
			stackEnv:  "test-25014300664-e564af50",
			want:      false,
		},
		{
			name:      "ignores wrong stack env",
			createdAt: startTime.Add(time.Minute),
			path:      ".github/workflows/terraform-integration-runner.yml",
			stackEnv:  "test-other",
			want:      false,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			run := workflowRunFixture(tc.createdAt, tc.path)
			if got := workflowRunMatches(run, "terraform-integration-runner.yml", tc.stackEnv, "main", startTime); got != tc.want {
				t.Fatalf("workflowRunMatches() = %v, want %v", got, tc.want)
			}
		})
	}
}

func workflowRunFixture(createdAt time.Time, path string) *github.WorkflowRun {
	return &github.WorkflowRun{
		ID:           new(int64(25014815906)),
		Name:         new("Terraform / Integration Runner"),
		Path:         new(path),
		Event:        new("workflow_dispatch"),
		DisplayTitle: new("Terraform / Integration Runner (test-25014300664-e564af50)"),
		HeadBranch:   new("main"),
		HeadSHA:      new("e1aae998eb2dc74b5ac3dcfdb0804899f0c14f97"),
		HTMLURL:      new("https://github.com/runs-on/server/actions/runs/25014815906"),
		CreatedAt:    &github.Timestamp{Time: createdAt},
		Status:       new("completed"),
		Conclusion:   new("success"),
	}
}
