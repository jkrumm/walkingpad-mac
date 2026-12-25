package ble

import (
	"context"
	"errors"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// failingEnable returns an enable func that fails the first n calls.
func failingEnable(n int32, calls *atomic.Int32) func() error {
	return func() error {
		if calls.Add(1) <= n {
			return errors.New("timeout enabling CentralManager")
		}
		return nil
	}
}

func TestAdapterGate_RetriesAfterFailedEnable(t *testing.T) {
	var calls atomic.Int32
	g := &adapterGate{enable: failingEnable(3, &calls)}

	for i := 1; i <= 3; i++ {
		err := g.ensure()
		if !errors.Is(err, ErrAdapterNotReady) {
			t.Fatalf("call %d: err = %v, want ErrAdapterNotReady", i, err)
		}
	}
	if err := g.ensure(); err != nil {
		t.Fatalf("call 4: err = %v, want nil once the cause is gone", err)
	}
	if err := g.ensure(); err != nil {
		t.Fatalf("call 5: %v", err)
	}
	if got := calls.Load(); got != 4 {
		t.Errorf("enable calls = %d, want 4 (success is cached, failures are not)", got)
	}
}

func TestAdapterGate_NeverEnablesConcurrently(t *testing.T) {
	var inFlight, maxInFlight, calls atomic.Int32
	g := &adapterGate{enable: func() error {
		n := inFlight.Add(1)
		defer inFlight.Add(-1)
		if n > maxInFlight.Load() {
			maxInFlight.Store(n)
		}
		time.Sleep(5 * time.Millisecond)
		if calls.Add(1) < 3 {
			return errors.New("not yet")
		}
		return nil
	}}

	var wg sync.WaitGroup
	for range 8 {
		wg.Add(1)
		go func() { defer wg.Done(); _ = g.ensure() }()
	}
	wg.Wait()
	if maxInFlight.Load() != 1 {
		t.Errorf("max concurrent enables = %d, want 1", maxInFlight.Load())
	}
}

// gateDialer is a LinkDialer whose Pick goes through an adapterGate like the
// production dialer, so a failing enable surfaces as a resolve error.
type gateDialer struct {
	*fakeDialer
	gate *adapterGate
}

func (d gateDialer) Pick(ctx context.Context, timeout time.Duration) (Discovered, error) {
	if err := d.gate.ensure(); err != nil {
		return Discovered{}, err
	}
	return d.fakeDialer.Pick(ctx, timeout)
}

func TestLink_ClearsAdapterStateWhenOnlyThePadIsMissing(t *testing.T) {
	var enableCalls atomic.Int32
	dialer := gateDialer{
		fakeDialer: &fakeDialer{pickErr: errors.New("no WalkingPad found in 8s")},
		gate:       &adapterGate{enable: failingEnable(1, &enableCalls)},
	}

	var mu sync.Mutex
	var states []error
	link := NewLink(LinkConfig{
		Logger:   quietLogger(),
		OnStatus: func(Status) {},
		OnAdapterState: func(err error) {
			mu.Lock()
			defer mu.Unlock()
			states = append(states, err)
		},
	}).WithDialer(dialer)
	link.backoff = fastBackoff

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { _ = link.Run(ctx); close(done) }()
	defer func() { cancel(); <-done }()

	// Enable fails once (adapter error), then works while the pad is still off.
	if !waitUntil(500*time.Millisecond, func() bool {
		mu.Lock()
		defer mu.Unlock()
		return len(states) >= 2
	}) {
		t.Fatal("no second adapter state report")
	}
	mu.Lock()
	defer mu.Unlock()
	if !errors.Is(states[0], ErrAdapterNotReady) || states[1] != nil {
		t.Errorf("adapter states = %v, want [ErrAdapterNotReady nil]", states)
	}
}

func TestLink_ConnectsAfterAdapterEnableRecovers(t *testing.T) {
	var enableCalls atomic.Int32
	dialer := gateDialer{
		fakeDialer: &fakeDialer{pickResult: Discovered{Address: "picked-1"}},
		gate:       &adapterGate{enable: failingEnable(1, &enableCalls)},
	}

	var mu sync.Mutex
	var states []error
	link := NewLink(LinkConfig{
		PollInterval: 50 * time.Millisecond,
		Watchdog:     time.Second,
		Logger:       quietLogger(),
		OnStatus:     func(Status) {},
		OnAdapterState: func(err error) {
			mu.Lock()
			defer mu.Unlock()
			states = append(states, err)
		},
	}).WithDialer(dialer)
	link.backoff = fastBackoff

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { _ = link.Run(ctx); close(done) }()
	defer func() { cancel(); <-done }()

	// First resolve fails (enable #1), Backoff(1) = 1 s, then enable #2 works.
	if !waitUntil(500*time.Millisecond, link.Connected) {
		t.Fatalf("link never connected after the adapter recovered; enable calls=%d", enableCalls.Load())
	}
	mu.Lock()
	defer mu.Unlock()
	if len(states) < 2 || !errors.Is(states[0], ErrAdapterNotReady) || states[len(states)-1] != nil {
		t.Errorf("adapter state callbacks = %v, want [ErrAdapterNotReady ... nil]", states)
	}
}

// startWriteLoop runs a writeLoop whose every write fails and returns the
// client plus a channel of the frames handed to write.
func startWriteLoop(t *testing.T, onErr ErrorHandler) (*Client, <-chan []byte) {
	t.Helper()
	c := &Client{writeCh: make(chan []byte, 16)}
	written := make(chan []byte, 16)
	ctx, cancel := context.WithCancel(context.Background())
	c.wg.Add(1)
	go c.writeLoop(ctx, func(b []byte) (int, error) {
		written <- b
		return 0, errWriteCause
	}, onErr)
	t.Cleanup(func() { cancel(); c.wg.Wait() })
	return c, written
}

var errWriteCause = errors.New("peripheral gone")

func receive[T any](t *testing.T, ch <-chan T) T {
	t.Helper()
	select {
	case v := <-ch:
		return v
	case <-time.After(2 * MinWriteGap):
		t.Fatal("timed out")
		panic("unreachable")
	}
}

func TestWriteLoop_FailedWriteReachesOnErr(t *testing.T) {
	got := make(chan error, 1)
	c, _ := startWriteLoop(t, func(err error) { got <- err })
	c.Write([]byte{1})

	err := receive(t, got)
	if !errors.Is(err, ErrWrite) || !errors.Is(err, errWriteCause) {
		t.Errorf("err = %v, want ErrWrite wrapping the cause", err)
	}
}

func TestWriteLoop_BlockedOnErrDoesNotHoldUpNextFrame(t *testing.T) {
	release := make(chan struct{})
	defer close(release)
	c, written := startWriteLoop(t, func(error) { <-release })
	c.Write([]byte{1})
	c.Write([]byte{2})

	receive(t, written)
	if b := receive(t, written); b[0] != 2 {
		t.Errorf("second frame = %v", b)
	}
}

func TestWriteLoop_LinkEndReportsUnsentCommands(t *testing.T) {
	c := &Client{writeCh: make(chan []byte, 16)}
	written := make(chan []byte, 16)
	var mu sync.Mutex
	var errs []error
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	c.wg.Add(1)
	go c.writeLoop(ctx, func(b []byte) (int, error) {
		written <- b
		return len(b), nil
	}, func(err error) {
		mu.Lock()
		defer mu.Unlock()
		errs = append(errs, err)
	})

	c.Write(EncodeStartBelt())
	receive(t, written)
	// Both land inside the gap that follows the first write.
	c.Write(EncodeStopBelt())
	c.Write(EncodeAskStats())
	cancel()
	c.wg.Wait()

	mu.Lock()
	defer mu.Unlock()
	if len(errs) != 1 {
		t.Fatalf("errors = %v, want exactly one for the stop", errs)
	}
	if !errors.Is(errs[0], ErrWrite) || errs[0].Error() != "ble: write failed: stop: link ended" {
		t.Errorf("err = %v", errs[0])
	}
}

func TestWriteLoop_NilOnErr(t *testing.T) {
	c, written := startWriteLoop(t, nil)
	c.Write([]byte{1})
	c.Write([]byte{2})

	receive(t, written)
	receive(t, written)
}
