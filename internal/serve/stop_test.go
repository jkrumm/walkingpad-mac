package serve

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/jkrumm/walkingpad-mac/internal/api"
	"github.com/jkrumm/walkingpad-mac/internal/ble"
)

// stopRig is the real controller and statusProvider over a fake link, wired as
// serve.Run wires them. Its tests run in a synctest bubble, so time.Now, timers
// and sleeps use a fake clock.
type stopRig struct {
	t      *testing.T
	link   *fakeSender
	status *statusProvider
	c      *controller
}

func newStopRig(t *testing.T) *stopRig {
	r := &stopRig{t: t, link: &fakeSender{}, status: newStatusProvider("test pad")}
	r.c = newTestController(r.link, r.status)
	r.c.activePoll, r.c.activeTimeout = defaultActivePoll, defaultActiveTimeout
	r.connect()
	return r
}

func (r *stopRig) setLinkErr(err error) {
	r.link.mu.Lock()
	defer r.link.mu.Unlock()
	r.link.err = err
}

func (r *stopRig) connect() {
	r.setLinkErr(nil)
	r.status.markConnected("a")
	r.c.onConnect()
}

func (r *stopRig) disconnect() {
	r.setLinkErr(ble.ErrLinkDisconnected)
	r.status.markDisconnected()
}

// frames delivers status frames at the pad's 1 Hz.
func (r *stopRig) frames(states ...ble.BeltState) {
	for _, s := range states {
		time.Sleep(time.Second)
		r.status.observe(ble.Status{State: s}, time.Now())
		r.c.onFrame(s)
		synctest.Wait()
	}
}

// async runs a command and returns once it has finished or waits.
func (r *stopRig) async(fn func() error) <-chan error {
	done := make(chan error, 1)
	go func() { done <- fn() }()
	synctest.Wait()
	return done
}

func (r *stopRig) stop() <-chan error {
	return r.async(func() error { return r.c.Stop(r.t.Context()) })
}

// wantStops counts the stop frames sent and fails on any other frame.
func (r *stopRig) wantStops(n int, when string) {
	r.t.Helper()
	got := r.link.snapshot()
	for _, f := range got {
		if !equalFrame(f, ble.EncodeStopBelt()) {
			r.t.Fatalf("%s: sent %x, want only stop frames", when, f)
		}
	}
	if len(got) != n {
		r.t.Fatalf("%s: %d stop frames, want %d", when, len(got), n)
	}
}

func (r *stopRig) wantPending(done <-chan error, when string) {
	r.t.Helper()
	select {
	case err := <-done:
		r.t.Fatalf("%s: answered %v, want it to wait", when, err)
	default:
	}
}

func (r *stopRig) wantDone(done <-chan error, want error, when string) {
	r.t.Helper()
	select {
	case err := <-done:
		if !errors.Is(err, want) {
			r.t.Fatalf("%s: got %v, want %v", when, err, want)
		}
	default:
		r.t.Fatalf("%s: no answer, want %v", when, want)
	}
}

func stopTest(t *testing.T, fn func(r *stopRig)) {
	t.Helper()
	synctest.Test(t, func(t *testing.T) { fn(newStopRig(t)) })
}

// A stop answers only once a frame shows the belt stopping or standing.
func TestStop_AnswersOnceTheBeltObeys(t *testing.T) {
	for _, state := range []ble.BeltState{ble.BeltStopping, ble.BeltStopped, ble.BeltStandby} {
		t.Run(state.String(), func(t *testing.T) {
			stopTest(t, func(r *stopRig) {
				r.frames(ble.BeltActive)
				done := r.stop()
				r.wantStops(1, "at once")
				r.frames(ble.BeltActive)
				r.wantPending(done, "belt still active")
				r.frames(state)
				r.wantDone(done, nil, "belt obeyed")
				r.frames(ble.BeltActive, ble.BeltActive, ble.BeltActive)
				r.wantStops(1, "a later walk")
			})
		})
	}
}

func TestStop_WhileDisconnected_SentAfterReconnect(t *testing.T) {
	stopTest(t, func(r *stopRig) {
		r.frames(ble.BeltActive)
		r.disconnect()
		done := r.stop()
		r.wantStops(0, "no link")
		r.wantPending(done, "no link")
		time.Sleep(3 * time.Second)
		r.connect()
		r.wantStops(0, "connected, belt unknown")
		r.frames(ble.BeltActive)
		r.wantStops(1, "first ACTIVE frame of the new connection")
		r.frames(ble.BeltStopping)
		r.wantDone(done, nil, "belt obeyed")
	})
}

