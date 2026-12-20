// Copyright 2026 Metacraft Labs
//
//    Licensed under the Apache License, Version 2.0 (the "License"); you may
//    not use this file except in compliance with the License. You may obtain
//    a copy of the License at
//
//         http://www.apache.org/licenses/LICENSE-2.0
//
//    Unless required by applicable law or agreed to in writing, software
//    distributed under the License is distributed on an "AS IS" BASIS, WITHOUT
//    WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the
//    License for the specific language governing permissions and limitations
//    under the License.

package provider

// Tests for the per-pool runner environment (runner_environment.go).
//
// The executed tests reuse the wrapper harness of
// runner_version_guard_wrapper_test.go: GARM's real wrapper and github_linux
// template (verbatim fixtures), a fake metadata/callback API, and the
// substitutions named there. The served script is cut right after its JIT
// credential download step instead of at the configuration step, because the
// runner environment is written immediately before that step.

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	commonParams "github.com/cloudbase/garm-provider-common/params"

	"github.com/metacraft-labs/garm-provider-vmharness/internal/config"
)

const laneMarkerSpec = `{"runner_environment":{"MCL_DEPLOY_LANE_RUNNER":"1"}}`

// withSpecs merges extra into the pool's extra specs (GARM's wrapper included,
// when already set), as GARM's MaybeAddWrapperToExtraSpecs leaves them.
func withSpecs(t *testing.T, params commonParams.BootstrapInstance, extra string) commonParams.BootstrapInstance {
	t.Helper()
	merged := map[string]json.RawMessage{}
	if len(params.ExtraSpecs) > 0 {
		if err := json.Unmarshal(params.ExtraSpecs, &merged); err != nil {
			t.Fatal(err)
		}
	}
	var add map[string]json.RawMessage
	if err := json.Unmarshal([]byte(extra), &add); err != nil {
		t.Fatalf("test extra specs %s: %v", extra, err)
	}
	for k, v := range add {
		merged[k] = v
	}
	out, err := json.Marshal(merged)
	if err != nil {
		t.Fatal(err)
	}
	params.ExtraSpecs = out
	return params
}

func TestParseRunnerEnvironment(t *testing.T) {
	for _, c := range []struct {
		name  string
		specs string
		want  string // "NAME=value" lines, sorted; "" = none
	}{
		{"no-extra-specs", "", ""},
		{"empty-object", "{}", ""},
		{"null", "null", ""},
		{"other-keys-only", `{"source_image":"x","runner_install_template":"IyEvYmluL2Jhc2gK"}`, ""},
		{"lane-marker", laneMarkerSpec, "MCL_DEPLOY_LANE_RUNNER=1"},
		{"sorted-and-literal", `{"runner_environment":{"B_2":"x y $HOME 'q' \"d\" \\ #","_A":"=v="}}`, "B_2=x y $HOME 'q' \"d\" \\ #\n_A==v="},
		{"empty-environment", `{"runner_environment":{}}`, ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			vars, err := parseRunnerEnvironment(json.RawMessage(c.specs))
			if err != nil {
				t.Fatalf("parse %s: %v", c.specs, err)
			}
			var got []string
			for _, v := range vars {
				got = append(got, v.Name+"="+v.Value)
			}
			if strings.Join(got, "\n") != c.want {
				t.Fatalf("parse %s = %q, want %q", c.specs, got, c.want)
			}
		})
	}
}

