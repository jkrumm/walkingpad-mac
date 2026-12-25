package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"time"
)

// reopenedEndKey is the daemon_meta key of the ended_at a session had before
// it was last reopened.
func reopenedEndKey(uuid string) string { return "reopened_end:" + uuid }

// ReopenedEnd returns the ended_at the session had before ReopenSession last
// cleared it. The stored totals of a reopened row cover the walk up to that
// moment. ok=false when none was recorded.
func (s *Store) ReopenedEnd(ctx context.Context, uuid string) (end time.Time, ok bool, err error) {
	v, ok, err := s.metaGet(ctx, reopenedEndKey(uuid))
	if err != nil || !ok {
		return time.Time{}, false, err
	}
	if end, err = parseTime(v); err != nil {
		return time.Time{}, false, fmt.Errorf("reopened end of %s: %w", uuid, err)
	}
	return end, true, nil
}

// RunStart is what the first running frame of a new or reopened session was
// measured against. Samples carry no device time, so a rebuild cannot derive it.
type RunStart struct {
	// DistanceM and Steps are the device counters already booked before the frame.
	DistanceM float64 `json:"distance_m"`
	Steps     int64   `json:"steps"`
	// ActiveS is the walked time before the frame that this session books.
	ActiveS float64 `json:"active_s"`
}

func runStartKey(uuid string) string { return "run_start:" + uuid }

// SetRunStart records the run start of a session, replacing the one of an
// earlier opening. Call it before OpenSession or ReopenSession, so that an open
// row is never without its own.
func (s *Store) SetRunStart(ctx context.Context, uuid string, rs RunStart) error {
	v, err := json.Marshal(rs)
	if err != nil {
		return fmt.Errorf("run start of %s: %w", uuid, err)
	}
	return metaSet(ctx, s.db, runStartKey(uuid), string(v))
}

// GetRunStart returns the recorded run start of a session. ok=false when there
// is none: a row last opened before run starts were recorded.
func (s *Store) GetRunStart(ctx context.Context, uuid string) (rs RunStart, ok bool, err error) {
	v, ok, err := s.metaGet(ctx, runStartKey(uuid))
	if err != nil || !ok {
		return RunStart{}, false, err
	}
	if err := json.Unmarshal([]byte(v), &rs); err != nil {
		return RunStart{}, false, fmt.Errorf("run start of %s: %w", uuid, err)
	}
	return rs, true, nil
}

// metaGet reads a daemon_meta entry; ok=false when the key is absent.
func (s *Store) metaGet(ctx context.Context, key string) (value string, ok bool, err error) {
	err = s.db.QueryRowContext(ctx, `SELECT value FROM daemon_meta WHERE key = ?`, key).Scan(&value)
	if errors.Is(err, sql.ErrNoRows) {
		return "", false, nil
	}
	if err != nil {
		return "", false, fmt.Errorf("meta lookup %s: %w", key, err)
	}
	return value, true, nil
}

// metaHas reports whether daemon_meta carries the given key.
func (s *Store) metaHas(ctx context.Context, key string) (bool, error) {
	_, ok, err := s.metaGet(ctx, key)
	return ok, err
}

// metaSet writes (or overwrites) a daemon_meta entry, on the db handle or
// inside a transaction.
func metaSet(ctx context.Context, exec sqlExec, key, value string) error {
	_, err := exec.ExecContext(ctx, `
		INSERT INTO daemon_meta (key, value) VALUES (?, ?)
		ON CONFLICT(key) DO UPDATE SET value = excluded.value`,
		key, value,
	)
	if err != nil {
		return fmt.Errorf("meta set %s: %w", key, err)
	}
	return nil
}
