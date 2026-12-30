package serve

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"sync"
	"time"

	"github.com/jkrumm/walkingpad-mac/internal/api"
	"github.com/jkrumm/walkingpad-mac/internal/ble"
)

// linkSender is the subset of *ble.Link the controller needs. Lets tests
// inject a fake without dragging the full Link in.
type linkSender interface {
	Send(frame []byte) error
}

// statusReader is the subset of statusProvider the controller needs to observe
// the belt state. The controller polls it to wait out the 3-2-1 start ramp
// before applying a target speed (see startAtSpeed).
type statusReader interface {
	LastFrame() (ble.Status, time.Time, bool)
}

// Defaults for the wait-for-active loop. The P1 ramps 0x09→0x08→0x07→0x02 over
// ~3 s and frames refresh at the 1 s ask-stats cadence, so active is typically
// visible ~5 s after the start frame is queued. The timeout leaves slack for a
// slow BLE write gap or a reconnect blip; if the belt never reaches active
// (obstruction, child lock) the call fails rather than hanging.
const (
	defaultActivePoll    = 300 * time.Millisecond
	defaultActiveTimeout = 15 * time.Second
)

const (
	// stopConfirmTimeout is how long Stop waits to see the belt stopping or
	// standing. It stays below the app's 20 s request timeout.
	stopConfirmTimeout = 15 * time.Second
	// stopLatchFor is how long after a Stop a belt that still reads ACTIVE gets
	// the stop frame again. It outlives the answer: a reconnect can take longer.
	stopLatchFor = 30 * time.Second
	// stopResendAfter is the ACTIVE frame after a stop frame that triggers the
	// next one. The first may have been under way before the stop was written.
	stopResendAfter = 2
	// startSettle is how long after a start frame was queued a standing belt
	// proves nothing: the frame may still wait behind the 700 ms write gap, so
	// the ramp can begin after a frame that reads STOPPED.
	startSettle = 8 * time.Second
)

// controller is the api.Controller implementation backed by a *ble.Link. Each
// method encodes the appropriate WiLink frame and queues it on the link's
// rate-limited writer; multi-frame commands rely on the writer's 700 ms gap to
// keep the device from dropping them.
type controller struct {
	link   linkSender
	status statusReader

	// activePoll / activeTimeout govern the wait-for-active loop. Fields (not
	// constants) so tests can shrink them.
	activePoll    time.Duration
	activeTimeout time.Duration

	// mu makes "check for a stop, then queue the frame" one step, so no frame of
	// a pending command can be queued behind the stop frame.
	mu sync.Mutex
	// stopped is closed and replaced by every Stop. A start or speed command
	// keeps the channel it found on arrival: closed means a stop came after it.
	stopped chan struct{}
	// latch is the stop that still holds, or nil. Read it through openLatch.
	latch *stopLatch
	// last is the state of this connection's newest frame, BeltUnknown before it.
	last ble.BeltState
	// startSentAt is when a start frame was queued whose ramp has not shown yet;
	// zero otherwise.
	startSentAt time.Time

	log *slog.Logger
}

// stopLatch keeps a stop in force until a frame shows that the belt obeyed.
type stopLatch struct {
	until time.Time
	// resend makes the next ACTIVE frame send the stop again at once: the last
	// stop frame was not sent, went out on an earlier connection, or met the
	// ramp, in which the pad ignores it.
	resend bool
	// active counts the ACTIVE frames since the last stop frame.
	active int
	// done is closed when the latch ends before its time; err is set before that,
	// nil when the belt was seen stopping or standing.
	done chan struct{}
	err  error
}

func newController(link linkSender, status statusReader, log *slog.Logger) *controller {
	return &controller{
		link:          link,
		status:        status,
		log:           log,
		last:          ble.BeltUnknown,
		activePoll:    defaultActivePoll,
		activeTimeout: defaultActiveTimeout,
		stopped:       make(chan struct{}),
	}
}

// Start switches to manual mode and gets the belt moving at speedKmh. When a
// speed is requested it starts the belt (if not already running), waits out the
// 3-2-1 ramp, then applies the speed — the P1 ignores set-speed while STOPPED
// or ramping, settling at its stored START_SPEED pref instead, so the bump must
// come after the belt reaches ACTIVE (verified on the user's P1, 2026-05-21).
// speedKmh == 0 means "just start; leave the speed at the device default".
// A start that is not refused ends an earlier stop that still holds. A start
// whose ctx is cancelled sends nothing more and leaves such a stop in force.
func (c *controller) Start(ctx context.Context, speedKmh float64) error {
	if speedKmh <= 0 {
		return c.ensureRunning(ctx, c.stopSignal())
	}
	return c.startAtSpeed(ctx, speedKmh)
}

