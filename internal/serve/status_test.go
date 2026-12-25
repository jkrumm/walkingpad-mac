package serve

import (
	"errors"
	"fmt"
	"sync"
	"testing"
	"time"

	"github.com/jkrumm/walkingpad-mac/internal/ble"
)

func TestStatusProvider_RoundTrip(t *testing.T) {
	sp := newStatusProvider("WalkingPad")

	// Default: disconnected, empty frame.
	frame, ts, connected := sp.LastFrame()
	if connected || !ts.IsZero() || frame.State != ble.BeltStopped {
		t.Errorf("initial state wrong: connected=%v ts=%v state=%v", connected, ts, frame.State)
	}
	if got := sp.DeviceInfo(); got.Name != "WalkingPad" || got.Address != "" {
		t.Errorf("device info before connect: %+v", got)
	}

	// Connect.
	sp.markConnected("addr-1")
	if got := sp.DeviceInfo(); got.Address != "addr-1" {
		t.Errorf("device addr after connect: %q", got.Address)
	}
	frame, ts, connected = sp.LastFrame()
	if !connected || !ts.IsZero() || frame != (ble.Status{State: ble.BeltUnknown}) {
		t.Errorf("before the first frame: connected=%v ts=%v frame=%+v", connected, ts, frame)
	}

	// Observe a frame.
	now := time.Date(2026, 5, 17, 14, 0, 0, 0, time.UTC)
	sp.observe(ble.Status{State: ble.BeltActive, SpeedKmh: 4.5}, now)
	frame, ts, connected = sp.LastFrame()
	if !connected || !ts.Equal(now) || frame.State != ble.BeltActive || frame.SpeedKmh != 4.5 {
		t.Errorf("observe round-trip: connected=%v ts=%v frame=%+v", connected, ts, frame)
	}

	// Disconnect preserves the last frame for the UI.
	sp.markDisconnected()
	frame, _, connected = sp.LastFrame()
	if connected {
		t.Error("expected connected=false after disconnect")
	}
	if frame.SpeedKmh != 4.5 {
		t.Errorf("last frame should survive disconnect: %+v", frame)
	}

	// A reconnect withholds it until the new connection's first frame, and a
	// drop before that frame brings it back.
	sp.markConnected("addr-1")
	if frame, _, _ = sp.LastFrame(); frame != (ble.Status{State: ble.BeltUnknown}) {
		t.Errorf("after reconnect: %+v", frame)
	}
	sp.markDisconnected()
	if frame, ts, _ = sp.LastFrame(); frame.SpeedKmh != 4.5 || !ts.Equal(now) {
		t.Errorf("last frame should survive a connection without a frame: ts=%v frame=%+v", ts, frame)
	}
}

func TestStatusProvider_AdapterState(t *testing.T) {
	sp := &statusProvider{}
	if got := sp.AdapterError(); got != "" {
		t.Errorf("initial adapter error = %q", got)
	}
	cause := fmt.Errorf("%w: %w", ble.ErrAdapterNotReady, errors.New("timeout enabling CentralManager"))
	// Pinned address: the error arrives from Dial as is. Unpinned: Pick wraps it in "scan: ".
	for _, err := range []error{cause, fmt.Errorf("scan: %w", cause)} {
		sp.setAdapterState(err)
		if got := sp.AdapterError(); got != "timeout enabling CentralManager" {
			t.Errorf("adapter error for %q = %q", err, got)
		}
	}
	sp.setAdapterState(nil)
	if got := sp.AdapterError(); got != "" {
		t.Errorf("adapter error after recovery = %q", got)
	}
}

func TestStatusProvider_ConcurrentReadersAndWriter(t *testing.T) {
	// Race-detector smoke test: one observer + many readers in parallel. Each
	// goroutine runs a fixed number of operations, so the test runs as long as
	// its work and never depends on the clock.
	const ops = 5000
	sp := newStatusProvider("WalkingPad")
	sp.markConnected("a")

	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		for i := 0; i < ops; i++ {
			sp.observe(ble.Status{State: ble.BeltActive, SpeedKmh: 3}, time.Now())
		}
	}()

	for i := 0; i < 4; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for j := 0; j < ops; j++ {
				_, _, _ = sp.LastFrame()
				_ = sp.DeviceInfo()
			}
		}()
	}

	wg.Wait()
}
