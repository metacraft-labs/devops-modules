// Copyright 2026 Metacraft Labs
//
//    Licensed under the Apache License, Version 2.0 (the "License"); you may
//    not use this file except in compliance with the License. You may obtain a
//    copy of the License at
//
//         http://www.apache.org/licenses/LICENSE-2.0
//
//    Unless required by applicable law or agreed to in writing, software
//    distributed under the License is distributed on an "AS IS" BASIS, WITHOUT
//    WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.

// Hermetic wire-level tests for the RB1 remote-target backend + serve client.
//
// MOCK POLICY: the ONE fixture here is a minimal in-process HTTP server that
// speaks the RA1 `/v1` contract (bearer auth, `GET /v1/info`, chunked NDJSON
// `POST /v1/exec`). It stands in for a `gosti serve` daemon so the Go
// client's wire handling — bearer header, 401 → ServeAuthError, NDJSON event
// decoding, exit-code propagation, argv forwarding — is exercised WITHOUT a
// gosti binary or a hypervisor. The end-to-end gate `t_garm_provider_remote`
// (checks/garm-provider-remote.nix) complements this by driving the built
// provider against a REAL `gosti serve --backend noop`, so the full wire
// contract is also proven against the genuine daemon. This mock exists solely to
// give a fast, dependency-free unit that pins the client/backend logic.
// Mock justification: a local authenticated HTTP/NDJSON peer records the real
// ServeClient requests; no guest or host lifecycle is needed to test argv.
package backend

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"
)

const testToken = "unit-bearer-3f9a2c"

// fakeServe records exec argvs and replies with the RA1 wire contract.
type fakeServe struct {
	execArgv [][]string
	// execUserData records the /v1/exec `userData` field per request (parallel
	// to execArgv) so a test can prove the rendered bootstrap crosses the wire.
	execUserData []string
	exitCode     int
	// exitCodes, when set, answers the next execs in order before exitCode.
	exitCodes []int
}