// Stop sends set-speed 0 (docs/protocol.md §8 — confirmed on hardware to halt the belt),
// cancels every start and speed command that has not finished, and returns nil
// only once a frame shows the belt stopping or standing.
//
// One stop frame is not enough: a stalled link drops it, and the P1 ignores a
// set-speed before ACTIVE (internal/AGENTS.md gotcha 10), so after a stop during
// the 3-2-1 ramp the belt still starts. The stop therefore stays latched for
// stopLatchFor and onFrame sends the frame again while the belt reads ACTIVE.
// After stopConfirmTimeout Stop returns api.ErrStopUnconfirmed; neither that nor
// a cancelled ctx ends the latch. Without a link the stop is latched all the same.
func (c *controller) Stop(ctx context.Context) error {
	latch := c.latchStop()
	deadline := time.NewTimer(stopConfirmTimeout)
	defer deadline.Stop()
	select {
	case <-latch.done:
		return latch.err
	case <-deadline.C:
		return api.ErrStopUnconfirmed
	case <-ctx.Done():
		return ctx.Err()
	}
}

// latchStop cancels the pending commands, sets the latch (or renews the one
// that holds) and sends the stop frame.
func (c *controller) latchStop() *stopLatch {
	c.mu.Lock()
	defer c.mu.Unlock()
	close(c.stopped)
	c.stopped = make(chan struct{})
	latch := c.openLatch()
	if latch == nil {
		latch = &stopLatch{done: make(chan struct{})}
		c.latch = latch
	}
	latch.until = time.Now().Add(stopLatchFor)
	c.sendStop(latch)
	return latch
}

// sendStop queues one stop frame for latch. A frame the link refuses is not an
// error of the stop: the latch sends it again. Callers hold mu.
func (c *controller) sendStop(latch *stopLatch) {
	err := c.send(ble.EncodeStopBelt())
	if err != nil {
		c.log.Warn("belt.stop_not_sent", "err", err)
	}
	latch.active = 0
	latch.resend = err != nil || c.last.IsStarting() || c.startPending()
}

// openLatch returns the stop that still holds, or nil. Callers hold mu.
func (c *controller) openLatch() *stopLatch {
	if c.latch != nil && !time.Now().Before(c.latch.until) {
		c.log.Warn("belt.stop_expired", "belt_state", c.last.String())
		c.latch = nil
	}
	return c.latch
}

// endLatch ends the stop that holds, if any, and answers its waiting requests
// with err. Callers hold mu.
func (c *controller) endLatch(err error) {
	if c.latch == nil {
		return
	}
	c.latch.err = err
	close(c.latch.done)
	c.latch = nil
}

// startPending reports whether a start frame may still turn into a ramp.
// Callers hold mu.
func (c *controller) startPending() bool {
	return !c.startSentAt.IsZero() && time.Since(c.startSentAt) < startSettle
}

// onConnect notes a new connection: a stop frame queued on the old one may never
// have been written.
func (c *controller) onConnect() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.last = ble.BeltUnknown
	if latch := c.openLatch(); latch != nil {
		latch.resend = true
	}
}

// onFrame checks a fresh status frame against the stop that holds: a standing or
// stopping belt ends it, an ACTIVE one may get the stop frame again. Nothing is
// ever sent on any other state. Runs on the BLE notification thread, must not
// block.
func (c *controller) onFrame(state ble.BeltState) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.last = state
	if state == ble.BeltActive || state.IsStarting() {
		c.startSentAt = time.Time{}
	}
	latch := c.openLatch()
	if latch == nil {
		return
	}
	switch {
	case state.IsStarting():
		latch.resend = true
	case state == ble.BeltActive:
		latch.active++
		if latch.resend || latch.active >= stopResendAfter {
			c.log.Warn("belt.stop_resend")
			c.sendStop(latch)
		}
	case isHalted(state) && !c.startPending():
		c.endLatch(nil)
	}
}

// isHalted reports whether the belt stands or is coming to a stand.
func isHalted(s ble.BeltState) bool {
	return s == ble.BeltStopping || s == ble.BeltStopped || s == ble.BeltStandby
}

// SetSpeed sets the speed of a running belt; during the ramp it waits for ACTIVE
// first. It never starts the belt: on any other state, and while a stop holds, it
// sends nothing and returns api.ErrNotRunning.
func (c *controller) SetSpeed(ctx context.Context, speedKmh float64) error {
	stopped, held := c.speedGate()
	state, connected := c.currentState()
	if !connected || state == ble.BeltUnknown {
		return api.ErrControllerUnavailable
	}
	if held || (state != ble.BeltActive && !state.IsStarting()) {
		return api.ErrNotRunning
	}
	return c.speedOnceActive(ctx, stopped, speedKmh)
}

// speedGate returns, in one step, the channel the next Stop closes and whether
// an earlier stop still holds.
func (c *controller) speedGate() (stopped <-chan struct{}, held bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.stopped, c.openLatch() != nil
}

