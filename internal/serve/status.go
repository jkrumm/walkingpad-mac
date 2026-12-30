package serve

import (
	"context"
	"errors"
	"strings"
	"sync"
	"time"

	"modernc.org/sqlite"
	sqlite3 "modernc.org/sqlite/lib"

	"github.com/jkrumm/walkingpad-mac/internal/api"
	"github.com/jkrumm/walkingpad-mac/internal/ble"
	"github.com/jkrumm/walkingpad-mac/internal/session"
)

// statusProvider is the api.StatusProvider implementation backed by live BLE
// state. The BLE notification thread calls observe (and the link callbacks
// call connect/disconnect); HTTP handlers call LastFrame/DeviceInfo. All
// access goes through a single mutex — the methods are short and
// allocation-free, so contention is not a concern.
type statusProvider struct {
	mu        sync.Mutex
	frame     ble.Status
	observed  time.Time
	connected bool
	awaiting  bool // connected, but no frame of this connection has arrived yet
	address   string
	name      string
	adapter   string // why the adapter is unusable; empty when it works
	recording string // why the last write of a walk failed; empty once one succeeds
}

// newStatusProvider constructs an empty provider. name is the human-readable
// label reported via /status — typically just "WalkingPad".
func newStatusProvider(name string) *statusProvider {
	return &statusProvider{name: name}
}

// observe records the most recent decoded frame. Called from the BLE
// notification thread; must not block.
func (s *statusProvider) observe(frame ble.Status, ts time.Time) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.frame = frame
	s.observed = ts
	s.awaiting = false
}

// markConnected stamps the address bound by ble.Link. The stored frame belongs
// to an earlier connection (or is empty), so LastFrame withholds it until the
// first frame of this one: the belt may have started or stopped in between.
func (s *statusProvider) markConnected(addr string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.connected = true
	s.awaiting = true
	s.address = addr
}

// markDisconnected clears the connection flag. The last frame is intentionally
// preserved so the UI can still show the final reading.
func (s *statusProvider) markDisconnected() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.connected = false
}

// setAdapterState records whether the Bluetooth adapter is the reason the pad
// is not connected. Called from the link's retry loop.
func (s *statusProvider) setAdapterState(err error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err == nil {
		s.adapter = ""
		return
	}
	s.adapter = adapterReason(err)
}

// AdapterError implements api.StatusProvider.
func (s *statusProvider) AdapterError() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.adapter
}

// record runs one manager call that may write the walk and keeps what it says
// about recording: a failure stays until a later call really writes. The cause
// is the caller's to log.
func (s *statusProvider) record(mgr *session.Manager, call func() error) error {
	before := mgr.Writes()
	err := call()
	wrote := mgr.Writes() != before

	s.mu.Lock()
	defer s.mu.Unlock()
	switch {
	case err != nil:
		s.recording = recordingReason(err)
	case wrote:
		s.recording = ""
	}
	return err
}

// ingest is the per-frame write of the BLE callback.
func (s *statusProvider) ingest(ctx context.Context, mgr *session.Manager, frame ble.Status, now time.Time) error {
	return s.record(mgr, func() error { return mgr.Ingest(ctx, frame, now) })
}

// recordingReason is what /status says about a failed write, without Go error
// text: the token listener hands it to tailnet clients.
func recordingReason(err error) string {
	var se *sqlite.Error
	if errors.As(err, &se) && se.Code()&0xff == sqlite3.SQLITE_FULL {
		return "the disk is full"
	}
	return "the database refuses writes"
}

// RecordingError implements api.StatusProvider.
func (s *statusProvider) RecordingError() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.recording
}

// adapterReason is the CoreBluetooth cause without the wrapping prefixes
// ("scan: " on the unpinned path, the ErrAdapterNotReady text on both).
func adapterReason(err error) string {
	msg := err.Error()
	if _, cause, ok := strings.Cut(msg, ble.ErrAdapterNotReady.Error()+": "); ok {
		return cause
	}
	return msg
}

// LastFrame implements api.StatusProvider. Between a connect and the first
// frame it reports only ble.BeltUnknown, with a zero time.
func (s *statusProvider) LastFrame() (ble.Status, time.Time, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.connected && s.awaiting {
		return ble.Status{State: ble.BeltUnknown}, time.Time{}, true
	}
	return s.frame, s.observed, s.connected
}

// DeviceInfo implements api.StatusProvider. RSSI is not available from the
// active connection (only from advertising scans) so it is always 0 for now.
func (s *statusProvider) DeviceInfo() api.DeviceInfo {
	s.mu.Lock()
	defer s.mu.Unlock()
	return api.DeviceInfo{Name: s.name, Address: s.address}
}