// A frame queued on a link that then ends is dropped by the BLE client.
func TestStop_QueuedOnADyingLink_SentAgainAfterReconnect(t *testing.T) {
	stopTest(t, func(r *stopRig) {
		r.frames(ble.BeltActive)
		done := r.stop()
		r.wantStops(1, "queued")
		r.disconnect()
		time.Sleep(5 * time.Second)
		r.connect()
		r.frames(ble.BeltActive)
		r.wantStops(2, "after the reconnect")
		r.frames(ble.BeltStopped)
		r.wantDone(done, nil, "belt obeyed")
	})
}

func TestStop_DuringRamp_SentAgainOnActive(t *testing.T) {
	stopTest(t, func(r *stopRig) {
		r.frames(ble.BeltStarting3)
		done := r.stop()
		r.frames(ble.BeltStarting2, ble.BeltStarting1)
		r.wantStops(1, "in the ramp")
		r.frames(ble.BeltActive)
		r.wantStops(2, "first ACTIVE frame after the ramp")
		r.frames(ble.BeltStopping)
		r.wantDone(done, nil, "belt obeyed")
	})
}

// Right after a start the pad still reports STOPPED although the start frame is
// on its way: that frame must not confirm a stop.
func TestStop_BetweenStartAndRamp_NotConfirmedByTheOldState(t *testing.T) {
	stopTest(t, func(r *stopRig) {
		r.frames(ble.BeltStopped)
		if err := r.c.Start(context.Background(), 0); err != nil {
			t.Fatal(err)
		}
		done := r.stop()
		r.frames(ble.BeltStopped)
		r.wantPending(done, "ramp not seen yet")
		r.frames(ble.BeltStarting3, ble.BeltStarting2, ble.BeltStarting1, ble.BeltActive)
		mode, _ := ble.EncodeSetMode(ble.ModeManual)
		want := [][]byte{mode, ble.EncodeStartBelt(), ble.EncodeStopBelt(), ble.EncodeStopBelt()}
		if got := r.link.snapshot(); !slices.EqualFunc(got, want, equalFrame) {
			t.Fatalf("frames = %x, want %x", got, want)
		}
		r.frames(ble.BeltStopping)
		r.wantDone(done, nil, "belt obeyed")
	})
}

// A start the pad ignored must not keep the stop waiting to its timeout.
func TestStop_StartThatNeverTook_Confirms(t *testing.T) {
	stopTest(t, func(r *stopRig) {
		r.frames(ble.BeltStopped)
		if err := r.c.Start(context.Background(), 0); err != nil {
			t.Fatal(err)
		}
		done := r.stop()
		for range int(startSettle / time.Second) {
			r.frames(ble.BeltStopped)
		}
		r.wantDone(done, nil, "start settled")
	})
}

// An ignored stop is sent on every second ACTIVE frame, answered with a timeout
// after 15 s, and given up after 30 s.
func TestStop_NeverObeyed_TimesOutThenExpires(t *testing.T) {
	stopTest(t, func(r *stopRig) {
		r.frames(ble.BeltActive)
		done := r.stop()
		r.frames(ble.BeltActive)
		r.wantStops(1, "one ACTIVE frame")
		r.frames(ble.BeltActive)
		r.wantStops(2, "two ACTIVE frames")
		time.Sleep(stopConfirmTimeout - 2*time.Second - time.Millisecond)
		synctest.Wait()
		r.wantPending(done, "just before 15 s")
		time.Sleep(time.Millisecond)
		synctest.Wait()
		r.wantDone(done, api.ErrStopUnconfirmed, "15 s")

		r.frames(ble.BeltActive, ble.BeltActive)
		r.wantStops(3, "after the 504")
		time.Sleep(stopLatchFor - stopConfirmTimeout)
		r.frames(ble.BeltActive, ble.BeltActive, ble.BeltActive)
		r.wantStops(3, "after 30 s")
	})
}