// SetStartSpeed writes the PrefStartSpeed preference. The wire encoding is
// speed × 10 (single byte slot in the 10-byte pref frame, see docs/protocol.md §4.3).
func (c *controller) SetStartSpeed(_ context.Context, speedKmh float64) error {
	value := uint32(math.Round(speedKmh * 10))
	return c.send(ble.EncodeSetPref(ble.PrefStartSpeed, 0, value))
}

// startAtSpeed ensures the belt is running, waits for it to reach ACTIVE, then
// applies speedKmh. The wait is the crux: set-speed frames sent during STOPPED
// or the 3-2-1 ramp are dropped by the device. A Stop at any point in between
// ends it with api.ErrStopped.
func (c *controller) startAtSpeed(ctx context.Context, speedKmh float64) error {
	stopped := c.stopSignal()
	if err := c.ensureRunning(ctx, stopped); err != nil {
		return err
	}
	return c.speedOnceActive(ctx, stopped, speedKmh)
}

// speedOnceActive waits for ACTIVE, then sends speedKmh.
func (c *controller) speedOnceActive(ctx context.Context, stopped <-chan struct{}, speedKmh float64) error {
	if err := c.waitForActive(ctx, stopped); err != nil {
		return err
	}
	frame, err := ble.EncodeSetSpeed(speedKmh)
	if err != nil {
		return fmt.Errorf("encode speed: %w", err)
	}
	return c.sendUnlessStopped(ctx, stopped, frame)
}

// ensureRunning switches to manual mode and starts the belt unless it is
// already ACTIVE or mid-ramp. Re-sending the start frame to a running P1 halts
// it (docs/protocol.md §8, POST /start), so the state check is load-bearing, not an
// optimization. For the same reason it sends nothing and returns
// api.ErrControllerUnavailable while the state is not known: no link, or no
// frame of this connection yet. Unless refused or cancelled, it ends a stop that still holds.
func (c *controller) ensureRunning(ctx context.Context, stopped <-chan struct{}) error {
	state, connected := c.currentState()
	if !connected || state == ble.BeltUnknown {
		return api.ErrControllerUnavailable
	}
	if state == ble.BeltActive || state.IsStarting() {
		return c.unlessStopped(ctx, stopped, func() error {
			c.endLatch(api.ErrStarted)
			return nil
		})
	}
	modeFrame, err := ble.EncodeSetMode(ble.ModeManual)
	if err != nil {
		return fmt.Errorf("encode mode: %w", err)
	}
	if err := c.sendUnlessStopped(ctx, stopped, modeFrame); err != nil {
		return err
	}
	return c.unlessStopped(ctx, stopped, func() error {
		if err := c.send(ble.EncodeStartBelt()); err != nil {
			return err
		}
		c.startSentAt = time.Now()
		c.endLatch(api.ErrStarted)
		return nil
	})
}

// waitForActive blocks until the belt reports ACTIVE, a Stop arrives, ctx is
// cancelled, or the timeout elapses. Returns nil once active; an error otherwise
// (the caller then skips the set-speed it would have been ignored anyway).
func (c *controller) waitForActive(ctx context.Context, stopped <-chan struct{}) error {
	if state, connected := c.currentState(); connected && state == ble.BeltActive {
		return nil
	}
	ticker := time.NewTicker(c.activePoll)
	defer ticker.Stop()
	deadline := time.NewTimer(c.activeTimeout)
	defer deadline.Stop()
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-stopped:
			return api.ErrStopped
		case <-deadline.C:
			return fmt.Errorf("ble: belt did not reach active within %s", c.activeTimeout)
		case <-ticker.C:
			if state, connected := c.currentState(); connected && state == ble.BeltActive {
				return nil
			}
		}
	}
}

// currentState reads the most recent belt state and link connectivity.
func (c *controller) currentState() (ble.BeltState, bool) {
	frame, _, connected := c.status.LastFrame()
	return frame.State, connected
}

// stopSignal returns the channel the next Stop closes. A command takes it once,
// on arrival.
func (c *controller) stopSignal() <-chan struct{} {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.stopped
}

// sendUnlessStopped queues one frame of a start or speed command under the
// conditions of unlessStopped.
func (c *controller) sendUnlessStopped(ctx context.Context, stopped <-chan struct{}, frame []byte) error {
	return c.unlessStopped(ctx, stopped, func() error { return c.send(frame) })
}

// unlessStopped runs fn under mu, or returns api.ErrStopped when a Stop came
// after the command that took stopped, or ctx's error when its client has gone:
// a client gives up a start to stop the belt.
func (c *controller) unlessStopped(ctx context.Context, stopped <-chan struct{}, fn func() error) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	select {
	case <-stopped:
		return api.ErrStopped
	default:
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	return fn()
}

// send translates the BLE-level disconnect into the api-level
// ErrControllerUnavailable so handlers return the documented 503.
func (c *controller) send(frame []byte) error {
	err := c.link.Send(frame)
	if err == nil {
		return nil
	}
	if errors.Is(err, ble.ErrLinkDisconnected) {
		return api.ErrControllerUnavailable
	}
	return err
}
