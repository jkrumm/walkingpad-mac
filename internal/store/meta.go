package store

import (
	"context"
	"database/sql"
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