func TestStop_NeverSentOnUnknownState(t *testing.T) {
	stopTest(t, func(r *stopRig) {
		done := r.stop()
		r.wantStops(1, "the request itself")
		r.connect()
		r.frames(ble.BeltState(1), ble.BeltState(1), ble.BeltState(1))
		r.wantStops(1, "unknown states")
		r.wantPending(done, "unknown states")
		r.frames(ble.BeltStopped)
		r.wantDone(done, nil, "belt stands")
	})
}

// A client that hangs up does not take its stop back.
func TestStop_CancelledRequestKeepsTheLatch(t *testing.T) {
	stopTest(t, func(r *stopRig) {
		r.frames(ble.BeltActive)
		ctx, cancel := context.WithCancel(context.Background())
		done := r.async(func() error { return r.c.Stop(ctx) })
		cancel()
		synctest.Wait()
		r.wantDone(done, context.Canceled, "request gone")
		r.frames(ble.BeltActive, ble.BeltActive)
		r.wantStops(2, "belt still active")
	})
}

func TestStop_SecondStop_BothAnswered(t *testing.T) {
	stopTest(t, func(r *stopRig) {
		r.frames(ble.BeltActive)
		first, second := r.stop(), r.stop()
		r.wantStops(2, "one frame each")
		r.frames(ble.BeltStopping)
		r.wantDone(first, nil, "first")
		r.wantDone(second, nil, "second")
	})
}

func TestStart_EndsAStopThatHolds(t *testing.T) {
	stopTest(t, func(r *stopRig) {
		r.frames(ble.BeltActive)
		done := r.stop()
		if err := r.c.Start(context.Background(), 0); err != nil {
			t.Fatal(err)
		}
		synctest.Wait()
		r.wantDone(done, api.ErrStarted, "replaced by a start")
		r.frames(ble.BeltActive, ble.BeltActive, ble.BeltActive)
		r.wantStops(1, "after the start")
	})
}

// A start that is refused sends nothing, so the stop stays in force.
func TestStart_RefusedKeepsTheStop(t *testing.T) {
	stopTest(t, func(r *stopRig) {
		r.frames(ble.BeltActive)
		r.disconnect()
		done := r.stop()
		if err := r.c.Start(context.Background(), 3); !errors.Is(err, api.ErrControllerUnavailable) {
			t.Fatalf("start without a link: %v", err)
		}
		r.connect()
		r.frames(ble.BeltActive)
		r.wantStops(1, "after the reconnect")
		r.wantPending(done, "belt still active")
	})
}

// A start whose client has gone is nobody's wish any more: it must not move the
// belt under the person who just pressed Stop.
func TestStart_CancelledKeepsTheStop(t *testing.T) {
	for _, state := range []ble.BeltState{ble.BeltStopped, ble.BeltActive, ble.BeltStarting2} {
		for _, speed := range []float64{0, 3.5} {
			t.Run(fmt.Sprintf("%s speed %g", state, speed), func(t *testing.T) {
				stopTest(t, func(r *stopRig) {
					r.frames(state)
					stop := r.stop()
					ctx, cancel := context.WithCancel(context.Background())
					cancel()
					start := r.async(func() error { return r.c.Start(ctx, speed) })
					r.wantDone(start, context.Canceled, "start")
					r.wantStops(1, "after the start")
					r.wantPending(stop, "after the start")
					if !r.c.startSentAt.IsZero() {
						t.Error("startSentAt is set, no start frame was sent")
					}
					r.frames(ble.BeltActive, ble.BeltActive)
					r.wantStops(2, "belt active")
					r.frames(ble.BeltStopping)
					r.wantDone(stop, nil, "belt obeyed")
				})
			})
		}
	}
}

func TestStart_CancelledAfterTheModeFrame_SendsNoStart(t *testing.T) {
	for _, speed := range []float64{0, 3.5} {
		t.Run(fmt.Sprintf("speed %g", speed), func(t *testing.T) {
			stopTest(t, func(r *stopRig) {
				r.frames(ble.BeltStopped)
				stop := r.stop()
				ctx, cancel := context.WithCancel(context.Background())
				defer cancel()
				r.link.onSend = cancel
				start := r.async(func() error { return r.c.Start(ctx, speed) })
				r.wantDone(start, context.Canceled, "start")
				r.wantPending(stop, "after the start")
				mode, _ := ble.EncodeSetMode(ble.ModeManual)
				want := [][]byte{ble.EncodeStopBelt(), mode}
				if got := r.link.snapshot(); !slices.EqualFunc(got, want, equalFrame) {
					t.Fatalf("frames = %x, want %x", got, want)
				}
			})
		})
	}
}

