package profilerefresh

import (
	"errors"
	"time"

	"mihomo-so/internal/profileschedule"
)

// RefreshAndRecord downloads the subscription of schedule into dir and records
// the attempt in dir's schedule file.
//
// The attempt is recorded even when the download fails: the next refresh then
// waits a full interval instead of retrying in a tight loop, which is what a
// dead subscription would otherwise cause. The returned error is the download
// error (or the failure to record it), so callers still see the failure.
//
// This is the single implementation the desktop daemon, the mobile tunnel and
// the profile API use to refresh a subscription; they only differ in what they
// do with the new config afterwards.
func RefreshAndRecord(dir string, schedule *profileschedule.Schedule) error {
	if schedule == nil || !schedule.Scheduled() {
		return errors.New("profile schedule is empty")
	}

	refreshErr := RefreshFile(dir, schedule.URL, schedule.Script)

	schedule.LastUpdateMs = time.Now().UnixMilli()
	if saveErr := profileschedule.Save(dir, schedule); saveErr != nil {
		if refreshErr == nil {
			return saveErr
		}
	}
	return refreshErr
}
