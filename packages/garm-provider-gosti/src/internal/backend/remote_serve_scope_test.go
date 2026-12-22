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

// The argv this provider sends to a remote `gosti serve` must stay inside the
// daemon's `provider` caller scope: gosti `src/gosti/serve/exec_policy.nim`
// (`providerShapeReason`), documented in gosti docs/contributors/serve.md
// ("Callers and scopes"). A daemon that gives this provider a provider-scope
// token answers 403 to anything else, so an argv change here that leaves the
// scope would fail every create on every host that has moved to caller tokens.
//
// This test drives every recipe with every provider-admin option set and checks
// each forwarded argv against a copy of that scope. When it fails because a
// new option or verb is intended, the order is the one the 2026-09-24 rollout
// taught: extend gosti's provider scope first, roll serve out to every host,
// then change this provider and the table below.
package backend

import (
	"context"
	"regexp"
	"strings"
	"testing"
)

// scopeFlag is one option the provider scope admits for a subcommand.
type scopeFlag struct {
	value      bool     // takes a value
	repeatable bool     // may appear more than once
	targets    []string // empty: any target
}

var (
	scopeSized   = []string{"incus", "libvirt", "tart-linux-arm", "tart-macos"}
	scopeTargets = []string{"noop", "incus", "libvirt", "hyperv", "tart-macos", "tart-linux-arm", "qemu-windows-arm"}
	scopeName    = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9-]{0,62}$`)
	scopeLabel   = regexp.MustCompile(`^(garm-pool|garm-controller)=[A-Za-z0-9-]{1,64}$`)
	scopeSize    = regexp.MustCompile(`^[1-9][0-9]{0,8}$`)

	scopeBase = map[string]scopeFlag{
		"--backend":    {value: true},
		"--log-format": {value: true},
	}
	scopeBySubcommand = map[string]map[string]scopeFlag{
		"provision":         scopeWithBase(map[string]scopeFlag{"--baseline": {value: true}}),
		"ephemeral-destroy": scopeWithBase(map[string]scopeFlag{"--baseline": {value: true}}),
		"ephemeral-label": scopeWithBase(map[string]scopeFlag{
			"--baseline": {value: true},
			"--label":    {value: true, repeatable: true},
		}),
		"ephemeral-list": scopeWithBase(map[string]scopeFlag{
			"--name":  {value: true},
			"--label": {value: true},
		}),
		"run": scopeWithBase(map[string]scopeFlag{
			"--ephemeral":                         {},
			"--keep":                              {},
			"--baseline":                          {value: true},
			"--base-image":                        {value: true},
			"--source-image":                      {value: true},
			"--incus-profile":                     {value: true, repeatable: true, targets: []string{"incus"}},
			"--incus-security-nesting":            {targets: []string{"incus"}},
			"--incus-nested-kvm":                  {targets: []string{"incus"}},
			"--incus-share-host-nix-store":        {targets: []string{"incus"}},
			"--incus-reprobuild-store":            {value: true, targets: []string{"incus"}},
			"--incus-reprobuild-store-guest-path": {value: true, targets: []string{"incus"}},
			"--incus-share-host-runquota":         {targets: []string{"incus"}},
			"--incus-runquota-host-socket":        {value: true, targets: []string{"incus"}},
			"--incus-cpu-idle":                    {targets: []string{"incus"}},
			"--incus-memory-low-mb":               {value: true, targets: []string{"incus"}},
			"--uefi-loader":                       {value: true, targets: []string{"libvirt"}},
			"--uefi-nvram-template":               {value: true, targets: []string{"libvirt"}},
			"--cpus":                              {value: true, targets: scopeSized},
			"--memory-mb":                         {value: true, targets: scopeSized},
			"--disk-gb":                           {value: true, targets: []string{"tart-linux-arm"}},
		}),
	}
)

func scopeWithBase(m map[string]scopeFlag) map[string]scopeFlag {
	for k, v := range scopeBase {
		m[k] = v
	}
	return m
}

func scopeContains(xs []string, x string) bool {
	for _, y := range xs {
		if y == x {
			return true
		}
	}
	return false
}

// scopeProblem returns "" when argv is inside the provider scope.
func scopeProblem(argv []string) string {
	if len(argv) == 0 {
		return "empty argv"
	}
	flags, ok := scopeBySubcommand[argv[0]]
	if !ok {
		return "subcommand " + argv[0] + " is outside the provider scope"
	}
	seen := map[string]int{}
	values := map[string][]string{}
	for i := 1; i < len(argv); i++ {
		a := argv[i]
		f, ok := flags[a]
		if !ok {
			return "token " + a + " is not a provider-scope option for " + argv[0]
		}
		seen[a]++
		if f.value {
			if i+1 >= len(argv) {
				return a + " has no value"
			}
			v := argv[i+1]
			if v == "" || strings.HasPrefix(v, "-") {
				return a + " value " + v + " is empty or an option"
			}
			values[a] = append(values[a], v)
			i++
		}
	}
	target := ""
	if v := values["--backend"]; len(v) == 1 {
		target = v[0]
	}
	if !scopeContains(scopeTargets, target) {
		return "--backend " + target + " is not a provider-scope target"
	}
	if v := values["--log-format"]; len(v) != 1 || v[0] != "json" {
		return "--log-format must be given once, as json"
	}
	for name, f := range flags {
		if !f.repeatable && seen[name] > 1 {
			return name + " given more than once"
		}
		if seen[name] > 0 && len(f.targets) > 0 && !scopeContains(f.targets, target) {
			return name + " is not used with --backend " + target
		}
	}
	for _, flag := range []string{"--baseline", "--name"} {
		for _, v := range values[flag] {
			if !scopeName.MatchString(v) {
				return flag + " " + v + " is not an instance name"
			}
		}
	}
	for _, v := range values["--label"] {
		if !scopeLabel.MatchString(v) {
			return "--label " + v + " is not garm-pool=<id> or garm-controller=<id>"
		}
	}
	for _, flag := range []string{"--cpus", "--memory-mb", "--disk-gb", "--incus-memory-low-mb"} {
		for _, v := range values[flag] {
			if !scopeSize.MatchString(v) {
				return flag + " " + v + " is not a plain positive decimal"
			}
		}
	}
	switch argv[0] {
	case "provision":
		if target != "noop" {
			return "provision is only for noop"
		}
	case "run":
		if target == "noop" || seen["--ephemeral"] != 1 || seen["--keep"] != 1 || seen["--baseline"] != 1 {
			return "run needs --ephemeral, --keep and one --baseline, and not noop"
		}
		if seen["--base-image"] != seen["--source-image"] ||
			(seen["--base-image"] == 1 && values["--base-image"][0] != values["--source-image"][0]) {
			return "the image pair is not sent together with one value"
		}
		if seen["--uefi-loader"] != seen["--uefi-nvram-template"] {
			return "the firmware pair is not sent together"
		}
	case "ephemeral-list":
		if seen["--name"]+seen["--label"] != 1 {
			return "ephemeral-list takes exactly one filter"
		}
	}
	return ""
}

// Every recipe, every target the remote enum names, every provider-admin
// option set: each forwarded argv stays inside the serve provider scope.
func TestRemoteArgvStaysInsideServeProviderScope(t *testing.T) {
	const (
		name = "garm-4xk2p9qzt1mbn7"
		pool = "0c5e3f0a-8d1b-4c2e-9f7a-1b2c3d4e5f60"
		ctrl = "9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d"
	)
	for _, target := range scopeTargets {
		t.Run(target, func(t *testing.T) {
			b, fs, done := newFakeBackend(t, target, 0)
			defer done()
			// Every provider-admin option at once. Each recipe forwards only
			// the ones its target reads.
			b.IncusProfiles = []string{"default", "ci-store"}
			b.IncusSecurityNesting = true
			b.IncusNestedKvm = true
			b.IncusShareHostNixStore = true
			b.IncusReprobuildStore = "/var/lib/reprobuild/shared-store"
			b.IncusReprobuildStoreGuestPath = "/srv/repro-store"
			b.IncusShareHostRunQuota = true
			b.IncusRunQuotaHostSocket = "/run/runquota/runquotad.sock"
			b.IncusLimitsCPU = 6
			b.IncusLimitsMemoryMB = 16384
			b.LibvirtUEFILoader = "/run/libvirt/nix-ovmf/OVMF_CODE.fd"
			b.LibvirtUEFINVRAMTemplate = "/run/libvirt/nix-ovmf/OVMF_VARS.fd"
			b.LibvirtCPUs = 4
			b.LibvirtMemoryMB = 16384
			b.TartCPUs = 8
			b.TartMemoryMB = 20480
			b.TartDiskGB = 100

			ctx := context.Background()
			if _, err := b.Create(ctx, CreateArgs{
				Name: name, PoolID: pool, ControllerID: ctrl,
				SourceImage: "runner-golden", Bootstrap: []byte("#cloud-config\n"),
			}); err != nil {
				t.Fatalf("Create: %v", err)
			}
			if err := b.Delete(ctx, name); err != nil {
				t.Fatalf("Delete: %v", err)
			}
			// The fake prints no inventory line, so these fail closed; only
			// the argv they forward matters here.
			_, _ = b.Get(ctx, name)
			_, _ = b.List(ctx, pool)
			_, _ = b.ListByController(ctx, ctrl)

			if len(fs.execArgv) != 6 {
				t.Fatalf("want 6 forwarded argvs (create, label, delete, get, list, list-by-controller), got %d: %v", len(fs.execArgv), fs.execArgv)
			}
			for i, argv := range fs.execArgv {
				if p := scopeProblem(argv); p != "" {
					t.Errorf("argv %v is outside the serve provider scope: %s", argv, p)
				}
				// User-data only with a create (`run`, or `provision` for noop).
				if fs.execUserData[i] != "" && argv[0] != "run" && argv[0] != "provision" {
					t.Errorf("user-data sent with %v; the provider scope admits it only with run or provision", argv)
				}
			}
		})
	}
}

// The checker itself refuses what the scope refuses (positive control: a
// checker that admits everything would pass the test above vacuously).
func TestServeProviderScopeCheckerRefuses(t *testing.T) {
	for _, argv := range [][]string{
		{"crud", "list_vms", "--backend", "incus"},
		{"run", "--ephemeral", "--backend", "incus", "--baseline", "j", "--keep", "--log-format", "json", "--", "id"},
		{"run", "--ephemeral", "--backend", "incus", "--baseline", "j", "--keep", "--log-format", "json", "--timeout-sec", "90"},
		{"run", "--ephemeral", "--backend", "libvirt", "--baseline", "j", "--keep", "--log-format", "json", "--incus-nested-kvm"},
		{"run", "--ephemeral", "--backend", "incus", "--baseline", "j", "--keep", "--log-format", "json", "--incus-runquota-session", "s"},
		{"run", "--ephemeral", "--backend", "utm-windows-arm", "--baseline", "j", "--keep", "--log-format", "json"},
		{"ephemeral-destroy", "--backend", "incus", "--baseline", "../x", "--log-format", "json"},
		{"ephemeral-list", "--backend", "incus", "--log-format", "json"},
		{"ephemeral-label", "--backend", "incus", "--baseline", "j", "--label", "owner=x", "--log-format", "json"},
		{"provision", "--backend", "incus", "--baseline", "j", "--log-format", "json"},
	} {
		if scopeProblem(argv) == "" {
			t.Errorf("checker admitted %v", argv)
		}
	}
}
