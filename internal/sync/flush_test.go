package sync

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"slices"
	"sync"
	"testing"
	"time"

	"github.com/jkrumm/walkingpad-mac/internal/ble"
	"github.com/jkrumm/walkingpad-mac/internal/session"
)

// noUploads satisfies flusher for the live tests that have no upload worker.
type noUploads struct{}

func (noUploads) SyncNow(context.Context) (int, int, error) { return 0, 0, nil }

// flushArgo logs the session uploads and live states it receives, in order.
// Each upload is answered by onUpload.
type flushArgo struct {
	mu       sync.Mutex
	events   []string
	onUpload func(r *http.Request) int
}

func (a *flushArgo) handle(w http.ResponseWriter, r *http.Request) {
	var body struct {
		State string `json:"state"`
	}
	_ = json.NewDecoder(r.Body).Decode(&body)

	status, event := http.StatusOK, body.State
	if r.URL.Path == "/walking-pad/sessions" {
		a.mu.Lock()
		onUpload := a.onUpload
		a.mu.Unlock()
		if onUpload != nil {
			status = onUpload(r)
		}
		event = "upload " + http.StatusText(status)
	}
	a.mu.Lock()
	a.events = append(a.events, event)
	a.mu.Unlock()
	w.WriteHeader(status)
}

func (a *flushArgo) answer(onUpload func(r *http.Request) int) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.onUpload = onUpload
}

func (a *flushArgo) log() []string {
	a.mu.Lock()
	defer a.mu.Unlock()
	return slices.Clone(a.events)
}

// walkThenClose wires both workers to a fake argo, walks a session that the
// live worker has pushed once, and closes it.
func walkThenClose(t *testing.T, argo *flushArgo, flushTimeout time.Duration) (*LiveWorker, *Worker) {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(argo.handle))
	t.Cleanup(srv.Close)

	st := openRealStore(t)
	mgr := session.NewManager(session.Config{GapMinutes: 15, ResumeWithinSeconds: 60, WeightKg: 80}, st, newDiscardLogger())
	uploads := NewWorker(Config{BaseURL: srv.URL, Token: "test-token"}, st, newDiscardLogger())
	live := NewLiveWorker(LiveConfig{BaseURL: srv.URL, Token: "test-token", FlushTimeout: flushTimeout}, mgr, uploads, newDiscardLogger())

	ctx := context.Background()
	now := time.Now().UTC()
	if err := mgr.Ingest(ctx, ble.Status{State: ble.BeltActive, SpeedKmh: 3}, now); err != nil {
		t.Fatalf("Ingest: %v", err)
	}
	live.tick(ctx)
	if err := mgr.ForceClose(ctx, now.Add(time.Minute)); err != nil {
		t.Fatalf("ForceClose: %v", err)
	}
	return live, uploads
}

func assertEvents(t *testing.T, argo *flushArgo, want ...string) {
	t.Helper()
	if got := argo.log(); !slices.Equal(got, want) {
		t.Errorf("argo received %q, want %q", got, want)
	}
}

func TestLive_Close_UploadsSessionBeforeEnded(t *testing.T) {
	argo := &flushArgo{}
	live, _ := walkThenClose(t, argo, time.Second)

	live.tick(context.Background())

	assertEvents(t, argo, "active", "upload OK", "ended")
}

func TestLive_Close_RefusedUploadStillEndsAndRetriesOnce(t *testing.T) {
	argo := &flushArgo{}
	argo.answer(func(*http.Request) int { return http.StatusInternalServerError })
	live, uploads := walkThenClose(t, argo, time.Second)
	ctx := context.Background()

	live.tick(ctx)
	argo.answer(nil)
	// Two ticks of the upload worker: only the first finds the session pending.
	uploads.flushOnce(ctx)
	uploads.flushOnce(ctx)

	assertEvents(t, argo, "active", "upload Internal Server Error", "ended", "upload OK")
}

// holdFirstUpload makes argo sit on the first upload until release is called.
func holdFirstUpload(argo *flushArgo) (arrived chan struct{}, release func()) {
	arrived = make(chan struct{})
	held := make(chan struct{})
	var first sync.Once
	argo.answer(func(*http.Request) int {
		wait := false
		first.Do(func() { wait = true })
		if wait {
			close(arrived)
			<-held
		}
		return http.StatusOK
	})
	return arrived, sync.OnceFunc(func() { close(held) })
}

// The upload worker is mid-flush when the session closes: the live worker waits
// for its turn no longer than the timeout, and nothing is sent twice.
func TestLive_Close_RunningFlushIsNotRepeatedAndCannotHoldEnded(t *testing.T) {
	argo := &flushArgo{}
	live, uploads := walkThenClose(t, argo, 50*time.Millisecond)
	arrived, release := holdFirstUpload(argo)
	defer release()
	ctx := context.Background()

	done := make(chan struct{})
	go func() {
		defer close(done)
		uploads.flushOnce(ctx)
	}()
	<-arrived

	live.tick(ctx)
	assertEvents(t, argo, "active", "ended")

	release()
	<-done
	uploads.flushOnce(ctx)
	assertEvents(t, argo, "active", "ended", "upload OK")
}

// Argo never answers the upload: the timeout cuts it and `ended` goes out.
func TestLive_Close_HangingUploadCannotHoldEnded(t *testing.T) {
	argo := &flushArgo{}
	live, _ := walkThenClose(t, argo, 50*time.Millisecond)
	_, release := holdFirstUpload(argo)
	defer release()

	live.tick(context.Background())

	assertEvents(t, argo, "active", "ended")
}