// Every malformed declaration is refused, and the refusal never echoes the
// value.
func TestParseRunnerEnvironmentRejects(t *testing.T) {
	for _, c := range []struct {
		name  string
		specs string
	}{
		{"not-an-object", `[]`},
		{"not-json", `{`},
		{"environment-null", `{"runner_environment":null}`},
		{"environment-string", `{"runner_environment":"MCL_DEPLOY_LANE_RUNNER=1"}`},
		{"environment-list", `{"runner_environment":["MCL_DEPLOY_LANE_RUNNER=1"]}`},
		{"lowercase-name", `{"runner_environment":{"mcl_lane":"1"}}`},
		{"leading-digit", `{"runner_environment":{"1LANE":"1"}}`},
		{"dash", `{"runner_environment":{"MCL-LANE":"1"}}`},
		{"equals-in-name", `{"runner_environment":{"A=B":"1"}}`},
		{"space-in-name", `{"runner_environment":{"A B":"1"}}`},
		{"newline-in-name", `{"runner_environment":{"A\nB":"1"}}`},
		{"empty-name", `{"runner_environment":{"":"1"}}`},
		{"non-ascii-name", `{"runner_environment":{"ÄB":"1"}}`},
		{"number-value", `{"runner_environment":{"LANE":1}}`},
		{"bool-value", `{"runner_environment":{"LANE":true}}`},
		{"null-value", `{"runner_environment":{"LANE":null}}`},
		{"object-value", `{"runner_environment":{"LANE":{}}}`},
		{"empty-value", `{"runner_environment":{"LANE":""}}`},
		{"newline-value", `{"runner_environment":{"LANE":"1\nEVIL=1"}}`},
		{"cr-value", `{"runner_environment":{"LANE":"1\r"}}`},
		{"tab-value", `{"runner_environment":{"LANE":"a\tb"}}`},
		{"nul-value", `{"runner_environment":{"LANE":"a\u0000b"}}`},
		{"del-value", `{"runner_environment":{"LANE":"a\u007fb"}}`},
		{"c1-value", `{"runner_environment":{"LANE":"a\u0085b"}}`},
		{"invalid-utf8-value", "{\"runner_environment\":{\"LANE\":\"a\xffb\"}}"},
	} {
		t.Run(c.name, func(t *testing.T) {
			vars, err := parseRunnerEnvironment(json.RawMessage(c.specs))
			if err == nil {
				t.Fatalf("parse %q accepted: %+v", c.specs, vars)
			}
			if strings.Contains(err.Error(), "EVIL") {
				t.Fatalf("error echoes the value: %v", err)
			}
		})
	}
}

// remoteIncusLinuxParams is a remote-incus Linux create as GARM sends it: JIT,
// GARM's wrapper as runner_install_template.
func remoteIncusLinuxParams(t *testing.T) commonParams.BootstrapInstance {
	t.Helper()
	file := "actions-runner-linux-x64-" + offeredVersion + ".tar.gz"
	params := guardBootstrap(commonParams.Linux, commonParams.Amd64, "linux", "x64", file, releaseURL(file))
	return withGarmWrapper(t, params, garmWrapper(t, commonParams.Linux, params.MetadataURL, params.CallbackURL))
}

func renderRemote(t *testing.T, params commonParams.BootstrapInstance) (string, error) {
	t.Helper()
	tools, err := pickTools(params)
	if err != nil {
		t.Fatal(err)
	}
	out, err := renderRunnerBootstrapForBackend(config.BackendRemote, params, tools, params.Name)
	return string(out), err
}

// The wrapper carries the environment splice exactly when the pool asks for
// it, with exactly the pool's variables; a generic pool's bootstrap is what it
// was without the feature.
func TestRunnerEnvironmentReachesGarmWrapper(t *testing.T) {
	generic := remoteIncusLinuxParams(t)
	genericOut, err := renderRemote(t, generic)
	if err != nil {
		t.Fatalf("generic render: %v", err)
	}
	for _, forbidden := range []string{runnerEnvironmentSpliceMarker, runnerEnvironmentMarker, "MCL_DEPLOY_LANE_RUNNER", ".env"} {
		if strings.Contains(genericOut, forbidden) {
			t.Fatalf("generic pool bootstrap contains %q:\n%s", forbidden, genericOut)
		}
	}
	emptyOut, err := renderRemote(t, withSpecs(t, generic, `{"runner_environment":{}}`))
	if err != nil {
		t.Fatalf("empty-environment render: %v", err)
	}
	if emptyOut != genericOut {
		t.Fatalf("an empty runner_environment changed the bootstrap:\n%s", emptyOut)
	}

	laneOut, err := renderRemote(t, withSpecs(t, generic, laneMarkerSpec))
	if err != nil {
		t.Fatalf("lane render: %v", err)
	}
	if n := strings.Count(laneOut, runnerEnvironmentSpliceMarker); n != 1 {
		t.Fatalf("lane bootstrap carries %d environment splices, want 1:\n%s", n, laneOut)
	}
	writes := 0
	for _, l := range strings.Split(laneOut, "\n") {
		if strings.HasPrefix(l, "printf '%s\\n' ") {
			writes++
			if want := `printf '%s\n' 'MCL_DEPLOY_LANE_RUNNER=1' >> "$GARM_RUNNER_ENV_FILE"`; !strings.HasPrefix(l, want) {
				t.Fatalf("lane bootstrap writes %q, want %q", l, want)
			}
		}
	}
	if writes != 1 {
		t.Fatalf("lane bootstrap writes %d variables, want exactly 1:\n%s", writes, laneOut)
	}
	// Apart from the inserted step, the wrapper is the generic one.
	at := strings.Index(laneOut, runnerEnvironmentSpliceMarker)
	end := strings.Index(laneOut, garmLinuxWrapperAnchor)
	if at < 0 || end < at || laneOut[:at]+laneOut[end:] != genericOut {
		t.Fatalf("lane bootstrap differs from the generic one beyond the environment step:\n%s", laneOut)
	}
}

