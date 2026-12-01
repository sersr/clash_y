package main

import (
	"sync"
	"time"

	"github.com/metacubex/mihomo/tunnel/statistic"
)

// TrafficSink receives the byte-per-second rates mihomo already maintains.
//
// mihomo swaps its upload/download counters once per second (see
// statistic.Manager.handle), so DefaultManager.Now() is exactly what its
// /traffic endpoint streams. Reporting from inside the process removes the
// WebSocket hop Android used to run in a second thread.
type TrafficSink func(up, down int64)

var (
	trafficMu   sync.Mutex
	trafficSink TrafficSink
	trafficDone chan struct{}
)

// setTrafficSink installs (or clears, with nil) the receiver for traffic
// samples. The reporter keeps running while the tunnel is up; samples are
// dropped while no sink is registered.
func setTrafficSink(sink TrafficSink) {
	trafficMu.Lock()
	trafficSink = sink
	trafficMu.Unlock()
}

// startTrafficReport starts the one-second sampler. Calling it twice keeps the
// first loop: startTun recreates the runtime but the reporter is stateless.
func startTrafficReport() {
	trafficMu.Lock()
	defer trafficMu.Unlock()
	if trafficDone != nil {
		return
	}
	done := make(chan struct{})
	trafficDone = done

	go func() {
		ticker := time.NewTicker(time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-done:
				return
			case <-ticker.C:
				up, down := statistic.DefaultManager.Now()
				trafficMu.Lock()
				sink := trafficSink
				trafficMu.Unlock()
				if sink != nil {
					sink(up, down)
				}
			}
		}
	}()
}

// stopTrafficReport stops the sampler. Idempotent.
func stopTrafficReport() {
	trafficMu.Lock()
	done := trafficDone
	trafficDone = nil
	trafficMu.Unlock()
	if done != nil {
		close(done)
	}
}
