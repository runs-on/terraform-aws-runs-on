package validationimage

import (
	"testing"
)

func TestBuildTag(t *testing.T) {
	tests := []struct {
		name string
		ctx  TagContext
		want string
	}{
		{
			name: "local",
			ctx: TagContext{
				Version:   "v2.12.1",
				Scenario:  ScenarioBasic,
				GitSHA:    "1234567890abcdef",
				LocalUser: "Jane Doe",
				Timestamp: 1700000000,
			},
			want: "v2.12.1-terraform-basic-local-jane-doe-1234567890ab-1700000000",
		},
		{
			name: "CI PR",
			ctx: TagContext{
				Version:  "v2.12.1",
				Scenario: ScenarioPrivate,
				GitSHA:   "abcdef1234567890",
				IsCI:     true,
				PRNumber: "42",
			},
			want: "v2.12.1-terraform-private-pr-42-abcdef123456",
		},
		{
			name: "CI main",
			ctx: TagContext{
				Version:  "v2.12.1",
				Scenario: ScenarioFull,
				GitSHA:   "fedcba6543210000",
				IsCI:     true,
			},
			want: "v2.12.1-terraform-full-main-fedcba654321",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			tag, err := BuildTag(tc.ctx)
			if err != nil {
				t.Fatalf("BuildTag returned error: %v", err)
			}
			if tag != tc.want {
				t.Fatalf("BuildTag() = %q, want %q", tag, tc.want)
			}
		})
	}
}

func TestRequiredEnvVarsDirect(t *testing.T) {
	tests := []struct {
		name           string
		scenario       string
		mode           EnvMode
		wantPresent    []string
		wantUnexpected []string
	}{
		{
			name:     "direct integration",
			scenario: ScenarioIntegration,
			mode:     EnvModeDirect,
			wantPresent: []string{
				"RUNS_ON_LICENSE_KEY",
				"RUNS_ON_APP_IMAGE",
				"RUNS_ON_APP_TAG",
				"RUNS_ON_TEST_REPO",
				"RUNS_ON_TEST_WORKFLOW",
				"GITHUB_APP_ID",
				"GITHUB_APP_PRIVATE_KEY",
				"GITHUB_APP_WEBHOOK_SECRET",
				"GITHUB_APP_CLIENT_ID",
				"GITHUB_APP_CLIENT_SECRET",
			},
		},
		{
			name:           "with CI image omits image vars",
			scenario:       ScenarioBasic,
			mode:           EnvModeWithCIImage,
			wantUnexpected: []string{"RUNS_ON_APP_IMAGE", "RUNS_ON_APP_TAG"},
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			required, err := RequiredEnvVars(tc.scenario, tc.mode)
			if err != nil {
				t.Fatalf("RequiredEnvVars returned error: %v", err)
			}

			found := map[string]bool{}
			for _, name := range required {
				found[name] = true
			}
			for _, want := range tc.wantPresent {
				if !found[want] {
					t.Fatalf("required env vars missing %q from %#v", want, required)
				}
			}
			for _, unexpected := range tc.wantUnexpected {
				if found[unexpected] {
					t.Fatalf("required env vars unexpectedly included %q", unexpected)
				}
			}
		})
	}
}
