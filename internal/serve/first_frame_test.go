package serve

import (
	"bytes"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/jkrumm/walkingpad-mac/internal/api"
	"github.com/jkrumm/walkingpad-mac/internal/ble"
	"github.com/jkrumm/walkingpad-mac/internal/session"
	"github.com/jkrumm/walkingpad-mac/internal/store"
)

// commandRig is the HTTP API over the real controller and statusProvider; only
// the BLE link is fake.
type commandRig struct {
	link   *fakeSender
	status *statusProvider
	url    string
}

func newCommandRig(t *testing.T) *commandRig {
	t.Helper()
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	st, err := store.Open(filepath.Join(t.TempDir(), "serve.sqlite"))
	if err != nil {
		t.Fatalf("store: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })

	r := &commandRig{link: &fakeSender{}, status: newStatusProvider("test pad")}
	srv := httptest.NewServer(api.New(api.Config{Addr: "127.0.0.1:0", Version: "test"}, api.Deps{
		Store:      st,
		Manager:    session.NewManager(session.Config{GapMinutes: 1, ResumeWithinSeconds: 10, WeightKg: 80}, st, log),
		Controller: newTestController(r.link, r.status),
		Status:     r.status,
		Syncer:     api.NopSyncer{},
		Logger:     log,
	}).Handler())
	t.Cleanup(srv.Close)
	r.url = srv.URL
	return r
}

func (r *commandRig) do(t *testing.T, method, path, body string) (int, string) {
	t.Helper()
	req, err := http.NewRequestWithContext(t.Context(), method, r.url+path, strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = res.Body.Close() }()
	out, err := io.ReadAll(res.Body)
	if err != nil {
		t.Fatal(err)
	}
	return res.StatusCode, string(bytes.TrimSpace(out))
}

// Between a connect and the first status frame the belt may be running, and a
// start frame would halt it: start and speed are refused and send nothing, a
// stop still goes out, and the first frame ends the refusal.
func TestCommands_BeforeFirstFrame(t *testing.T) {
	mode, _ := ble.EncodeSetMode(ble.ModeManual)
	speed, _ := ble.EncodeSetSpeed(3.5)

	connections := []struct {
		name  string
		setup func(*statusProvider)
	}{
		{"first connection", func(*statusProvider) {}},
		{"reconnect, last frame active", func(sp *statusProvider) {
			sp.markConnected("a")
			sp.observe(ble.Status{State: ble.BeltActive, SpeedKmh: 4.5}, time.Now())
			sp.markDisconnected()
		}},
		{"reconnect, last frame stopped", func(sp *statusProvider) {
			sp.markConnected("a")
			sp.observe(ble.Status{State: ble.BeltStopped}, time.Now())
			sp.markDisconnected()
		}},
	}
	commands := []struct {
		name, path, body string
		first            ble.BeltState // the connection's first frame
		want             [][]byte      // frames sent after it
	}{
		{"speed, belt active", "/speed", `{"speed_kmh":3.5}`, ble.BeltActive, [][]byte{speed}},
		{"start with speed, belt active", "/start", `{"speed_kmh":3.5}`, ble.BeltActive, [][]byte{speed}},
		{"start, belt active", "/start", "", ble.BeltActive, nil},
		{"start, belt stopped", "/start", "", ble.BeltStopped, [][]byte{mode, ble.EncodeStartBelt()}},
	}
	for _, conn := range connections {
		for _, cmd := range commands {
			t.Run(conn.name+"/"+cmd.name, func(t *testing.T) {
				r := newCommandRig(t)
				conn.setup(r.status)
				r.status.markConnected("a")

				if code, body := r.do(t, "GET", "/status", ""); code != 200 || !strings.Contains(body, `"belt_state":"unknown"`) {
					t.Errorf("status before the first frame = %d %s, want belt_state unknown", code, body)
				}
				if code, body := r.do(t, "POST", cmd.path, cmd.body); code != http.StatusServiceUnavailable {
					t.Errorf("before the first frame: %d %s, want 503", code, body)
				}
				if got := r.link.snapshot(); len(got) != 0 {
					t.Fatalf("frames before the first frame = %x, want none", got)
				}
				if code, body := r.do(t, "POST", "/stop", ""); code != 200 {
					t.Errorf("stop: %d %s, want 200", code, body)
				}

				r.status.observe(ble.Status{State: cmd.first}, time.Now())
				if code, body := r.do(t, "POST", cmd.path, cmd.body); code != 200 {
					t.Errorf("after the first frame: %d %s, want 200", code, body)
				}
				want := append([][]byte{ble.EncodeStopBelt()}, cmd.want...)
				if got := r.link.snapshot(); !slices.EqualFunc(got, want, equalFrame) {
					t.Errorf("frames = %x, want %x", got, want)
				}
			})
		}
	}
}

// A link that drops and returns during the ramp must not end the wait: the
// speed is sent once the new connection reports ACTIVE.
func TestController_WaitForActive_ThroughReconnect(t *testing.T) {
	s := &fakeSender{}
	sp := newStatusProvider("test pad")
	sp.markConnected("a")
	sp.observe(ble.Status{State: ble.BeltStarting3}, time.Now())
	c := newTestController(s, sp)
	c.activeTimeout = 5 * time.Second

	done := make(chan error, 1)
	stopped := c.stopSignal()
	go func() { done <- c.waitForActive(t.Context(), stopped) }()
	sp.markDisconnected()
	sp.markConnected("a")
	select {
	case err := <-done:
		t.Fatalf("wait ended before a frame of the new connection: %v", err)
	case <-time.After(20 * time.Millisecond):
	}
	sp.observe(ble.Status{State: ble.BeltActive}, time.Now())
	if err := <-done; err != nil {
		t.Errorf("wait after ACTIVE: %v", err)
	}
}
