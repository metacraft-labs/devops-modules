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
	"fmt"
	"os"
	"strconv"
	"time"
)

// tartSlotBusyExitCode is what gosti exits with when a Tart host's one guest
// slot is taken (EX_TEMPFAIL). gosti admits a Tart guest only while no other
// Tart VM runs on the host, because guests on Tart's shared network can reach
// each other. The cap is permanent; see gosti's
// docs/contributors/tart-guest-isolation.md. The refusal is fast (no image
// pull, no clone) and means "try again later", not "this guest failed".
const tartSlotBusyExitCode = 75

// The slot is freed when the running job's guest stops, which is minutes
// away, not milliseconds. Returning the refusal to GARM at once would mark the
// instance failed; GARM retries a failed create only a few times
// (maxCreateAttempts) on its consolidation tick, so a burst of fast refusals
// burns those attempts in seconds and the pool then sits short until the
// instance is recreated. Waiting here, with backoff and inside GARM's own
// provider deadline, turns a busy slot into a slower create instead.
var tartSlotBackoff = []time.Duration{15 * time.Second, 30 * time.Second, 60 * time.Second}

const defaultTartSlotWait = 10 * time.Minute

// tartSlotSleep is replaced in tests.
var tartSlotSleep = func(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-t.C:
		return nil
	}
}

// tartSlotWait bounds the total wait. GOSTI_PROVIDER_TART_SLOT_WAIT_SEC
// overrides it; 0 disables waiting (the first refusal is returned).
func tartSlotWait() time.Duration {
	if v := os.Getenv("GOSTI_PROVIDER_TART_SLOT_WAIT_SEC"); v != "" {
		if secs, err := strconv.Atoi(v); err == nil && secs >= 0 {
			return time.Duration(secs) * time.Second
		}
	}
	return defaultTartSlotWait
}

func isTartTarget(backendID string) bool {
	return backendID == "tart-macos" || backendID == "tart-linux-arm"
}

// retryWhileTartSlotBusy runs attempt and, for a Tart target, repeats it with
// backoff for as long as it reports gosti's slot-busy exit code and the wait
// budget lasts. attempt returns its value, the gosti exit code it saw (-1 when
// there is none) and its error. Any other outcome is returned as is.
func retryWhileTartSlotBusy[T any](ctx context.Context, tart bool, what string,
	attempt func() (T, int, error)) (T, error) {
	budget := tartSlotWait()
	var waited time.Duration
	for n := 0; ; n++ {
		v, code, err := attempt()
		if err == nil || !tart || code != tartSlotBusyExitCode {
			return v, err
		}
		delay := tartSlotBackoff[min(n, len(tartSlotBackoff)-1)]
		if waited+delay > budget {
			var zero T
			return zero, fmt.Errorf("%s: the host's one Tart guest slot stayed "+
				"busy for %s (%d attempts); another Tart guest is running "+
				"there: %w", what, waited, n+1, err)
		}
		fmt.Fprintf(os.Stderr, "%s: the host's Tart guest slot is busy; "+
			"retrying in %s (attempt %d)\n", what, delay, n+1)
		if serr := tartSlotSleep(ctx, delay); serr != nil {
			var zero T
			return zero, fmt.Errorf("%s: %w (while waiting for the host's "+
				"Tart guest slot: %v)", what, serr, err)
		}
		waited += delay
	}
}
