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

// Per-pool runner environment.
//
// A pool can name variables that the runner its instances start, and so every
// job that runner runs, has in its environment:
//
//	{"runner_environment": {"NAME": "value", ...}}
//
// in the pool's extra_specs. The actions runner reads KEY=VALUE lines from
// `.env` in its root directory when Runner.Listener starts, and its workers and
// job steps inherit them. GARM's own Linux template uses the same file for the
// proxy settings. The provider writes the pool's variables there in the
// install script, right before that script configures the runner, which is
// after the runner home exists (downloaded, or pre-staged in the image) and
// before the runner service is installed or started.
//
// The names and values are checked before anything is rendered: a name must
// match [A-Z_][A-Z0-9_]*, and a value must be a non-empty JSON string with no
// control character (a newline would start another variable in `.env`; an
// empty value unsets rather than sets). Anything else fails CreateInstance and
// ValidatePoolInfo.
//
// Where the variables cannot be delivered, a pool that asks for them fails
// rather than starting a runner without them:
//   - the install script must be GARM upstream's Linux template (rendered here,
//     or served by GARM behind its install-script wrapper) and contain its
//     runner configuration step exactly once; behind the wrapper that is
//     checked in the guest, and the bootstrap fails when it does not hold;
//   - every other route (Windows, macOS, this provider's own Tart Linux
//     template, a custom runner_install_template) refuses the create.
//
// A pool without the key renders exactly what it rendered before. The values
// are not secret: they are written to the guest in plain text, and the install
// script traces its commands.

import (
	"encoding/json"
	"fmt"
	"regexp"
	"sort"
	"strings"
	"unicode"

	"github.com/cloudbase/garm-provider-common/cloudconfig"
	"github.com/cloudbase/garm-provider-common/defaults"
	commonParams "github.com/cloudbase/garm-provider-common/params"

	"github.com/metacraft-labs/garm-provider-vmharness/internal/config"
)

const (
	runnerEnvironmentSpecKey = "runner_environment"

	// runnerEnvironmentAnchor is the runner configuration step of GARM
	// upstream's Linux template (both the copy garm-provider-common renders and
	// the system template GARM serves). It follows the runner-home decision,
	// whose two branches both leave the script in $RUN_HOME, and precedes the
	// service install and start.
	runnerEnvironmentAnchor = `sendStatus "configuring runner"`

	runnerEnvironmentMarker       = "# garm-provider-vmharness: pool runner environment"
	runnerEnvironmentSpliceMarker = "# garm-provider-vmharness: splice the pool runner environment into the"
	runnerEnvironmentHeredocEOF   = "GARM_RUNNER_ENVIRONMENT_EOF"
)

var runnerEnvironmentNameRe = regexp.MustCompile(`^[A-Z_][A-Z0-9_]*$`)

// runnerEnvVar is one variable of a pool's runner environment.
type runnerEnvVar struct {
	Name  string
	Value string
}

