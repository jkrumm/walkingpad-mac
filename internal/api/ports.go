package api

import (
	"context"
	"time"

	"github.com/jkrumm/walkingpad-mac/internal/ble"
)

// Controller is the BLE write surface the API exposes. serve wires the
// implementation backed by the BLE link; tests inject fakes.
//
// Speed values are post-validation: handlers reject anything outside
// [0.5, 6.0] for SetSpeed/SetStartSpeed and round to 0.1 km/h. Start accepts
// speedKmh = 0, meaning "just send the start command without resetting speed";
// on a belt that already runs it sends no start frame. SetSpeed never starts the
// belt. Stop returns nil only once the belt was seen stopping or standing.
type Controller interface {
	Start(ctx context.Context, speedKmh float64) error
	Stop(ctx context.Context) error
	SetSpeed(ctx context.Context, speedKmh float64) error
	SetStartSpeed(ctx context.Context, speedKmh float64) error
}

// StatusProvider exposes the daemon's live BLE state to the API. serve wires
// a provider that the BLE notification handler keeps updated.
type StatusProvider interface {
	// LastFrame returns the most recent decoded frame, when it arrived, and
	// whether the BLE link is currently connected. observedAt is the zero
	// time when no frame has been received yet. While connected without a frame
	// of this connection, the frame carries only the state ble.BeltUnknown.
	LastFrame() (frame ble.Status, observedAt time.Time, connected bool)
	// DeviceInfo returns metadata about the bound peripheral, if any.
	DeviceInfo() DeviceInfo
	// AdapterError says why the host's Bluetooth adapter is unusable (off, not
	// authorized, still powering on); empty when it works.
	AdapterError() string
	// RecordingError says why the walk is not reaching the database; empty once
	// a write succeeds.
	RecordingError() string
}

// DeviceInfo mirrors the per-device fields the /status JSON exposes.
type DeviceInfo struct {
	Name    string
	Address string
	RSSI    int
}

// Syncer triggers an Argo upload on demand. serve wires the Argo sync worker.
type Syncer interface {
	SyncNow(ctx context.Context) (synced, failed int, err error)
}

// NopSyncer reports "sync disabled" — handlers translate this to 503. serve
// uses it when the Argo sync is off.
type NopSyncer struct{}

// SyncNow implements Syncer.
func (NopSyncer) SyncNow(context.Context) (int, int, error) { return 0, 0, ErrSyncDisabled }