func TestSetSpeed_CancelledSendsNothing(t *testing.T) {
	stopTest(t, func(r *stopRig) {
		r.frames(ble.BeltActive)
		ctx, cancel := context.WithCancel(context.Background())
		cancel()
		done := r.async(func() error { return r.c.SetSpeed(ctx, 3) })
		r.wantDone(done, context.Canceled, "speed")
		r.wantStops(0, "speed")
	})
}

// hookedStatus runs onRead when the HTTP handler reads the belt state, which it
// does after it has read the body and before it calls the controller.
type hookedStatus struct {
	*statusProvider
	onRead func()
}

func (h hookedStatus) LastFrame() (ble.Status, time.Time, bool) {
	h.onRead()
	return h.statusProvider.LastFrame()
}

// The same through a real connection the client closes: net/http must turn that
// into the cancelled ctx the controller looks at. Real clock, no bubble.
func TestStart_ClientClosesTheConnection(t *testing.T) {
	for _, body := range []string{"", `{"speed_kmh":3.5}`} {
		t.Run("body "+body, func(t *testing.T) {
			link, status := &fakeSender{}, newStatusProvider("test pad")
			c := newTestController(link, status)
			status.markConnected("a")
			c.onConnect()
			status.observe(ble.Status{State: ble.BeltActive}, time.Now())
			c.onFrame(ble.BeltActive)
			c.latchStop()

			clientCtx, closeClient := context.WithCancel(t.Context())
			defer closeClient()
			var serverCtx context.Context
			var logs bytes.Buffer
			h := api.New(api.Config{Addr: "127.0.0.1:0", Version: "test"}, api.Deps{
				Controller: c,
				Status: hookedStatus{status, func() {
					closeClient()
					select {
					case <-serverCtx.Done():
					case <-time.After(5 * time.Second):
						t.Error("the server did not notice the closed client")
					}
				}},
				Logger: slog.New(slog.NewTextHandler(&logs, nil)),
			}).Handler()
			handled := make(chan struct{})
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
				defer close(handled)
				serverCtx = req.Context()
				h.ServeHTTP(w, req)
			}))
			defer srv.Close()

			req, err := http.NewRequestWithContext(clientCtx, http.MethodPost, srv.URL+"/start", strings.NewReader(body))
			if err != nil {
				t.Fatal(err)
			}
			resp, err := http.DefaultClient.Do(req)
			if err == nil {
				_ = resp.Body.Close()
			}
			if !errors.Is(err, context.Canceled) {
				t.Fatalf("client: got %v, want context.Canceled", err)
			}
			<-handled

			c.onFrame(ble.BeltActive)
			c.onFrame(ble.BeltActive)
			want := [][]byte{ble.EncodeStopBelt(), ble.EncodeStopBelt()}
			if got := link.snapshot(); !slices.EqualFunc(got, want, equalFrame) {
				t.Errorf("frames = %x, want %x", got, want)
			}
			if s := logs.String(); !strings.Contains(s, "status=504") || strings.Contains(s, "level=ERROR") {
				t.Errorf("log = %q, want status=504 and no error line", s)
			}
		})
	}
}

func TestSetSpeed_NeverStartsTheBelt(t *testing.T) {
	for _, state := range []ble.BeltState{ble.BeltStopped, ble.BeltStopping, ble.BeltStandby, ble.BeltState(1)} {
		t.Run(state.String(), func(t *testing.T) {
			stopTest(t, func(r *stopRig) {
				r.frames(state)
				done := r.async(func() error { return r.c.SetSpeed(context.Background(), 3) })
				r.wantDone(done, api.ErrNotRunning, "speed")
				r.wantStops(0, "speed")
			})
		})
	}
}

func TestSetSpeed_RefusedWhileAStopHolds(t *testing.T) {
	stopTest(t, func(r *stopRig) {
		r.frames(ble.BeltActive)
		r.stop()
		done := r.async(func() error { return r.c.SetSpeed(context.Background(), 3) })
		r.wantDone(done, api.ErrNotRunning, "stop holds")
		r.wantStops(1, "stop holds")
		time.Sleep(stopLatchFor)
		if err := r.c.SetSpeed(context.Background(), 3); err != nil {
			t.Errorf("after the stop expired: %v", err)
		}
	})
}