// Routes that cannot carry the variables refuse a pool that asks for them,
// and keep rendering for a pool that does not.
func TestRunnerEnvironmentRefusedWhereItCannotBeDelivered(t *testing.T) {
	winFile := "actions-runner-win-x64-" + offeredVersion + ".zip"
	tartFile := "actions-runner-linux-arm64-" + offeredVersion + ".tar.gz"
	osxFile := "actions-runner-osx-arm64-" + offeredVersion + ".tar.gz"
	linuxFile := "actions-runner-linux-x64-" + offeredVersion + ".tar.gz"
	windows := guardBootstrap(commonParams.Windows, commonParams.Amd64, "win", "x64", winFile, releaseURL(winFile))
	cases := []struct {
		name    string
		backend config.BackendKind
		params  commonParams.BootstrapInstance
	}{
		{"windows-wrapper", config.BackendRemote, withGarmWrapper(t, windows, garmWrapper(t, commonParams.Windows, windows.MetadataURL, windows.CallbackURL))},
		{"windows-own-template", config.BackendQemuWindowsArm, windows},
		{"tart-linux-own-template", config.BackendTartLinuxArm, guardBootstrap(commonParams.Linux, commonParams.Arm64, "linux", "arm64", tartFile, releaseURL(tartFile))},
		{"macos-own-template", config.BackendRemote, guardBootstrap(commonParams.OSType("macos"), commonParams.Arm64, "osx", "arm64", osxFile, releaseURL(osxFile))},
		{"linux-custom-template", config.BackendRemote, withGarmWrapper(t, guardBootstrap(commonParams.Linux, commonParams.Amd64, "linux", "x64", linuxFile, releaseURL(linuxFile)), "#!/bin/bash\ncurl \"$METADATA_URL/install-script/\" | bash\n")},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			tools, err := pickTools(c.params)
			if err != nil {
				t.Fatal(err)
			}
			if _, err := renderRunnerBootstrapForBackend(c.backend, c.params, tools, c.params.Name); err != nil {
				t.Fatalf("without runner_environment: %v", err)
			}
			lane := withSpecs(t, c.params, laneMarkerSpec)
			if out, err := renderRunnerBootstrapForBackend(c.backend, lane, tools, lane.Name); err == nil {
				t.Fatalf("runner_environment accepted on a route that cannot deliver it:\n%s", out)
			}
		})
	}
}

// Without GARM's wrapper (garm-provider-common renders upstream's template
// itself) the step goes straight into the script, between the runner-home
// decision and the configuration step.
func TestRunnerEnvironmentInUpstreamTemplate(t *testing.T) {
	file := "actions-runner-linux-x64-" + offeredVersion + ".tar.gz"
	params := withSpecs(t, guardBootstrap(commonParams.Linux, commonParams.Amd64, "linux", "x64", file, releaseURL(file)), laneMarkerSpec)
	tools, err := pickTools(params)
	if err != nil {
		t.Fatal(err)
	}
	out, err := renderRunnerBootstrapForBackend(config.BackendIncus, params, tools, params.Name)
	if err != nil {
		t.Fatalf("render: %v", err)
	}
	text := string(out)
	if n := strings.Count(text, runnerEnvironmentMarker); n != 1 {
		t.Fatalf("environment step appears %d times, want 1:\n%s", n, text)
	}
	decision := strings.Index(text, upstreamLinuxGuardAnchor)
	step := strings.Index(text, runnerEnvironmentMarker)
	configure := strings.Index(text, runnerEnvironmentAnchor)
	if !(decision >= 0 && decision < step && step < configure) {
		t.Fatalf("environment step must sit between the runner-home decision and the configuration step (%d, %d, %d):\n%s", decision, step, configure, text)
	}
}

