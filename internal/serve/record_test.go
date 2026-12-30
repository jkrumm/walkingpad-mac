package serve

import (
	"context"
	"io"
	"log/slog"
	"path/filepath"
	"testing"
	"time"

	"github.com/jkrumm/walkingpad-mac/internal/ble"
	"github.com/jkrumm/walkingpad-mac/internal/session"
	"github.com/jkrumm/walkingpad-mac/internal/store"
)

func TestRecordingErrorStaysUntilAGoodWrite(t *testing.T) {
	ctx := context.Background()
	st, err := store.Open(filepath.Join(t.TempDir(), "db.sqlite"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	mgr := session.NewManager(session.Config{GapMinutes: 1, ResumeWithinSeconds: 60, WeightKg: 80},
		st, slog.New(slog.NewTextHandler(io.Discard, nil)))
	status := newStatusProvider("test pad")

	base := time.Date(2026, 5, 17, 13, 0, 0, 0, time.UTC)
	ingest := func(state ble.BeltState, at time.Duration) error {
		return status.record(mgr, func() error {
			return mgr.Ingest(ctx, ble.Status{State: state}, base.Add(at))
		})
	}
	refuseWrites := func(on string) {
		t.Helper()
		if _, err := st.DB().ExecContext(ctx, "PRAGMA query_only = "+on); err != nil {
			t.Fatalf("query_only %s: %v", on, err)
		}
	}
	expect := func(want string) {
		t.Helper()
		if got := status.RecordingError(); got != want {
			t.Fatalf("recording error = %q, want %q", got, want)
		}
	}
	const refused = "the database refuses writes"

	refuseWrites("ON")
	if err := ingest(ble.BeltActive, 0); err == nil {
		t.Fatal("ingest succeeded on a store that refuses writes")
	}
	expect(refused)
	// No session is open, so an idle frame stores nothing and proves nothing.
	if err := ingest(ble.BeltStopped, time.Second); err != nil {
		t.Fatalf("idle frame: %v", err)
	}
	expect(refused)

	refuseWrites("OFF")
	if err := ingest(ble.BeltActive, 2*time.Second); err != nil {
		t.Fatalf("good write: %v", err)
	}
	expect("")

	refuseWrites("ON")
	tick := func() error { return mgr.Tick(ctx, base.Add(5*time.Minute)) }
	if err := status.record(mgr, tick); err == nil {
		t.Fatal("close succeeded on a store that refuses writes")
	}
	expect(refused)
	refuseWrites("OFF")
	if err := status.record(mgr, tick); err != nil {
		t.Fatalf("close: %v", err)
	}
	expect("")
}

func TestRecordingReasonNamesAFullDisk(t *testing.T) {
	ctx := context.Background()
	st, err := store.Open(filepath.Join(t.TempDir(), "db.sqlite"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	db := st.DB()
	for _, q := range []string{"CREATE TABLE filler (b BLOB)", "PRAGMA max_page_count = 1"} {
		if _, err := db.ExecContext(ctx, q); err != nil {
			t.Fatalf("%s: %v", q, err)
		}
	}
	_, err = db.ExecContext(ctx, "INSERT INTO filler VALUES (zeroblob(1000000))")
	if err == nil {
		t.Fatal("insert succeeded past max_page_count")
	}
	if got := recordingReason(err); got != "the disk is full" {
		t.Errorf("reason = %q for %v", got, err)
	}
}
