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

package backend

import (
	"context"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"testing"
	"time"
)

// recordTartSlotSleeps replaces the backoff sleep with a recorder for the
// test's duration, so the schedule is asserted without waiting it out.
func recordTartSlotSleeps(t *testing.T) *[]time.Duration {
	t.Helper()
	var slept []time.Duration
	old := tartSlotSleep
	tartSlotSleep = func(ctx context.Context, d time.Duration) error {
		slept = append(slept, d)
		return nil
	}
	t.Cleanup(func() { tartSlotSleep = old })
	return &slept
}

// A gosti that exits with the slot-busy code `busy` times, then stays up the
// way a launched guest's gosti does.
func slotBusyGosti(t *testing.T, busy int) (path, attempts string) {
	t.Helper()
	tmp := t.TempDir()
	attempts = filepath.Join(tmp, "attempts")
	path = filepath.Join(tmp, "gosti")
	script := "#!/bin/sh\n" +
		"n=$(cat " + shellSingleQuote(attempts) + " 2>/dev/null || echo 0)\n" +
		"n=$((n+1)); echo $n > " + shellSingleQuote(attempts) + "\n" +
		"if [ $n -le " + strconv.Itoa(busy) + " ]; then\n" +
		"  echo 'gosti: TartBackend: refusing a new Tart guest: this host runs one Tart guest at a time' >&2\n" +
		"  exit 75\n" +
		"fi\n" +
		"sleep 30\n"
	if err := os.WriteFile(path, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	return path, attempts
}

func tartCreateArgs(name string) CreateArgs {
	return CreateArgs{Name: name, ControllerID: "ctrl", PoolID: "pool",
		SourceImage: "ghcr.io/example/golden:fixture", OSName: "linux",
		Bootstrap: []byte("#!/bin/sh\necho hi\n")}
}

func readAttempts(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return strings.TrimSpace(string(data))
}

// A busy slot is waited out with backoff instead of failing the instance:
// failing it hands GARM a fast error it retries only a few times.
func TestGostiCreateWaitsOutABusyTartSlot(t *testing.T) {
	t.Setenv("GOSTI_DARWIN_ASUSER_UID", "")
	slept := recordTartSlotSleeps(t)
	mock, attempts := slotBusyGosti(t, 2)
	b := &GostiRunBackend{GostiPath: mock, BackendID: "tart-linux-arm",
		GuestOS: "linux", StateDir: filepath.Join(t.TempDir(), "state")}
	inst, err := b.Create(context.Background(), tartCreateArgs("garm-slot-wait"))
	if err != nil {
		t.Fatalf("Create failed on a slot that freed up: %v", err)
	}
	t.Cleanup(func() { _ = b.Delete(context.Background(), inst.ProviderID) })
	if got := readAttempts(t, attempts); got != "3" {
		t.Fatalf("gosti was launched %s times, want 3", got)
	}
	if want := []time.Duration{15 * time.Second, 30 * time.Second}; !reflect.DeepEqual(*slept, want) {
		t.Fatalf("backoff %v, want %v", *slept, want)
	}
}

// The wait is bounded: past the budget the refusal is returned, and no
// instance is recorded.
func TestGostiCreateGivesUpOnASlotThatStaysBusy(t *testing.T) {
	t.Setenv("GOSTI_DARWIN_ASUSER_UID", "")
	t.Setenv("GOSTI_PROVIDER_TART_SLOT_WAIT_SEC", "60")
	slept := recordTartSlotSleeps(t)
	mock, attempts := slotBusyGosti(t, 9)
	stateDir := filepath.Join(t.TempDir(), "state")
	b := &GostiRunBackend{GostiPath: mock, BackendID: "tart-macos",
		GuestOS: "macos", StateDir: stateDir}
	_, err := b.Create(context.Background(), tartCreateArgs("garm-slot-busy"))
	if err == nil {
		t.Fatal("Create reported success while the slot never freed")
	}
	if !strings.Contains(err.Error(), "slot stayed busy") ||
		!strings.Contains(err.Error(), "exit status 75") {
		t.Fatalf("error does not name the busy slot: %v", err)
	}
	if got := readAttempts(t, attempts); got != "3" {
		t.Fatalf("gosti was launched %s times, want 3 (15s + 30s fit in 60s, 60s more does not)", got)
	}
	if want := []time.Duration{15 * time.Second, 30 * time.Second}; !reflect.DeepEqual(*slept, want) {
		t.Fatalf("backoff %v, want %v", *slept, want)
	}
	if _, statErr := os.Stat(filepath.Join(stateDir, "instances", "garm-slot-busy", "state.json")); statErr == nil {
		t.Fatal("Create persisted state for an instance that never started")
	}
}

// Only Tart has a host slot: exit 75 from any other backend is an ordinary
// failure, returned at once.
func TestGostiCreateDoesNotWaitForNonTartBackends(t *testing.T) {
	t.Setenv("GOSTI_DARWIN_ASUSER_UID", "")
	slept := recordTartSlotSleeps(t)
	mock, attempts := slotBusyGosti(t, 9)
	b := &GostiRunBackend{GostiPath: mock, BackendID: "qemu-windows-arm",
		GuestOS: "windows", StateDir: filepath.Join(t.TempDir(), "state")}
	args := tartCreateArgs("garm-not-tart")
	args.OSName = "windows"
	if _, err := b.Create(context.Background(), args); err == nil {
		t.Fatal("Create succeeded for a gosti that exited 75")
	}
	if got := readAttempts(t, attempts); got != "1" || len(*slept) != 0 {
		t.Fatalf("non-Tart create retried: %s launches, sleeps %v", got, *slept)
	}
}

func TestRemoteCreateWaitsOutABusyTartSlot(t *testing.T) {
	slept := recordTartSlotSleeps(t)
	b, fs, closeFn := newFakeBackend(t, "tart-linux-arm", 0)
	defer closeFn()
	fs.exitCodes = []int{75, 75}
	if _, err := b.Create(context.Background(), CreateArgs{Name: "job-slot",
		SourceImage: "ghcr.io/example/golden:fixture"}); err != nil {
		t.Fatalf("Create failed on a slot that freed up: %v", err)
	}
	creates := 0
	for _, argv := range fs.execArgv {
		if len(argv) > 0 && argv[0] == "run" {
			creates++
		}
	}
	if creates != 3 {
		t.Fatalf("%d create execs, want 3", creates)
	}
	if want := []time.Duration{15 * time.Second, 30 * time.Second}; !reflect.DeepEqual(*slept, want) {
		t.Fatalf("backoff %v, want %v", *slept, want)
	}
}

func TestRemoteCreateNonTartExit75IsAnOrdinaryFailure(t *testing.T) {
	slept := recordTartSlotSleeps(t)
	b, fs, closeFn := newFakeBackend(t, "incus", 75)
	defer closeFn()
	if _, err := b.Create(context.Background(), CreateArgs{Name: "job-incus"}); err == nil {
		t.Fatal("Create succeeded with worker exit 75")
	}
	if len(fs.execArgv) != 1 || len(*slept) != 0 {
		t.Fatalf("non-Tart remote create retried: %d execs, sleeps %v", len(fs.execArgv), *slept)
	}
}

func TestRetryWhileTartSlotBusyStopsWhenTheContextEnds(t *testing.T) {
	old := tartSlotSleep
	tartSlotSleep = func(ctx context.Context, d time.Duration) error { return context.Canceled }
	t.Cleanup(func() { tartSlotSleep = old })
	calls := 0
	_, err := retryWhileTartSlotBusy(context.Background(), true, "x",
		func() (int, int, error) { calls++; return 0, 75, os.ErrDeadlineExceeded })
	if err == nil || calls != 1 {
		t.Fatalf("calls=%d err=%v; want one call and an error", calls, err)
	}
}
