package store

import (
	"context"
	"database/sql"
	"errors"
)

// HasTombstone reports whether the given uuid has a tombstone row, synced or not.
func (s *Store) HasTombstone(ctx context.Context, uuid string) (bool, error) {
	var v string
	err := s.db.QueryRowContext(ctx,
		`SELECT uuid FROM session_tombstones WHERE uuid = ?`, uuid,
	).Scan(&v)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return false, nil
		}
		return false, err
	}
	return true, nil
}