func TestRunnerEnvironmentValidatePoolInfo(t *testing.T) {
	p, err := NewWithConfig(&config.Config{Backend: config.BackendRemote, Remote: &config.RemoteConfig{Endpoint: "127.0.0.1:1", TargetBackend: "incus", AuthToken: "t"}})
	if err != nil {
		t.Fatal(err)
	}
	for _, ok := range []string{"", "{}", laneMarkerSpec} {
		if err := p.ValidatePoolInfo(context.Background(), "golden", "", "", ok); err != nil {
			t.Fatalf("ValidatePoolInfo(%s): %v", ok, err)
		}
	}
	for _, bad := range []string{`{"runner_environment":{"lane":"1"}}`, `{"runner_environment":{"LANE":"1\n"}}`, `{"runner_environment":{"LANE":1}}`} {
		if err := p.ValidatePoolInfo(context.Background(), "golden", "", "", bad); err == nil {
			t.Fatalf("ValidatePoolInfo(%s) accepted", bad)
		}
	}
}

// CreateInstance over the real remote wire: a malformed declaration never
// reaches the serve daemon, and the lane pool's user_data carries the step.
func TestRunnerEnvironmentRemoteCreate(t *testing.T) {
	var (
		mu       sync.Mutex
		userData string
		execs    int
	)
	serve := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var request struct {
			UserData string `json:"userData"`
		}
		_ = json.NewDecoder(r.Body).Decode(&request)
		mu.Lock()
		execs++
		if request.UserData != "" {
			userData = request.UserData
		}
		mu.Unlock()
		w.Header().Set("Content-Type", "application/x-ndjson")
		_, _ = w.Write([]byte("{\"v\":\"1\",\"type\":\"exit\",\"code\":0}\n"))
	}))
	defer serve.Close()
	p, err := NewWithConfig(&config.Config{
		Backend: config.BackendRemote,
		Remote:  &config.RemoteConfig{Endpoint: strings.TrimPrefix(serve.URL, "http://"), TargetBackend: "incus", AuthToken: "t"},
	})
	if err != nil {
		t.Fatal(err)
	}
	params := remoteIncusLinuxParams(t)
	params.Image = "golden"

	bad := withSpecs(t, params, `{"runner_environment":{"MCL_DEPLOY_LANE_RUNNER":"1\nX=1"}}`)
	if _, err := p.CreateInstance(context.Background(), bad); err == nil {
		t.Fatal("CreateInstance accepted a value with a newline")
	}
	if execs != 0 {
		t.Fatalf("a refused create reached the serve daemon (%d requests)", execs)
	}

	if _, err := p.CreateInstance(context.Background(), withSpecs(t, params, laneMarkerSpec)); err != nil {
		t.Fatalf("CreateInstance(lane): %v", err)
	}
	mu.Lock()
	defer mu.Unlock()
	if !strings.Contains(userData, runnerEnvironmentSpliceMarker) || !strings.Contains(userData, `'MCL_DEPLOY_LANE_RUNNER=1'`) {
		t.Fatalf("lane user_data lacks the environment step:\n%s", userData)
	}
}

// servedLinuxScriptForEnvironment is servedLinuxScript with the cut moved past
// the configuration step: the script stops right before it downloads the JIT
// credentials.
func servedLinuxScriptForEnvironment(t *testing.T, g *fakeGarm, tools commonParams.RunnerApplicationDownload, runHome, bash string) string {
	t.Helper()
	script := renderGarmTemplate(t, "github_linux_userdata.tmpl", map[string]any{
		"CallbackURL":            g.srv.URL + "/api/v1/callbacks",
		"MetadataURL":            g.srv.URL + "/api/v1/metadata",
		"CallbackToken":          "instance-token",
		"RunnerUsername":         "runner",
		"RunnerGroup":            "runner",
		"DownloadURL":            tools.GetDownloadURL(),
		"FileName":               tools.GetFilename(),
		"TempDownloadToken":      "",
		"RepoURL":                "https://github.com/example-org/example-repo",
		"RunnerName":             "garm-env-1",
		"RunnerLabels":           "self-hosted",
		"GitHubRunnerGroup":      "",
		"UseJITConfig":           true,
		"EnableBootDebug":        false,
		"AgentMode":              false,
		"ForceInsecureGARMAgent": false,
		"AgentDownloadURL":       "",
		"AgentURL":               "",
		"AgentToken":             "",
		"AgentShell":             "false",
		"CACertBundle":           "",
	})
	script = "#!" + bash + strings.TrimPrefix(script, "#!/bin/bash")
	runHomeLine := `RUN_HOME="/home/runner/actions-runner"`
	if strings.Count(script, runHomeLine) != 1 {
		t.Fatalf("served script lost its %s line", runHomeLine)
	}
	script = strings.Replace(script, runHomeLine, "RUN_HOME="+shellQuote(runHome), 1)
	cut := `sendStatus "downloading JIT credentials"`
	if strings.Count(script, cut) != 1 {
		t.Fatalf("served script lost its %s line", cut)
	}
	return strings.Replace(script, cut, `echo "CONFIGURE-REACHED"`+"\nexit 0", 1)
}