// parseRunnerEnvironment returns the pool's runner environment from its
// extra_specs, sorted by name: nil when the key is absent, an error when the
// extra_specs are not a JSON object or any entry is malformed. Error messages
// name the variable, never its value.
func parseRunnerEnvironment(extraSpecs json.RawMessage) ([]runnerEnvVar, error) {
	if len(extraSpecs) == 0 {
		return nil, nil
	}
	var specs map[string]json.RawMessage
	if err := json.Unmarshal(extraSpecs, &specs); err != nil {
		return nil, fmt.Errorf("invalid extra_specs: %w", err)
	}
	raw, ok := specs[runnerEnvironmentSpecKey]
	if !ok {
		return nil, nil
	}
	var entries map[string]json.RawMessage
	if err := json.Unmarshal(raw, &entries); err != nil || entries == nil {
		return nil, fmt.Errorf("extra_specs.%s must be an object of NAME: \"value\" strings", runnerEnvironmentSpecKey)
	}
	vars := make([]runnerEnvVar, 0, len(entries))
	for name, rawValue := range entries {
		if !runnerEnvironmentNameRe.MatchString(name) {
			return nil, fmt.Errorf("extra_specs.%s: variable name %q does not match [A-Z_][A-Z0-9_]*", runnerEnvironmentSpecKey, name)
		}
		trimmed := strings.TrimSpace(string(rawValue))
		if !strings.HasPrefix(trimmed, `"`) {
			return nil, fmt.Errorf("extra_specs.%s.%s must be a string", runnerEnvironmentSpecKey, name)
		}
		var value string
		if err := json.Unmarshal(rawValue, &value); err != nil {
			return nil, fmt.Errorf("extra_specs.%s.%s must be a string", runnerEnvironmentSpecKey, name)
		}
		if value == "" {
			return nil, fmt.Errorf("extra_specs.%s.%s is empty (an empty value would unset the variable)", runnerEnvironmentSpecKey, name)
		}
		for _, r := range value {
			if unicode.IsControl(r) || r == unicode.ReplacementChar {
				return nil, fmt.Errorf("extra_specs.%s.%s contains a control character or invalid UTF-8", runnerEnvironmentSpecKey, name)
			}
		}
		vars = append(vars, runnerEnvVar{Name: name, Value: value})
	}
	sort.Slice(vars, func(i, j int) bool { return vars[i].Name < vars[j].Name })
	return vars, nil
}

func runnerEnvironmentNames(vars []runnerEnvVar) string {
	names := make([]string, len(vars))
	for i, v := range vars {
		names[i] = v.Name
	}
	return strings.Join(names, " ")
}

// bashRunnerEnvironmentSnippet renders the step that writes vars into
// $RUN_HOME/.env, for GARM upstream's Linux template (its RUN_HOME, sendStatus
// and fail). An earlier line for the same name is removed, so the file holds
// each variable once, with the pool's value; other lines are kept.
func bashRunnerEnvironmentSnippet(vars []runnerEnvVar) string {
	var b strings.Builder
	b.WriteString(runnerEnvironmentMarker + `. The runner reads
# $RUN_HOME/.env when it starts and passes it to every job; the pool's
# extra_specs runner_environment goes there before the runner is configured.
GARM_RUNNER_ENV_FILE="$RUN_HOME/.env"
GARM_RUNNER_ENV_OWNER=` + shellQuote(defaults.DefaultUser+":"+defaults.DefaultUser) + `
touch "$GARM_RUNNER_ENV_FILE" || fail "failed to create $GARM_RUNNER_ENV_FILE"
`)
	for _, v := range vars {
		b.WriteString(`sed -i '/^` + v.Name + `=/d' "$GARM_RUNNER_ENV_FILE" || fail "failed to update $GARM_RUNNER_ENV_FILE"
`)
	}
	b.WriteString(`if [ -s "$GARM_RUNNER_ENV_FILE" ] && [ -n "$(tail -c 1 "$GARM_RUNNER_ENV_FILE")" ]; then
	echo >> "$GARM_RUNNER_ENV_FILE" || fail "failed to update $GARM_RUNNER_ENV_FILE"
fi
`)
	for _, v := range vars {
		b.WriteString(`printf '%s\n' ` + shellQuote(v.Name+"="+v.Value) + ` >> "$GARM_RUNNER_ENV_FILE" || fail "failed to write the pool runner environment to $GARM_RUNNER_ENV_FILE"
`)
	}
	b.WriteString(`chown "$GARM_RUNNER_ENV_OWNER" "$GARM_RUNNER_ENV_FILE" 2>/dev/null || sudo -n chown "$GARM_RUNNER_ENV_OWNER" "$GARM_RUNNER_ENV_FILE" || fail "failed to change owner of $GARM_RUNNER_ENV_FILE"
sendStatus "pool runner environment written: ` + runnerEnvironmentNames(vars) + `"
`)
	return b.String()
}

