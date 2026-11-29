package clashservice

import (
	"os"
	"testing"
	"time"

	"mihomo-so/internal/profileschedule"
)

// TestFailedRefreshStillRecordsTheAttempt 锁定「下载失败也要推进 lastUpdate」：
// 否则下一次定时会在一个间隔内反复重试，订阅挂了就是死循环刷下载。
func TestFailedRefreshStillRecordsTheAttempt(t *testing.T) {
	dir := shortTempDir(t)
	// 指向一个必定连不上的端口，模拟订阅下载失败。
	schedule := &profileschedule.Schedule{
		URL:             "http://127.0.0.1:1/sub",
		IntervalMinutes: 60,
	}
	if err := profileschedule.Save(dir, schedule); err != nil {
		t.Fatalf("save schedule: %v", err)
	}

	before := time.Now()
	if err := refreshProfile(dir, schedule); err == nil {
		t.Fatal("连不上的订阅地址应当返回错误")
	}

	stored, err := profileschedule.Load(dir)
	if err != nil {
		t.Fatalf("load schedule: %v", err)
	}
	if stored == nil || stored.LastUpdateMs < before.UnixMilli() {
		t.Fatalf("下载失败后 lastUpdate 应当推进到现在，实际 %v", stored)
	}
	// 间距仍然是完整的一个周期，不是立即重试。
	delay, ok := stored.Delay(time.Now(), profileschedule.DesktopSettleDelay)
	if !ok {
		t.Fatal("失败后 schedule 应仍然有效")
	}
	if delay < 59*time.Minute {
		t.Fatalf("失败后下一次刷新应在约 60 分钟后，实际 %s", delay)
	}

	// 失败不改动 config.yaml：可用配置不能被异常订阅冲掉。
	if _, err := os.Stat(dir + "/" + configFileName); err == nil {
		t.Fatalf("下载失败不应该写出 config.yaml")
	}
}