func (f *fakeServe) handler() http.Handler {
	mux := http.NewServeMux()
	auth := func(w http.ResponseWriter, r *http.Request) bool {
		if r.Header.Get("Authorization") != "Bearer "+testToken {
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = w.Write([]byte(`{"error":"unauthorized"}`))
			return false
		}
		return true
	}
	mux.HandleFunc("/v1/info", func(w http.ResponseWriter, r *http.Request) {
		if !auth(w, r) {
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"service":"gosti-serve","protocol":"1","host":"linux","backends":[{"id":"noop","available":true,"guests":["linux"]}]}`))
	})
	mux.HandleFunc("/v1/exec", func(w http.ResponseWriter, r *http.Request) {
		if !auth(w, r) {
			return
		}
		var req execRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		f.execArgv = append(f.execArgv, req.Argv)
		f.execUserData = append(f.execUserData, req.UserData)
		fl, _ := w.(http.Flusher)
		w.Header().Set("Content-Type", "application/x-ndjson")
		w.WriteHeader(http.StatusOK)
		// Two log lines then a terminal exit — chunked because we flush.
		writeEv := func(v any) {
			b, _ := json.Marshal(v)
			_, _ = fmt.Fprintf(w, "%s\n", b)
			if fl != nil {
				fl.Flush()
			}
		}
		writeEv(map[string]any{"v": "1", "type": "log", "line": "line-a " + strings.Join(req.Argv, " ")})
		writeEv(map[string]any{"v": "1", "type": "log", "line": "line-b"})
		code := f.exitCode
		if len(f.exitCodes) > 0 {
			code, f.exitCodes = f.exitCodes[0], f.exitCodes[1:]
		}
		writeEv(map[string]any{"v": "1", "type": "exit", "code": code})
	})
	return mux
}

func newFakeBackend(t *testing.T, target string, exitCode int) (*RemoteBackend, *fakeServe, func()) {
	t.Helper()
	fs := &fakeServe{exitCode: exitCode}
	srv := httptest.NewServer(fs.handler())
	endpoint := strings.TrimPrefix(srv.URL, "http://")
	b := &RemoteBackend{
		Client:        NewServeClient(endpoint, testToken, 0),
		TargetBackend: target,
		GuestOS:       "linux",
	}
	return b, fs, srv.Close
}

func TestRemoteCreateDeleteNoop(t *testing.T) {
	b, fs, closeFn := newFakeBackend(t, "noop", 0)
	defer closeFn()
	ctx := context.Background()

	inst, err := b.Create(ctx, CreateArgs{Name: "garm-r-1", ControllerID: "ctrl", PoolID: "pool", OSArch: "amd64"})
	if err != nil {
		t.Fatalf("Create: %v", err)
	}
	if inst.ProviderID != "garm-r-1" || inst.Name != "garm-r-1" || inst.Status != "running" {
		t.Fatalf("Create instance: %+v", inst)
	}
	if inst.OSName != "linux" {
		t.Fatalf("OSName=%q want linux", inst.OSName)
	}
	// The noop recipe stays byte-for-byte unchanged and cannot receive Incus
	// capability flags.
	wantCreate := []string{"provision", "--backend", "noop", "--baseline", "garm-r-1", "--log-format", "json"}
	if len(fs.execArgv) != 2 || !reflect.DeepEqual(fs.execArgv[0], wantCreate) {
		t.Fatalf("create argv=%v want exact %v", fs.execArgv, wantCreate)
	}
	// Then the ownership labels, so the pool's ListInstances can see it.
	wantLabel := []string{"ephemeral-label", "--backend", "noop", "--baseline", "garm-r-1",
		"--label", "garm-pool=pool", "--label", "garm-controller=ctrl", "--log-format", "json"}
	if !reflect.DeepEqual(fs.execArgv[1], wantLabel) {
		t.Fatalf("label argv=%v want exact %v", fs.execArgv[1], wantLabel)
	}

	if err := b.Delete(ctx, "garm-r-1"); err != nil {
		t.Fatalf("Delete: %v", err)
	}
	if len(fs.execArgv) != 3 || fs.execArgv[2][0] != "ephemeral-destroy" {
		t.Fatalf("delete argv=%v want ephemeral-destroy", fs.execArgv)
	}
	wantDelete := []string{"ephemeral-destroy", "--backend", "noop", "--baseline", "garm-r-1", "--log-format", "json"}
	if !reflect.DeepEqual(fs.execArgv[2], wantDelete) {
		t.Fatalf("delete argv=%v want exact %v", fs.execArgv[2], wantDelete)
	}
}

func TestRemoteCreateIncusRecipe(t *testing.T) {
	b, fs, closeFn := newFakeBackend(t, "incus", 0)
	defer closeFn()
	if _, err := b.Create(context.Background(), CreateArgs{Name: "job-42", SourceImage: "runner-linux"}); err != nil {
		t.Fatalf("Create: %v", err)
	}
	// DELIBERATE VECTOR CHANGE (MA0). `--source-image runner-linux` is new here
	// relative to the pre-MA0 argv: ephemeralRecipe is the fallback for every
	// non-noop target and every backend except incus resolves its golden from
	// --source-image, so the recipe now sends both aliases. incus reads
	// --base-image and ignores --source-image, so its behaviour is unchanged;
	// the pair is inserted immediately after --base-image and nothing else in
	// the vector moved. See TestGostiImageIsHonouredRemoteRecipe* below.
	want := []string{
		"run", "--ephemeral", "--backend", "incus", "--baseline", "job-42",
		"--base-image", "runner-linux", "--source-image", "runner-linux",
		"--keep", "--log-format", "json",
	}
	if !reflect.DeepEqual(fs.execArgv[0], want) {
		t.Fatalf("default incus create argv=%v want byte-for-byte prior argv + the MA0 --source-image pair %v", fs.execArgv[0], want)
	}
}

func TestRemoteCreateIncusCapabilityFlagOrderAndDeleteIsolation(t *testing.T) {
	for _, tc := range []struct {
		name       string
		nesting    bool
		nestedKvm  bool
		capability []string
	}{
		{name: "nesting only", nesting: true, capability: []string{"--incus-security-nesting"}},
		{name: "nested KVM only", nestedKvm: true, capability: []string{"--incus-nested-kvm"}},
		{name: "both in fixed order", nesting: true, nestedKvm: true, capability: []string{"--incus-security-nesting", "--incus-nested-kvm"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			b, fs, closeFn := newFakeBackend(t, "incus", 0)
			defer closeFn()
			b.IncusSecurityNesting = tc.nesting
			b.IncusNestedKvm = tc.nestedKvm

			if _, err := b.Create(context.Background(), CreateArgs{Name: "job-cap"}); err != nil {
				t.Fatalf("Create: %v", err)
			}
			wantCreate := []string{"run", "--ephemeral", "--backend", "incus", "--baseline", "job-cap"}
			wantCreate = append(wantCreate, tc.capability...)
			wantCreate = append(wantCreate, "--keep", "--log-format", "json")
			if !reflect.DeepEqual(fs.execArgv[0], wantCreate) {
				t.Fatalf("create argv=%v want exact %v", fs.execArgv[0], wantCreate)
			}

			if err := b.Delete(context.Background(), "job-cap"); err != nil {
				t.Fatalf("Delete: %v", err)
			}
			wantDelete := []string{"ephemeral-destroy", "--backend", "incus", "--baseline", "job-cap", "--log-format", "json"}
			if !reflect.DeepEqual(fs.execArgv[1], wantDelete) {
				t.Fatalf("delete argv=%v want exact capability-free argv %v", fs.execArgv[1], wantDelete)
			}
		})
	}
}

func TestRemoteCreateIncusResourceLimitsFollowCapabilities(t *testing.T) {
	for _, tc := range []struct {
		name     string
		cpus     int
		memoryMB int
		suffix   []string
	}{
		{name: "unset emits nothing", suffix: nil},
		{name: "cpu only", cpus: 6, suffix: []string{"--cpus", "6"}},
		{name: "memory only", memoryMB: 16384, suffix: []string{"--memory-mb", "16384"}},
		{name: "both in fixed order", cpus: 6, memoryMB: 16384, suffix: []string{"--cpus", "6", "--memory-mb", "16384"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			b, fs, closeFn := newFakeBackend(t, "incus", 0)
			defer closeFn()
			b.IncusSecurityNesting = true
			b.IncusLimitsCPU = tc.cpus
			b.IncusLimitsMemoryMB = tc.memoryMB

			if _, err := b.Create(context.Background(), CreateArgs{Name: "job-lim"}); err != nil {
				t.Fatalf("Create: %v", err)
			}
			want := []string{"run", "--ephemeral", "--backend", "incus", "--baseline", "job-lim", "--incus-security-nesting"}
			want = append(want, tc.suffix...)
			want = append(want, "--keep", "--log-format", "json")
			if !reflect.DeepEqual(fs.execArgv[0], want) {
				t.Fatalf("create argv=%v want exact %v", fs.execArgv[0], want)
			}
		})
	}
}

func TestRemoteCreateIncusProfilesPreserveOrderAndEmptyArgv(t *testing.T) {
	for _, tc := range []struct {
		profiles []string
		want     []string
	}{
		{nil, []string{"run", "--ephemeral", "--backend", "incus", "--baseline", "profiled", "--keep", "--log-format", "json"}},
		{[]string{}, []string{"run", "--ephemeral", "--backend", "incus", "--baseline", "profiled", "--keep", "--log-format", "json"}},
		{[]string{"default", "ci-store"}, []string{"run", "--ephemeral", "--backend", "incus", "--baseline", "profiled", "--incus-profile", "default", "--incus-profile", "ci-store", "--keep", "--log-format", "json"}},
	} {
		b, fs, closeFn := newFakeBackend(t, "incus", 0)
		b.IncusProfiles = tc.profiles
		_, err := b.Create(context.Background(), CreateArgs{Name: "profiled"})
		closeFn()
		if err != nil {
			t.Fatal(err)
		}
		if !reflect.DeepEqual(fs.execArgv[0], tc.want) {
			t.Fatalf("profiles %v: argv=%v want exact %v", tc.profiles, fs.execArgv[0], tc.want)
		}
	}
}

func TestRemoteNonIncusRecipesNeverReceiveIncusLimits(t *testing.T) {
	for _, target := range []string{"noop", "libvirt", "hyperv", "tart-macos"} {
		t.Run(target, func(t *testing.T) {
			b, fs, closeFn := newFakeBackend(t, target, 0)
			defer closeFn()
			b.IncusLimitsCPU = 6
			b.IncusLimitsMemoryMB = 16384
			if _, err := b.Create(context.Background(), CreateArgs{Name: "job-other"}); err != nil {
				t.Fatalf("Create: %v", err)
			}
			for _, a := range fs.execArgv[0] {
				if a == "--cpus" || a == "--memory-mb" {
					t.Fatalf("target %q received an Incus resource limit: %v", target, fs.execArgv[0])
				}
			}
		})
	}
}

func TestRemoteNonIncusRecipesNeverReceiveIncusCapabilities(t *testing.T) {
	for _, target := range []string{"noop", "libvirt", "hyperv", "tart-macos"} {
		t.Run(target, func(t *testing.T) {
			b, fs, closeFn := newFakeBackend(t, target, 0)
			defer closeFn()
			b.IncusSecurityNesting = true
			b.IncusNestedKvm = true

			if _, err := b.Create(context.Background(), CreateArgs{Name: "job-other"}); err != nil {
				t.Fatalf("Create: %v", err)
			}
			var want []string
			if target == "noop" {
				want = []string{"provision", "--backend", target, "--baseline", "job-other", "--log-format", "json"}
			} else {
				want = []string{"run", "--ephemeral", "--backend", target, "--baseline", "job-other", "--keep", "--log-format", "json"}
			}
			if !reflect.DeepEqual(fs.execArgv[0], want) {
				t.Fatalf("target %q argv=%v want exact capability-free argv %v", target, fs.execArgv[0], want)
			}
		})
	}
}

func TestRemoteCreateShipsBootstrapAsUserData(t *testing.T) {
	// RB2: the rendered runner bootstrap must cross the wire as /v1/exec
	// `userData` so the daemon can inject it as the guest's cloud-init user-data.
	b, fs, closeFn := newFakeBackend(t, "incus", 0)
	defer closeFn()
	const bootstrap = "#!/bin/bash\n# runner install (JIT token redacted)\n./config.sh --jitconfig XYZ\n"
	if _, err := b.Create(context.Background(), CreateArgs{
		Name:        "job-77",
		SourceImage: "runner-linux",
		Bootstrap:   []byte(bootstrap),
	}); err != nil {
		t.Fatalf("Create: %v", err)
	}
	if len(fs.execUserData) != 1 {
		t.Fatalf("expected 1 exec, got %d", len(fs.execUserData))
	}
	if fs.execUserData[0] != bootstrap {
		t.Fatalf("userData over the wire = %q, want the rendered bootstrap %q", fs.execUserData[0], bootstrap)
	}
	// The bootstrap travels alongside the argv, never inside it (the daemon
	// stages it to a file and appends --user-data itself).
	if hasFlag(fs.execArgv[0], "--user-data") {
		t.Fatalf("bootstrap must not be baked into argv: %v", fs.execArgv[0])
	}
}

func TestRemoteCreateWithoutBootstrapSendsNoUserData(t *testing.T) {
	// The noop test recipe (and any create with no rendered tools) sends an
	// empty userData, so the daemon appends no --user-data flag.
	b, fs, closeFn := newFakeBackend(t, "noop", 0)
	defer closeFn()
	if _, err := b.Create(context.Background(), CreateArgs{Name: "job-0"}); err != nil {
		t.Fatalf("Create: %v", err)
	}
	if len(fs.execUserData) != 1 || fs.execUserData[0] != "" {
		t.Fatalf("expected empty userData, got %q", fs.execUserData)
	}
}

// GATE t_gosti_image_is_honoured, assertion (b): "the remote RPC recipe
// does the same for every non-incus target". Wired as
// checks.t_gosti_image_is_honoured in
// nixos-modules/checks/gosti-image-is-honoured.nix, which selects every
// TestGostiImageIsHonoured* test in this package.
//
// The ephemeral recipe is the fallback for every non-noop target, not just
// incus. --base-image is the incus image alias; other backends resolve their
// golden from --source-image, which cli.nim maps to BaselineSpec.sourceImage
// (--baseline goes to .name). Sending only --base-image left sourceImage
// empty for tart and qemu-windows-arm, and the tart backends answer an empty
// image by substituting their built-in cirruslabs golden — silently running an
// image that appears in no configuration.
//
// "Every non-incus target" is asserted against the named production targets AND
// against targets the recipe table has never heard of, because b.recipe() sends
// everything except "noop" down this path: a future target must inherit the fix
// rather than have to be added to a list.
//
// ASSERTION STYLE. These assert the WHOLE argv with reflect.DeepEqual, matching
// the rest of this file: a containment check would pass even if the flag landed
// in the wrong position, and position is contractual here (see ephemeralRecipe's
// fixed flag order). Asserting the whole vector also makes every one of these
// sub-tests a second witness for the capability-isolation invariant — none of
// these targets is "incus", and no `--incus-*` flag may appear.
func TestGostiImageIsHonouredRemoteRecipeCarriesSourceImage(t *testing.T) {
	targets := []string{
		// The production targets MA2 puts behind the remote path.
		"tart-macos", "tart-linux-arm", "qemu-windows-arm",
		// Already-remote non-incus targets.
		"libvirt", "hyperv", "wsl", "lima", "utm",
		// Not in any table: proves the default branch, not a per-target case.
		"some-future-backend",
	}
	for _, target := range targets {
		t.Run(target, func(t *testing.T) {
			b, fs, closeFn := newFakeBackend(t, target, 0)
			defer closeFn()
			const image = "ghcr.io/metacraft-labs/macos-tart-runner:tahoe-nix-v1"
			if _, err := b.Create(context.Background(),
				CreateArgs{Name: "job-7", SourceImage: image}); err != nil {
				t.Fatalf("Create: %v", err)
			}
			// --baseline still names the INSTANCE; the image rides on
			// --source-image (and on incus's --base-image alias). Pinning the
			// whole vector is what keeps the two from being confused again.
			want := []string{
				"run", "--ephemeral", "--backend", target, "--baseline", "job-7",
				"--base-image", image, "--source-image", image,
				"--keep", "--log-format", "json",
			}
			if !reflect.DeepEqual(fs.execArgv[0], want) {
				t.Fatalf("target %q create argv=%v want exact %v", target, fs.execArgv[0], want)
			}
		})
	}
}

// GATE t_gosti_image_is_honoured — incus keeps its own alias. The fix must
// not regress the one target that resolves its image from --base-image; the
// recipe sends both and each backend reads the flag it understands.
func TestGostiImageIsHonouredRemoteRecipeKeepsIncusAlias(t *testing.T) {
	b, fs, closeFn := newFakeBackend(t, "incus", 0)
	defer closeFn()
	if _, err := b.Create(context.Background(),
		CreateArgs{Name: "job-9", SourceImage: "runner-linux"}); err != nil {
		t.Fatalf("Create: %v", err)
	}
	// --base-image must still come FIRST and still carry the image: incus is
	// the one backend that reads it, so a "fix" that replaced the alias rather
	// than adding beside it would break the currently-green lane.
	want := []string{
		"run", "--ephemeral", "--backend", "incus", "--baseline", "job-9",
		"--base-image", "runner-linux", "--source-image", "runner-linux",
		"--keep", "--log-format", "json",
	}
	if !reflect.DeepEqual(fs.execArgv[0], want) {
		t.Fatalf("incus create argv=%v want exact %v", fs.execArgv[0], want)
	}
}

// GATE t_gosti_image_is_honoured — where the image flags sit relative to
// the Incus capability grants. ephemeralRecipe declares a fixed flag order, and
// MA0's --source-image is an insertion INTO that order, so the interaction has
// to be pinned rather than left to the two changes' separate tests: upstream's
// capability test passes no image, and the tests above pass an image with the
// grants off. Contract: image pair (base, source) first, then nesting, then
// nested KVM, then the lifecycle/logging suffix.
func TestGostiImageIsHonouredRemoteRecipeOrdersImageFlagsBeforeIncusGrants(t *testing.T) {
	b, fs, closeFn := newFakeBackend(t, "incus", 0)
	defer closeFn()
	b.IncusSecurityNesting = true
	b.IncusNestedKvm = true
	if _, err := b.Create(context.Background(),
		CreateArgs{Name: "job-cap-img", SourceImage: "runner-linux"}); err != nil {
		t.Fatalf("Create: %v", err)
	}
	want := []string{
		"run", "--ephemeral", "--backend", "incus", "--baseline", "job-cap-img",
		"--base-image", "runner-linux", "--source-image", "runner-linux",
		"--incus-security-nesting", "--incus-nested-kvm",
		"--keep", "--log-format", "json",
	}
	if !reflect.DeepEqual(fs.execArgv[0], want) {
		t.Fatalf("incus create argv with image + both grants=%v want exact %v", fs.execArgv[0], want)
	}
	// Delete isolation holds with an image configured too: teardown names the
	// instance and carries neither an image nor a capability flag.
	if err := b.Delete(context.Background(), "job-cap-img"); err != nil {
		t.Fatalf("Delete: %v", err)
	}
	wantDelete := []string{"ephemeral-destroy", "--backend", "incus", "--baseline", "job-cap-img", "--log-format", "json"}
	if !reflect.DeepEqual(fs.execArgv[1], wantDelete) {
		t.Fatalf("delete argv=%v want exact image- and capability-free argv %v", fs.execArgv[1], wantDelete)
	}
}

// GATE t_gosti_image_is_honoured — the negative half of assertion (b).
// With no configured image there is nothing to forward, and an empty
// --source-image would be worse than its absence: it would look configured.
// This is also where the "identical to the RB1/RB2 path" property is still
// literally true: no image configured, grants off, so the vector is the
// pre-MA0, pre-capability one unchanged.
func TestGostiImageIsHonouredRemoteRecipeOmitsImageFlagsWhenUnset(t *testing.T) {
	b, fs, closeFn := newFakeBackend(t, "tart-macos", 0)
	defer closeFn()
	if _, err := b.Create(context.Background(), CreateArgs{Name: "job-8"}); err != nil {
		t.Fatalf("Create: %v", err)
	}
	argv := fs.execArgv[0]
	if hasFlag(argv, "--source-image") || hasFlag(argv, "--base-image") {
		t.Fatalf("create argv carries an image flag with no image set: %v", argv)
	}
	want := []string{
		"run", "--ephemeral", "--backend", "tart-macos", "--baseline", "job-8",
		"--keep", "--log-format", "json",
	}
	if !reflect.DeepEqual(argv, want) {
		t.Fatalf("image-less create argv=%v want exact pre-MA0 argv %v", argv, want)
	}
}

func TestRemoteCreateNonZeroExitFails(t *testing.T) {
	b, _, closeFn := newFakeBackend(t, "noop", 7)
	defer closeFn()
	if _, err := b.Create(context.Background(), CreateArgs{Name: "x"}); err == nil {
		t.Fatal("Create with worker exit 7 should error")
	}
}

func TestRemoteDeleteNonZeroIsAnError(t *testing.T) {
	// REVERSED from the RB1 contract, which treated a non-zero teardown exit as
	// idempotent success. `ephemeral-destroy` exits 0 for an absent instance,
	// so a non-zero exit means the teardown did NOT complete and the guest may
	// still exist; swallowing it leaked STOPPED containers on the GPU hosts.
	// See TestRemoteDeleteSurfacesFailedTeardown for the full lifecycle.
	b, _, closeFn := newFakeBackend(t, "noop", 5)
	defer closeFn()
	if err := b.Delete(context.Background(), "x"); err == nil {
		t.Fatal("Delete with teardown exit 5 must fail")
	}
}

func TestRemoteWrongTokenRejected(t *testing.T) {
	b, _, closeFn := newFakeBackend(t, "noop", 0)
	defer closeFn()
	b.Client.Token = "WRONG"
	ctx := context.Background()

	_, err := b.Create(ctx, CreateArgs{Name: "x"})
	if err == nil {
		t.Fatal("Create with wrong token should fail")
	}
	// Delete surfaces the auth error too (does NOT swallow it as idempotent).
	if err := b.Delete(ctx, "x"); err == nil {
		t.Fatal("Delete with wrong token should surface the auth error")
	}
	// Get enumerates over /v1/exec and must surface the 401.
	if _, err := b.Get(ctx, "x"); err == nil {
		t.Fatal("Get with wrong token should fail")
	}
	// And it is specifically a ServeAuthError.
	if _, err := b.Client.Info(ctx); err == nil {
		t.Fatal("Info with wrong token should fail")
	} else if _, ok := err.(*ServeAuthError); !ok {
		t.Fatalf("want *ServeAuthError, got %T: %v", err, err)
	}
}

func TestServeClientExecStreamEvents(t *testing.T) {
	fs := &fakeServe{exitCode: 0}
	srv := httptest.NewServer(fs.handler())
	defer srv.Close()
	c := NewServeClient(strings.TrimPrefix(srv.URL, "http://"), testToken, 0)

	var logs []string
	code, err := c.ExecStream(context.Background(), []string{"probe"}, func(ev ExecEvent) {
		if ev.Kind == "log" {
			logs = append(logs, ev.Line)
		}
	})
	if err != nil {
		t.Fatalf("ExecStream: %v", err)
	}
	if code != 0 {
		t.Fatalf("exit=%d want 0", code)
	}
	if len(logs) != 2 || !strings.HasPrefix(logs[0], "line-a") {
		t.Fatalf("streamed logs=%v", logs)
	}
}

func TestGetOnAHostWithoutEnumerationIsNotRunning(t *testing.T) {
	// REVERSED: Get used to report ANY name as "running" whenever /v1/info
	// answered. The fake daemon here prints no ephemeral-list result, so Get
	// must fail rather than invent a running instance.
	b, _, closeFn := newFakeBackend(t, "noop", 0)
	defer closeFn()
	if inst, err := b.Get(context.Background(), "garm-r-9"); err == nil {
		t.Fatalf("Get invented %+v without an enumeration", inst)
	}
}

func hasFlag(argv []string, flag string) bool {
	for _, a := range argv {
		if a == flag {
			return true
		}
	}
	return false
}

// The remote libvirt recipe: a UEFI Windows golden only boots when the OVMF
// firmware pair reaches `run --ephemeral` (else SeaBIOS + qemu64 and the guest
// hangs at the firmware), and the per-job size must be settable because the
// ephemeral default is 2 vCPU / 1024 MiB. Unset emits nothing.
func TestRemoteCreateLibvirtUEFIAndSize(t *testing.T) {
	const code = "/run/libvirt/nix-ovmf/edk2-x86_64-code.fd"
	const vars = "/run/libvirt/nix-ovmf/edk2-i386-vars.fd"
	for _, tc := range []struct {
		name          string
		loader, nvram string
		cpus, memMB   int
		suffix        []string
	}{
		{name: "unset emits nothing", suffix: nil},
		{name: "firmware only", loader: code, nvram: vars,
			suffix: []string{"--uefi-loader", code, "--uefi-nvram-template", vars}},
		{name: "size only", cpus: 4, memMB: 16384,
			suffix: []string{"--cpus", "4", "--memory-mb", "16384"}},
		{name: "all in fixed order", loader: code, nvram: vars, cpus: 4, memMB: 16384,
			suffix: []string{"--uefi-loader", code, "--uefi-nvram-template", vars, "--cpus", "4", "--memory-mb", "16384"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			b, fs, closeFn := newFakeBackend(t, "libvirt", 0)
			defer closeFn()
			b.LibvirtUEFILoader = tc.loader
			b.LibvirtUEFINVRAMTemplate = tc.nvram
			b.LibvirtCPUs = tc.cpus
			b.LibvirtMemoryMB = tc.memMB
			if _, err := b.Create(context.Background(), CreateArgs{Name: "job-win", SourceImage: "/storage/iso/golden.qcow2"}); err != nil {
				t.Fatalf("Create: %v", err)
			}
			want := []string{"run", "--ephemeral", "--backend", "libvirt", "--baseline", "job-win",
				"--base-image", "/storage/iso/golden.qcow2", "--source-image", "/storage/iso/golden.qcow2"}
			want = append(want, tc.suffix...)
			want = append(want, "--keep", "--log-format", "json")
			if !reflect.DeepEqual(fs.execArgv[0], want) {
				t.Fatalf("create argv=%v want exact %v", fs.execArgv[0], want)
			}
			if err := b.Delete(context.Background(), "job-win"); err != nil {
				t.Fatalf("Delete: %v", err)
			}
			wantDelete := []string{"ephemeral-destroy", "--backend", "libvirt", "--baseline", "job-win", "--log-format", "json"}
			if !reflect.DeepEqual(fs.execArgv[1], wantDelete) {
				t.Fatalf("delete argv=%v want %v", fs.execArgv[1], wantDelete)
			}
		})
	}
}

func TestRemoteNonLibvirtRecipesNeverReceiveLibvirtSettings(t *testing.T) {
	for _, target := range []string{"noop", "incus", "hyperv", "tart-macos"} {
		t.Run(target, func(t *testing.T) {
			b, fs, closeFn := newFakeBackend(t, target, 0)
			defer closeFn()
			b.LibvirtUEFILoader = "/x/code.fd"
			b.LibvirtUEFINVRAMTemplate = "/x/vars.fd"
			b.LibvirtCPUs = 4
			b.LibvirtMemoryMB = 16384
			if _, err := b.Create(context.Background(), CreateArgs{Name: "job-other"}); err != nil {
				t.Fatalf("Create: %v", err)
			}
			for _, a := range fs.execArgv[0] {
				switch a {
				case "--uefi-loader", "--uefi-nvram-template", "--cpus", "--memory-mb":
					t.Fatalf("target %q received a libvirt setting: %v", target, fs.execArgv[0])
				}
			}
		})
	}
}

// The remote Tart recipes: without an explicit size every per-job clone boots
// at the golden's own (4 CPU / 4096 MiB for the cirruslabs Ubuntu base), and
// jobs that link several large binaries at once are OOM-killed. tart_cpus /
// tart_memory_mb reach `run --ephemeral` as --cpus / --memory-mb, after the
// image pair and before the lifecycle suffix. Unset emits nothing.
func TestRemoteCreateTartSize(t *testing.T) {
	const image = "ghcr.io/cirruslabs/ubuntu:latest"
	for _, target := range []string{"tart-linux-arm", "tart-macos"} {
		for _, tc := range []struct {
			name        string
			cpus, memMB int
			suffix      []string
		}{
			{name: "unset emits nothing", suffix: nil},
			{name: "cpus only", cpus: 4, suffix: []string{"--cpus", "4"}},
			{name: "memory only", memMB: 12288, suffix: []string{"--memory-mb", "12288"}},
			{name: "both in fixed order", cpus: 4, memMB: 12288,
				suffix: []string{"--cpus", "4", "--memory-mb", "12288"}},
		} {
			t.Run(target+"/"+tc.name, func(t *testing.T) {
				b, fs, closeFn := newFakeBackend(t, target, 0)
				defer closeFn()
				b.TartCPUs = tc.cpus
				b.TartMemoryMB = tc.memMB
				if _, err := b.Create(context.Background(), CreateArgs{Name: "job-tart", SourceImage: image}); err != nil {
					t.Fatalf("Create: %v", err)
				}
				want := []string{"run", "--ephemeral", "--backend", target, "--baseline", "job-tart",
					"--base-image", image, "--source-image", image}
				want = append(want, tc.suffix...)
				want = append(want, "--keep", "--log-format", "json")
				if !reflect.DeepEqual(fs.execArgv[0], want) {
					t.Fatalf("create argv=%v want exact %v", fs.execArgv[0], want)
				}
			})
		}
	}
}

// The remote tart-linux-arm recipe: gosti's default disk (50 GB, a ~45 GB
// root fs) fills during large linux-arm64 builds. tart_disk_gb reaches
// `run --ephemeral` as --disk-gb, after --cpus / --memory-mb and before the
// lifecycle suffix. Unset emits nothing, and tart-macos (whose clones gosti
// never grows) does not receive it.
func TestRemoteCreateTartDiskGB(t *testing.T) {
	const image = "ghcr.io/cirruslabs/ubuntu:latest"
	for _, tc := range []struct {
		name   string
		target string
		cpus   int
		diskGB int
		suffix []string
	}{
		{name: "unset emits nothing", target: "tart-linux-arm", suffix: nil},
		{name: "disk only", target: "tart-linux-arm", diskGB: 100, suffix: []string{"--disk-gb", "100"}},
		{name: "after cpus", target: "tart-linux-arm", cpus: 4, diskGB: 100,
			suffix: []string{"--cpus", "4", "--disk-gb", "100"}},
		{name: "macos never receives it", target: "tart-macos", diskGB: 100, suffix: nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			b, fs, closeFn := newFakeBackend(t, tc.target, 0)
			defer closeFn()
			b.TartCPUs = tc.cpus
			b.TartDiskGB = tc.diskGB
			if _, err := b.Create(context.Background(), CreateArgs{Name: "job-tart", SourceImage: image}); err != nil {
				t.Fatalf("Create: %v", err)
			}
			want := []string{"run", "--ephemeral", "--backend", tc.target, "--baseline", "job-tart",
				"--base-image", image, "--source-image", image}
			want = append(want, tc.suffix...)
			want = append(want, "--keep", "--log-format", "json")
			if !reflect.DeepEqual(fs.execArgv[0], want) {
				t.Fatalf("create argv=%v want exact %v", fs.execArgv[0], want)
			}
		})
	}
}

func TestRemoteNonTartRecipesNeverReceiveTartSize(t *testing.T) {
	for _, target := range []string{"noop", "incus", "libvirt", "hyperv", "qemu-windows-arm"} {
		t.Run(target, func(t *testing.T) {
			b, fs, closeFn := newFakeBackend(t, target, 0)
			defer closeFn()
			b.TartCPUs = 4
			b.TartMemoryMB = 12288
			b.TartDiskGB = 100
			if _, err := b.Create(context.Background(), CreateArgs{Name: "job-other"}); err != nil {
				t.Fatalf("Create: %v", err)
			}
			for _, a := range fs.execArgv[0] {
				if a == "--cpus" || a == "--memory-mb" || a == "--disk-gb" {
					t.Fatalf("target %q received a Tart size: %v", target, fs.execArgv[0])
				}
			}
		})
	}
}

// TestRemoteCreateIncusSharedStoresFollowCapabilities proves the PM2/PM3
// remote recipe: the shared-store grants are forwarded as gosti's fixed flags,
// after nesting/nested KVM and before the resource caps, only for an Incus
// target, and never reach the delete argv.
func TestRemoteCreateIncusSharedStoresFollowCapabilities(t *testing.T) {
	for _, tc := range []struct {
		name      string
		nix       bool
		store     string
		guestPath string
		stores    []string
	}{
		{name: "unset emits nothing", stores: nil},
		{name: "nix store only", nix: true, stores: []string{"--incus-share-host-nix-store"}},
		{name: "reprobuild store mirrors host path", store: "/var/lib/reprobuild/shared-store",
			stores: []string{"--incus-reprobuild-store", "/var/lib/reprobuild/shared-store"}},
		{name: "both with guest path in fixed order", nix: true,
			store: "/var/lib/reprobuild/shared-store", guestPath: "/srv/repro-store",
			stores: []string{"--incus-share-host-nix-store",
				"--incus-reprobuild-store", "/var/lib/reprobuild/shared-store",
				"--incus-reprobuild-store-guest-path", "/srv/repro-store"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			b, fs, closeFn := newFakeBackend(t, "incus", 0)
			defer closeFn()
			b.IncusSecurityNesting = true
			b.IncusNestedKvm = true
			b.IncusShareHostNixStore = tc.nix
			b.IncusReprobuildStore = tc.store
			b.IncusReprobuildStoreGuestPath = tc.guestPath
			b.IncusLimitsCPU = 6

			if _, err := b.Create(context.Background(), CreateArgs{Name: "job-store"}); err != nil {
				t.Fatalf("Create: %v", err)
			}
			want := []string{"run", "--ephemeral", "--backend", "incus", "--baseline", "job-store",
				"--incus-security-nesting", "--incus-nested-kvm"}
			want = append(want, tc.stores...)
			want = append(want, "--cpus", "6", "--keep", "--log-format", "json")
			if !reflect.DeepEqual(fs.execArgv[0], want) {
				t.Fatalf("create argv=%v want exact %v", fs.execArgv[0], want)
			}
			if err := b.Delete(context.Background(), "job-store"); err != nil {
				t.Fatalf("Delete: %v", err)
			}
			wantDelete := []string{"ephemeral-destroy", "--backend", "incus", "--baseline", "job-store", "--log-format", "json"}
			if !reflect.DeepEqual(fs.execArgv[1], wantDelete) {
				t.Fatalf("delete argv=%v want exact store-free argv %v", fs.execArgv[1], wantDelete)
			}
		})
	}
}

// TestRemoteCreateNonIncusTargetsNeverReceiveSharedStores: the grants are
// Incus-only even if a RemoteBackend is constructed with them set directly.
func TestRemoteCreateNonIncusTargetsNeverReceiveSharedStores(t *testing.T) {
	for _, target := range []string{"libvirt", "tart-linux-arm"} {
		t.Run(target, func(t *testing.T) {
			b, fs, closeFn := newFakeBackend(t, target, 0)
			defer closeFn()
			b.IncusShareHostNixStore = true
			b.IncusReprobuildStore = "/var/lib/reprobuild/shared-store"
			b.IncusReprobuildStoreGuestPath = "/srv/repro-store"
			if _, err := b.Create(context.Background(), CreateArgs{Name: "job-x"}); err != nil {
				t.Fatalf("Create: %v", err)
			}
			for _, a := range fs.execArgv[0] {
				if strings.HasPrefix(a, "--incus-") || a == "/var/lib/reprobuild/shared-store" {
					t.Fatalf("%s create argv carries an Incus shared-store element %q: %v", target, a, fs.execArgv[0])
				}
			}
		})
	}
}

// TestRemoteCreateIncusHostRunQuotaFollowsSharedStores proves the host
// RunQuota grant: --incus-share-host-runquota (and the host socket the guest's
// rendezvous forwards to, when one is configured) is forwarded only when the
// operator opts in, after the shared stores and before the resource caps. The
// provider never sends a session: the job's session is set per job inside the
// guest, not per container. Unset emits nothing, so a host whose gosti
// predates the flags keeps receiving an argv it accepts.
func TestRemoteCreateIncusHostRunQuotaFollowsSharedStores(t *testing.T) {
	for _, tc := range []struct {
		name   string
		share  bool
		socket string
		flags  []string
	}{
		{name: "unset emits nothing", flags: nil},
		// A socket without the grant is refused by config validation; a
		// directly constructed backend must still send neither flag, since
		// gosti refuses --incus-runquota-host-socket on its own.
		{name: "socket without share emits nothing", socket: "/run/runquota/class-ci.sock", flags: nil},
		{name: "share uses the daemon endpoint", share: true,
			flags: []string{"--incus-share-host-runquota"}},
		{name: "share with a class socket", share: true, socket: "/run/runquota/class-ci.sock",
			flags: []string{"--incus-share-host-runquota",
				"--incus-runquota-host-socket", "/run/runquota/class-ci.sock"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			b, fs, closeFn := newFakeBackend(t, "incus", 0)
			defer closeFn()
			b.IncusShareHostNixStore = true
			b.IncusShareHostRunQuota = tc.share
			b.IncusRunQuotaHostSocket = tc.socket
			b.IncusLimitsCPU = 6

			if _, err := b.Create(context.Background(), CreateArgs{Name: "job-rq"}); err != nil {
				t.Fatalf("Create: %v", err)
			}
			want := []string{"run", "--ephemeral", "--backend", "incus", "--baseline", "job-rq",
				"--incus-share-host-nix-store"}
			want = append(want, tc.flags...)
			want = append(want, "--cpus", "6", "--keep", "--log-format", "json")
			if !reflect.DeepEqual(fs.execArgv[0], want) {
				t.Fatalf("create argv=%v want exact %v", fs.execArgv[0], want)
			}
			for _, a := range fs.execArgv[0] {
				if a == "--incus-runquota-session" {
					t.Fatalf("create argv carries a per-container session: %v", fs.execArgv[0])
				}
			}
			if err := b.Delete(context.Background(), "job-rq"); err != nil {
				t.Fatalf("Delete: %v", err)
			}
			wantDelete := []string{"ephemeral-destroy", "--backend", "incus", "--baseline", "job-rq", "--log-format", "json"}
			if !reflect.DeepEqual(fs.execArgv[1], wantDelete) {
				t.Fatalf("delete argv=%v want exact %v", fs.execArgv[1], wantDelete)
			}
		})
	}
}

// TestRemoteCreateNonIncusTargetsNeverReceiveHostRunQuota: the grant is
// Incus-only even if a RemoteBackend is constructed with it set directly.
func TestRemoteCreateNonIncusTargetsNeverReceiveHostRunQuota(t *testing.T) {
	for _, target := range []string{"libvirt", "tart-linux-arm", "noop"} {
		t.Run(target, func(t *testing.T) {
			b, fs, closeFn := newFakeBackend(t, target, 0)
			defer closeFn()
			b.IncusShareHostRunQuota = true
			b.IncusRunQuotaHostSocket = "/run/runquota/class-ci.sock"
			if _, err := b.Create(context.Background(), CreateArgs{Name: "job-x"}); err != nil {
				t.Fatalf("Create: %v", err)
			}
			for _, a := range fs.execArgv[0] {
				if strings.Contains(a, "runquota") {
					t.Fatalf("%s create argv carries a RunQuota element %q: %v", target, a, fs.execArgv[0])
				}
			}
		})
	}
}
