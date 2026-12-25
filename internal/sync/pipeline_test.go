package sync

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jkrumm/walkingpad-mac/internal/store"
)

// TestPipeline_EmptyStoreLeavesArgoUntouched: a new, lost or restored local
// database holds fewer sessions than argo. A session missing locally is no
// delete: only a tombstone is. The worker must send argo nothing at all.
func TestPipeline_EmptyStoreLeavesArgoUntouched(t *testing.T) {
	st := &countingStore{Store: openRealStore(t)}
	argo := newFakeArgo(t, []string{"walk-1", "walk-2", "walk-3"})
	w := newRealWorker(t, st, argo)
	w.cfg.PollInterval = time.Millisecond

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- w.Run(ctx) }()

	// The third tombstone read means the startup flush and one tick are complete.
	ticked := waitFor(2*time.Second, func() bool { return st.tombstoneReads.Load() >= 3 })
	cancel()
	if err := <-done; err != nil {
		t.Fatalf("Run: %v", err)
	}
	if !ticked {
		t.Fatal("worker did not complete two flushes within 2s")
	}

	if got := argo.requestLog(); len(got) != 0 {
		t.Errorf("requests to argo = %v, want none", got)
	}
	if got := argo.uuids(); len(got) != 3 {
		t.Errorf("argo final state = %v, want all 3 sessions", got)
	}
}

// TestPipeline_DropShortAndTombstoneDeliveredToArgo: a session is uploaded,
// later dropped locally (short + window expired), and the resulting
// tombstone reaches argo. End-to-end through the real Store.
func TestPipeline_DropShortAndTombstoneDeliveredToArgo(t *testing.T) {
	st := openRealStore(t)
	ctx := context.Background()
	base := time.Date(2026, 5, 17, 12, 0, 0, 0, time.UTC)
	now := base.Add(2 * time.Hour)

	// Seed a short closed session and pretend it was synced to argo.
	id, err := st.OpenSession(ctx, "short-walk", base)
	if err != nil {
		t.Fatalf("OpenSession: %v", err)
	}
	if _, err := st.AppendSample(ctx, store.Sample{
		SessionID: id, Ts: base, BeltState: 2, SpeedKmh: 4.0,
	}); err != nil {
		t.Fatalf("AppendSample: %v", err)
	}
	if _, err := st.AppendSample(ctx, store.Sample{
		SessionID: id, Ts: base.Add(60 * time.Second), BeltState: 0,
	}); err != nil {
		t.Fatalf("AppendSample: %v", err)
	}
	if err := st.CloseSession(ctx, id, base.Add(60*time.Second),
		store.SessionTotals{DurationS: 60, DistanceM: 70}); err != nil {
		t.Fatalf("CloseSession: %v", err)
	}
	if err := st.MarkSynced(ctx, "short-walk", base.Add(70*time.Second)); err != nil {
		t.Fatalf("MarkSynced: %v", err)
	}

	argo := newFakeArgo(t, []string{"short-walk"})
	w := newRealWorker(t, st, argo)

	// Step 1: drop pass deletes locally + tombstone.
	dropped, err := st.DropShortStandaloneSessions(ctx, 5*time.Minute, 30*time.Minute, now)
	if err != nil {
		t.Fatalf("DropShortStandaloneSessions: %v", err)
	}
	if len(dropped) != 1 || dropped[0] != "short-walk" {
		t.Fatalf("dropped = %v, want [short-walk]", dropped)
	}

	// Step 2: sync drains the tombstone, argo is empty.
	if _, _, err := w.SyncNow(ctx); err != nil {
		t.Fatalf("SyncNow: %v", err)
	}
	if got := argo.uuids(); len(got) != 0 {
		t.Errorf("argo final state = %v, want []", got)
	}
}

// --- helpers ----------------------------------------------------------------

func openRealStore(t *testing.T) *store.Store {
	t.Helper()
	path := filepath.Join(t.TempDir(), "pipeline.sqlite")
	s, err := store.Open(path)
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	t.Cleanup(func() { _ = s.Close() })
	return s
}

// countingStore counts tombstone reads, the last step of every flush, so a test
// can wait for whole flushes of the running worker.
type countingStore struct {
	*store.Store
	tombstoneReads atomic.Int32
}

func (c *countingStore) UnsyncedTombstones(ctx context.Context, limit int) ([]store.Tombstone, error) {
	c.tombstoneReads.Add(1)
	return c.Store.UnsyncedTombstones(ctx, limit)
}

func newRealWorker(t *testing.T, st storeAPI, argo *fakeArgo) *Worker {
	t.Helper()
	w := &Worker{
		cfg: Config{
			BaseURL:    argo.srv.URL,
			Token:      "test-token",
			BatchSize:  25,
			HTTPClient: argo.srv.Client(),
			UserAgent:  "walkingpad-pipeline-test",
		},
		st:   st,
		turn: make(chan struct{}, 1),
	}
	w.cfg.withDefaults()
	w.log = newDiscardLogger()
	return w
}

// fakeArgo holds a set of sessions, serves the idempotent DELETE and logs every
// request it receives.
type fakeArgo struct {
	mu       sync.Mutex
	srv      *httptest.Server
	set      map[string]struct{}
	requests []string
}

func newFakeArgo(t *testing.T, seed []string) *fakeArgo {
	t.Helper()
	a := &fakeArgo{set: map[string]struct{}{}}
	for _, u := range seed {
		a.set[u] = struct{}{}
	}
	a.srv = httptest.NewServer(http.HandlerFunc(a.handle))
	t.Cleanup(a.srv.Close)
	return a
}

func (a *fakeArgo) handle(w http.ResponseWriter, r *http.Request) {
	a.mu.Lock()
	a.requests = append(a.requests, r.Method+" "+r.URL.Path)
	a.mu.Unlock()

	switch {
	case r.Method == http.MethodDelete && len(r.URL.Path) > len("/walking-pad/sessions/"):
		a.handleDelete(w, r)
	default:
		http.NotFound(w, r)
	}
}

func (a *fakeArgo) handleDelete(w http.ResponseWriter, r *http.Request) {
	uuid := r.URL.Path[len("/walking-pad/sessions/"):]
	a.mu.Lock()
	_, existed := a.set[uuid]
	delete(a.set, uuid)
	a.mu.Unlock()
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{"uuid": uuid, "deleted": existed})
}

func (a *fakeArgo) requestLog() []string {
	a.mu.Lock()
	defer a.mu.Unlock()
	return append([]string(nil), a.requests...)
}

func (a *fakeArgo) uuids() []string {
	a.mu.Lock()
	defer a.mu.Unlock()
	out := make([]string, 0, len(a.set))
	for u := range a.set {
		out = append(out, u)
	}
	return out
}