// TestRunnerEnvironmentExecutesAgainstServedTemplate runs the wrapper the
// provider emits against GARM's real github_linux template, as the guest runs
// it, and reads the runner's .env afterwards.
func TestRunnerEnvironmentExecutesAgainstServedTemplate(t *testing.T) {
	bash := findShell(t, "bash", "CONFIG_SHELL", "SHELL")
	if _, err := exec.LookPath("curl"); err != nil {
		t.Skip("curl not found on PATH")
	}
	tricky := `x y $HOME 'q' "d" \ # $(id)`
	cases := []struct {
		name         string
		specs        string
		stagedEnv    *string // .env in the image ("LANG=C.UTF-8\n" from stagedRunner when nil)
		customServed bool
		wantExit     bool
		wantEnv      string
	}{
		{name: "generic-pool", specs: "", wantEnv: "LANG=C.UTF-8\n"},
		{name: "lane-pool", specs: laneMarkerSpec, wantEnv: "LANG=C.UTF-8\nMCL_DEPLOY_LANE_RUNNER=1\n"},
		{name: "lane-pool-replaces-image-value", specs: laneMarkerSpec, stagedEnv: strptr("MCL_DEPLOY_LANE_RUNNER=0\nLANG=C.UTF-8"), wantEnv: "LANG=C.UTF-8\nMCL_DEPLOY_LANE_RUNNER=1\n"},
		{name: "lane-pool-no-image-env", specs: laneMarkerSpec, stagedEnv: strptr(""), wantEnv: "MCL_DEPLOY_LANE_RUNNER=1\n"},
		{name: "value-written-literally", specs: fmt.Sprintf(`{"runner_environment":{"POOL_NOTE":%q}}`, tricky), wantEnv: "LANG=C.UTF-8\nPOOL_NOTE=" + tricky + "\n"},
		{name: "custom-stored-template-fails", specs: laneMarkerSpec, customServed: true, wantExit: true},
	}
	for awkName, awkDir := range awkVariants(t) {
		for _, c := range cases {
			t.Run(awkName+"/"+c.name, func(t *testing.T) {
				dir := t.TempDir()
				home := filepath.Join(dir, "actions-runner")
				stagedRunner(offeredVersion, "run.sh")(t, home)
				envPath := filepath.Join(home, ".env")
				if c.stagedEnv != nil {
					if *c.stagedEnv == "" {
						if err := os.Remove(envPath); err != nil {
							t.Fatal(err)
						}
					} else {
						writeFile(t, envPath, *c.stagedEnv)
					}
				}

				file := "actions-runner-linux-x64-" + offeredVersion + ".tar.gz"
				params := guardBootstrap(commonParams.Linux, commonParams.Amd64, "linux", "x64", file, "file:///nonexistent/"+file)
				tools, err := pickTools(params)
				if err != nil {
					t.Fatal(err)
				}
				g := newFakeGarm(t, "")
				served := servedLinuxScriptForEnvironment(t, g, tools, home, bash)
				if c.customServed {
					served = strings.Replace(served, runnerEnvironmentAnchor, `sendStatus "configuring the runner"`, 1)
				}
				g.installScript = served

				params.MetadataURL = g.srv.URL + "/api/v1/metadata"
				params.CallbackURL = g.srv.URL + "/api/v1/callbacks"
				params = withGarmWrapper(t, params, garmWrapper(t, commonParams.Linux, params.MetadataURL, params.CallbackURL))
				if c.specs != "" {
					params = withSpecs(t, params, c.specs)
				}
				out, err := renderRunnerBootstrapForBackend(config.BackendRemote, params, tools, params.Name)
				if err != nil {
					t.Fatalf("render: %v", err)
				}
				bootstrap := string(out)
				me := fmt.Sprintf("'%d:%d'", os.Getuid(), os.Getgid())
				bootstrap = strings.ReplaceAll(bootstrap, "GARM_RUNNER_ENV_OWNER='runner:runner'", "GARM_RUNNER_ENV_OWNER="+me)
				bootstrap = strings.ReplaceAll(bootstrap, "GARM_RUNNER_OWNER='runner:runner'", "GARM_RUNNER_OWNER="+me)
				for _, tmpPath := range []string{"/tmp/real-install.sh", "/tmp/garm-runner-version-guard.sh", "/tmp/garm-runner-environment.sh"} {
					bootstrap = strings.ReplaceAll(bootstrap, tmpPath, filepath.Join(dir, filepath.Base(tmpPath)))
				}
				scriptPath := filepath.Join(dir, "garm-bootstrap.sh")
				writeFile(t, scriptPath, bootstrap)

				cmd := exec.Command(bash, scriptPath)
				path := os.Getenv("PATH")
				if awkDir != "" {
					path = awkDir + string(os.PathListSeparator) + path
				}
				cmd.Env = append(os.Environ(), "PATH="+path, "TMPDIR="+dir)
				outB, runErr := cmd.CombinedOutput()
				log := string(outB) + "\n--- statuses ---\n" + g.statusLog()
				if len(g.badAuth) > 0 {
					t.Fatalf("requests without the instance token: %v\n%s", g.badAuth, log)
				}
				if c.wantExit {
					if runErr == nil || strings.Contains(string(outB), "CONFIGURE-REACHED") {
						t.Fatalf("bootstrap configured a runner without the pool environment:\n%s", log)
					}
					if !strings.Contains(g.statusLog(), "failed: pool runner environment not applied") {
						t.Fatalf("no failed status naming the environment reached GARM:\n%s", log)
					}
					return
				}
				if runErr != nil || !strings.Contains(string(outB), "CONFIGURE-REACHED") {
					t.Fatalf("bootstrap failed: %v\n%s", runErr, log)
				}
				got, err := os.ReadFile(envPath)
				if err != nil && c.wantEnv != "" {
					t.Fatalf("reading .env: %v\n%s", err, log)
				}
				if string(got) != c.wantEnv {
					t.Fatalf(".env = %q, want %q\n%s", got, c.wantEnv, log)
				}
				if c.specs == "" && strings.Contains(g.statusLog(), "pool runner environment") {
					t.Fatalf("generic pool reported a runner environment:\n%s", log)
				}
				for _, leftover := range []string{"real-install.sh", "real-install.sh.env", "garm-runner-environment.sh"} {
					if exists(filepath.Join(dir, leftover)) {
						t.Fatalf("%s left behind:\n%s", leftover, log)
					}
				}
			})
		}
	}
}

func TestExtraSpecsSchemaDescribesRunnerEnvironment(t *testing.T) {
	var schema struct {
		Properties map[string]struct {
			Type                 string                   `json:"type"`
			PropertyNames        struct{ Pattern string } `json:"propertyNames"`
			AdditionalProperties struct {
				Type    string `json:"type"`
				Pattern string `json:"pattern"`
			} `json:"additionalProperties"`
		} `json:"properties"`
	}
	if err := json.Unmarshal([]byte(extraSpecsJSONSchema), &schema); err != nil {
		t.Fatalf("extra specs schema is not JSON: %v", err)
	}
	env, ok := schema.Properties[runnerEnvironmentSpecKey]
	if !ok || env.Type != "object" || env.PropertyNames.Pattern != runnerEnvironmentNameRe.String() || env.AdditionalProperties.Type != "string" {
		t.Fatalf("schema does not describe %s as the provider checks it: %+v", runnerEnvironmentSpecKey, env)
	}
	if want := `^[^\u0000-\u001f\u007f-\u009f]+$`; env.AdditionalProperties.Pattern != want {
		t.Fatalf("value pattern %q, want %q", env.AdditionalProperties.Pattern, want)
	}
}
