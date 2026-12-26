package store

import (
	"context"
	"database/sql"
	"fmt"
	"time"
)

// Tombstone is a pending delete that the sync worker must propagate to Argo.
// Rows are created by the drop pass (sub-threshold standalone session). Once
// Argo has DELETEd the upstream row, the worker stamps synced_at.
type Tombstone struct {
	UUID string
}

// writeTombstone records that the given uuid should be deleted on Argo, inside
// the drop pass's transaction. Re-writing an existing uuid refreshes deleted_at
// and clears synced_at, which forces a re-attempt.
func writeTombstone(ctx context.Context, exec sqlExec, uuid string, deletedAt time.Time) error {
	_, err := exec.ExecContext(ctx, `
		INSERT INTO session_tombstones (uuid, deleted_at)
		VALUES (?, ?)
		ON CONFLICT(uuid) DO UPDATE SET
			deleted_at = excluded.deleted_at,
			synced_at = NULL`,
		uuid, formatTime(deletedAt),
	)
	if err != nil {
		return fmt.Errorf("write tombstone %s: %w", uuid, err)
	}
	return nil
}

// sqlExec is the narrow surface needed by writeTombstone — both *sql.DB and
// *sql.Tx satisfy it.
type sqlExec interface {
	ExecContext(ctx context.Context, query string, args ...any) (sql.Result, error)
}

// UnsyncedTombstones returns the next batch of tombstones whose Argo delete
// hasn't succeeded yet. Ordered oldest-first so retries are FIFO.
func (s *Store) UnsyncedTombstones(ctx context.Context, limit int) ([]Tombstone, error) {
	if limit <= 0 || limit > 500 {
		limit = 100
	}
	rows, err := s.db.QueryContext(ctx, `
		SELECT uuid
		FROM session_tombstones
		WHERE synced_at IS NULL
		ORDER BY deleted_at ASC
		LIMIT ?`,
		limit,
	)
	if err != nil {
		return nil, fmt.Errorf("list unsynced tombstones: %w", err)
	}
	defer func() { _ = rows.Close() }()

	var out []Tombstone
	for rows.Next() {
		var t Tombstone
		if err := rows.Scan(&t.UUID); err != nil {
			return nil, err
		}
		out = append(out, t)
	}
	return out, rows.Err()
}

// MarkTombstoneSynced stamps synced_at on the tombstone for uuid. Returns
// ErrNotFound if the uuid has no tombstone.
func (s *Store) MarkTombstoneSynced(ctx context.Context, uuid string, syncedAt time.Time) error {
	res, err := s.db.ExecContext(ctx,
		`UPDATE session_tombstones SET synced_at = ? WHERE uuid = ?`,
		formatTime(syncedAt), uuid,
	)
	if err != nil {
		return fmt.Errorf("mark tombstone synced %s: %w", uuid, err)
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return ErrNotFound
	}
	return nil
}
