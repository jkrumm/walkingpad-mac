package store

import (
	"context"
	"errors"
	"testing"
	"time"
)

func TestTombstones_WriteListMarkSynced(t *testing.T) {
	s := openTest(t)
	ctx := context.Background()
	now := time.Date(2026, 5, 17, 12, 0, 0, 0, time.UTC)

	if err := writeTombstone(ctx, s.db, "a", now); err != nil {
		t.Fatalf("writeTombstone a: %v", err)
	}
	if err := writeTombstone(ctx, s.db, "b", now.Add(time.Second)); err != nil {
		t.Fatalf("writeTombstone b: %v", err)
	}

	pending, err := s.UnsyncedTombstones(ctx, 10)
	if err != nil {
		t.Fatalf("UnsyncedTombstones: %v", err)
	}
	if len(pending) != 2 {
		t.Fatalf("pending = %d, want 2", len(pending))
	}
	// FIFO by deleted_at.
	if pending[0].UUID != "a" || pending[1].UUID != "b" {
		t.Errorf("order = %s,%s, want a,b", pending[0].UUID, pending[1].UUID)
	}

	if err := s.MarkTombstoneSynced(ctx, "a", now.Add(time.Minute)); err != nil {
		t.Fatalf("MarkTombstoneSynced: %v", err)
	}
	pending, _ = s.UnsyncedTombstones(ctx, 10)
	if len(pending) != 1 || pending[0].UUID != "b" {
		t.Errorf("after mark, pending = %v, want [b]", pending)
	}
}

func TestTombstones_WriteIsIdempotentAndClearsSynced(t *testing.T) {
	s := openTest(t)
	ctx := context.Background()
	now := time.Date(2026, 5, 17, 12, 0, 0, 0, time.UTC)

	_ = writeTombstone(ctx, s.db, "x", now)
	_ = s.MarkTombstoneSynced(ctx, "x", now.Add(time.Minute))

	// Second write to same uuid should re-arm it for delivery.
	if err := writeTombstone(ctx, s.db, "x", now.Add(time.Hour)); err != nil {
		t.Fatalf("re-write: %v", err)
	}
	pending, _ := s.UnsyncedTombstones(ctx, 10)
	if len(pending) != 1 || pending[0].UUID != "x" {
		t.Errorf("re-write should re-queue; pending = %v", pending)
	}
}

func TestTombstones_MarkSyncedUnknownReturnsNotFound(t *testing.T) {
	s := openTest(t)
	ctx := context.Background()
	err := s.MarkTombstoneSynced(ctx, "nope", time.Now())
	if !errors.Is(err, ErrNotFound) {
		t.Errorf("err = %v, want ErrNotFound", err)
	}
}