// bashWrapperRunnerEnvironmentSplice renders the step that GARM's Linux
// install-script wrapper runs between fetching the served script and running
// it. Unlike the version guard's splice it is not best-effort: the pool asked
// for the variables, so a served script without exactly one runner
// configuration step fails the bootstrap, and no runner starts without them.
func bashWrapperRunnerEnvironmentSplice(snippet string) (string, error) {
	for _, l := range strings.Split(snippet, "\n") {
		if l == runnerEnvironmentHeredocEOF {
			return "", fmt.Errorf("runner environment: snippet contains the heredoc terminator %q", runnerEnvironmentHeredocEOF)
		}
	}
	return runnerEnvironmentSpliceMarker + `
# install script GARM serves (see runner_environment.go), right before it
# configures the runner. The pool asked for it, so without that step the
# bootstrap fails instead of starting a runner without the variables.
GARM_ENV_SNIPPET=/tmp/garm-runner-environment.sh
cat > "$GARM_ENV_SNIPPET" <<'` + runnerEnvironmentHeredocEOF + `'
` + snippet + runnerEnvironmentHeredocEOF + `
if awk -v snippet="$GARM_ENV_SNIPPET" -v anchor=` + shellQuote(runnerEnvironmentAnchor) + ` '` + bashSpliceBeforeAnchorAwk + `' /tmp/real-install.sh > /tmp/real-install.sh.env; then
	mv -f /tmp/real-install.sh.env /tmp/real-install.sh
	rm -f "$GARM_ENV_SNIPPET"
	echo "pool runner environment spliced into the served install script"
else
	rm -f /tmp/real-install.sh.env /tmp/real-install.sh "$GARM_ENV_SNIPPET"
	fail "pool runner environment not applied: the served install script has no single runner configuration step"
fi
`, nil
}

// applyRunnerEnvironment adds the pool's runner environment to a Linux script
// rendered from GARM upstream's template: into the served script when script
// is GARM's install-script wrapper, else into script itself. A custom
// runner_install_template, or a script without the configuration step, is an
// error.
func applyRunnerEnvironment(bootstrapParams commonParams.BootstrapInstance, vars []runnerEnvVar, script []byte) ([]byte, error) {
	if len(vars) == 0 {
		return script, nil
	}
	if bootstrapParams.OSType != commonParams.Linux {
		return nil, fmt.Errorf("extra_specs.%s is supported only for Linux guests, not %q", runnerEnvironmentSpecKey, bootstrapParams.OSType)
	}
	snippet := bashRunnerEnvironmentSnippet(vars)
	specs, err := cloudconfig.GetSpecs(bootstrapParams)
	if err != nil {
		return nil, fmt.Errorf("reading extra specs: %w", err)
	}
	if len(specs.RunnerInstallTemplate) == 0 {
		out, err := injectBeforeAnchor(script, runnerEnvironmentAnchor, "", snippet)
		if err != nil {
			return nil, fmt.Errorf("extra_specs.%s: %w", runnerEnvironmentSpecKey, err)
		}
		return out, nil
	}
	if !isGarmInstallScriptWrapper(commonParams.Linux, script) {
		return nil, fmt.Errorf("extra_specs.%s cannot be combined with a custom runner_install_template", runnerEnvironmentSpecKey)
	}
	splice, err := bashWrapperRunnerEnvironmentSplice(snippet)
	if err != nil {
		return nil, err
	}
	return injectBeforeAnchor(script, garmLinuxWrapperAnchor, "", splice)
}

// RunnerEnvironmentNames returns the names of the variables a pool's
// extra_specs ask the runner to export (nil when none), or the error that
// makes the pool unusable. Sibling providers use it to refuse a pool whose
// variables their own route cannot deliver.
func RunnerEnvironmentNames(extraSpecs json.RawMessage) ([]string, error) {
	vars, err := parseRunnerEnvironment(extraSpecs)
	if err != nil || len(vars) == 0 {
		return nil, err
	}
	return strings.Fields(runnerEnvironmentNames(vars)), nil
}

// runnerEnvironmentRoute reports whether backendKind renders osType through
// GARM upstream's template, the only route that can carry the variables.
func runnerEnvironmentRoute(backendKind config.BackendKind, osType commonParams.OSType) bool {
	if osType != commonParams.Linux {
		return false
	}
	return backendKind != config.BackendTartLinuxArm
}
