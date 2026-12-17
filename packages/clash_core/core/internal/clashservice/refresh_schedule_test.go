package clashservice

import (
	"os"
	"testing"
	"time"

	"mihomo-so/internal/profileschedule"
)

// TestFailedRefreshStillRecordsTheAttempt locks 'a failed download also advances lastUpdate':
// otherwise the next timer retries repeatedly within one interval, looping downloads forever when the subscription is down.
func TestFailedRefreshStillRecordsTheAttempt(t *testing.T) {
	dir := shortTempDir(t)
	// Point at a port that can never connect to simulate a subscription download failure.
	schedule := &profileschedule.Schedule{
		URL:             "http://127.0.0.1:1/sub",
		IntervalMinutes: 60,
	}
	if err := profileschedule.Save(dir, schedule); err != nil {
		t.Fatalf("save schedule: %v", err)
	}

	before := time.Now()
	if err := refreshProfile(dir, schedule); err == nil {
		t.Fatal("an unreachable subscription URL should return an error")
	}

	stored, err := profileschedule.Load(dir)
	if err != nil {
		t.Fatalf("load schedule: %v", err)
	}
	if stored == nil || stored.LastUpdateMs < before.UnixMilli() {
		t.Fatalf("after a failed download lastUpdate should advance to now, got %v", stored)
	}
	// The interval is still a full period, not an immediate retry.
	delay, ok := stored.Delay(time.Now(), profileschedule.DesktopSettleDelay)
	if !ok {
		t.Fatal("schedule should remain valid after failure")
	}
	if delay < 59*time.Minute {
		t.Fatalf("next refresh after failure should be in about 60 minutes, got %s", delay)
	}

	// Failure does not modify config.yaml: a working config must not be wiped by a bad subscription.
	if _, err := os.Stat(dir + "/" + configFileName); err == nil {
		t.Fatalf("a failed download should not write config.yaml")
	}
}
