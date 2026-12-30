package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net/http"
	"strconv"
	"time"

	"github.com/jkrumm/walkingpad-mac/internal/ble"
	"github.com/jkrumm/walkingpad-mac/internal/store"
)

// --- /health ----------------------------------------------------------------

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	resp := healthResponse{OK: true, Version: s.cfg.Version}
	state, err := s.deps.Store.SyncState(r.Context())
	if err != nil {
		s.deps.Logger.Warn("health.sync_state", "err", err)
	} else {
		resp.Sync = &healthSync{Enabled: s.cfg.SyncEnabled, Pending: state.Pending}
		if !state.LastSynced.IsZero() {
			resp.Sync.LastSuccess = state.LastSynced.UTC().Format(time.RFC3339Nano)
		}
	}
	writeJSON(w, http.StatusOK, resp)
}

// --- /status ----------------------------------------------------------------

func (s *Server) handleStatus(w http.ResponseWriter, r *http.Request) {
	frame, observedAt, connected := s.deps.Status.LastFrame()
	dev := s.deps.Status.DeviceInfo()
	cur := s.deps.Manager.CurrentSession()

	resp := statusResponse{
		Connected:      connected,
		RecordingError: s.deps.Status.RecordingError(),
		Device:         deviceJSON(dev),
	}
	if !connected {
		resp.AdapterError = s.deps.Status.AdapterError()
	}
	if connected {
		// Always set: the deploy guard reads a missing belt_state as safe.
		resp.BeltState = frame.State.String()
	}
	if connected && frame.State != ble.BeltUnknown {
		resp.Mode = frame.Mode.String()
		resp.SpeedKmh = frame.SpeedKmh
		if !observedAt.IsZero() {
			resp.ObservedAt = observedAt.UTC().Format(time.RFC3339Nano)
		}
	}
	if cur != nil {
		resp.CurrentSession = &currentSessionJSON{
			UUID:        cur.UUID,
			StartedAt:   cur.StartedAt.UTC().Format(time.RFC3339Nano),
			DurationS:   cur.DurationS,
			DistanceM:   cur.DistanceM,
			Steps:       cur.Steps,
			Kcal:        cur.Kcal,
			AvgSpeedKmh: cur.AvgSpeedKmh,
			MaxSpeedKmh: cur.MaxSpeedKmh,
			// Always empty; the samples are served by GET /sessions/{uuid}.
			Samples: []sampleJSON{},
		}
	}

	today, err := s.deps.Store.Summary(r.Context(), store.PeriodToday, time.Now())
	if err != nil {
		s.writeInternalError(w, r, "api.status_failed", "status failed", err)
		return
	}
	resp.Today = summaryJSON{
		DurationS: today.DurationS,
		DistanceM: today.DistanceM,
		Steps:     today.Steps,
		Kcal:      today.Kcal,
	}

	writeJSON(w, http.StatusOK, resp)
}

// --- write endpoints --------------------------------------------------------

func (s *Server) handleStart(w http.ResponseWriter, r *http.Request) {
	body, ok := decodeOptionalSpeed(w, r)
	if !ok {
		return
	}
	// speed = 0 is the explicit "just start, don't reset speed" path.
	speed := 0.0
	if body != nil {
		v, ok := validatedSpeed(w, *body)
		if !ok {
			return
		}
		speed = v
	}

	// A start without a speed on a belt that is just stopping does nothing. An
	// active or ramping belt is Controller.Start's to handle: it sends no start
	// frame there, which would halt the belt (verified on the user's P1,
	// 2026-05-17), and it ends a stop that still holds.
	frame, _, connected := s.deps.Status.LastFrame()
	if connected && frame.State == ble.BeltStopping && speed == 0 {
		writeJSON(w, http.StatusOK, okResponse{OK: true})
		return
	}

	if err := s.deps.Controller.Start(r.Context(), speed); err != nil {
		s.writeControllerError(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, okResponse{OK: true})
}

func (s *Server) handleStop(w http.ResponseWriter, r *http.Request) {
	if err := s.deps.Controller.Stop(r.Context()); err != nil {
		s.writeControllerError(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, okResponse{OK: true})
}

func (s *Server) handleSpeed(w http.ResponseWriter, r *http.Request) {
	var body speedRequest
	if err := decodeJSON(w, r, &body); err != nil {
		return
	}
	speed, ok := validatedSpeed(w, body.SpeedKmh)
	if !ok {
		return
	}
	if err := s.deps.Controller.SetSpeed(r.Context(), speed); err != nil {
		s.writeControllerError(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, okResponse{OK: true})
}

func (s *Server) handlePrefStartSpeed(w http.ResponseWriter, r *http.Request) {
	var body speedRequest
	if err := decodeJSON(w, r, &body); err != nil {
		return
	}
	speed, ok := validatedSpeed(w, body.SpeedKmh)
	if !ok {
		return
	}
	if err := s.deps.Controller.SetStartSpeed(r.Context(), speed); err != nil {
		s.writeControllerError(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, okResponse{OK: true})
}

// --- session reads ---------------------------------------------------------

func (s *Server) handleListSessions(w http.ResponseWriter, r *http.Request) {
	limit := 50
	if v := r.URL.Query().Get("limit"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 {
			writeError(w, http.StatusBadRequest, "limit must be a positive integer")
			return
		}
		limit = n
	}
	var before time.Time
	if v := r.URL.Query().Get("before"); v != "" {
		t, err := time.Parse(time.RFC3339Nano, v)
		if err != nil {
			writeError(w, http.StatusBadRequest, "before must be RFC3339")
			return
		}
		before = t
	}

	sessions, err := s.deps.Store.ListSessions(r.Context(), limit, before)
	if err != nil {
		s.writeInternalError(w, r, "api.sessions_failed", "sessions failed", err)
		return
	}
	out := sessionsListResponse{Sessions: make([]sessionJSON, 0, len(sessions))}
	for _, ss := range sessions {
		out.Sessions = append(out.Sessions, sessionToJSON(ss))
	}
	writeJSON(w, http.StatusOK, out)
}

func (s *Server) handleGetSession(w http.ResponseWriter, r *http.Request) {
	uuid := r.PathValue("uuid")
	if uuid == "" {
		writeError(w, http.StatusBadRequest, "uuid required")
		return
	}
	sess, samples, err := s.deps.Store.GetSession(r.Context(), uuid)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeError(w, http.StatusNotFound, "session not found")
			return
		}
		s.writeInternalError(w, r, "api.session_failed", "session failed", err, "uuid", uuid)
		return
	}

	out := sessionDetailResponse{Session: sessionToJSON(sess), Samples: make([]sampleJSON, 0, len(samples))}
	for _, smp := range samples {
		out.Samples = append(out.Samples, sampleJSON{
			Ts:        smp.Ts.UTC().Format(time.RFC3339Nano),
			BeltState: ble.BeltState(smp.BeltState).String(), //nolint:gosec // wire byte 0..9
			SpeedKmh:  smp.SpeedKmh,
			DistanceM: smp.DistanceM,
			Steps:     smp.Steps,
		})
	}
	writeJSON(w, http.StatusOK, out)
}

// --- /summary --------------------------------------------------------------

func (s *Server) handleSummary(w http.ResponseWriter, r *http.Request) {
	p := store.Period(r.URL.Query().Get("period"))
	if p == "" {
		p = store.PeriodToday
	}
	if !p.Valid() {
		writeError(w, http.StatusBadRequest, fmt.Sprintf("unknown period %q", p))
		return
	}
	sum, err := s.deps.Store.Summary(r.Context(), p, time.Now())
	if err != nil {
		s.writeInternalError(w, r, "api.summary_failed", "summary failed", err, "period", string(p))
		return
	}
	writeJSON(w, http.StatusOK, summaryResponse{
		Period:    string(p),
		Sessions:  sum.Sessions,
		DurationS: sum.DurationS,
		DistanceM: sum.DistanceM,
		Steps:     sum.Steps,
		Kcal:      sum.Kcal,
	})
}

// maxSummaryDays bounds one /summary/days answer; a year of a chart is the use.
const maxSummaryDays = 366

func (s *Server) handleSummaryDays(w http.ResponseWriter, r *http.Request) {
	loc := s.cfg.Location
	if loc == nil {
		loc = time.Local
	}
	parse := func(name string) (time.Time, bool) {
		v := r.URL.Query().Get(name)
		t, err := time.ParseInLocation(store.DateLayout, v, loc)
		if err != nil {
			writeError(w, http.StatusBadRequest, name+" must be a date, YYYY-MM-DD")
			return time.Time{}, false
		}
		return t, true
	}
	from, ok := parse("from")
	if !ok {
		return
	}
	to, ok := parse("to")
	if !ok {
		return
	}
	if to.Before(from) {
		writeError(w, http.StatusBadRequest, "to must not be before from")
		return
	}
	// Inclusive: from and to are both in the answer.
	if from.AddDate(0, 0, maxSummaryDays-1).Before(to) {
		writeError(w, http.StatusBadRequest, fmt.Sprintf("range is limited to %d days", maxSummaryDays))
		return
	}

	days, err := s.deps.Store.DailyTotals(r.Context(), from, to, loc)
	if err != nil {
		s.writeInternalError(w, r, "api.summary_days_failed", "summary days failed", err)
		return
	}
	out := summaryDaysResponse{
		From: from.Format(store.DateLayout), To: to.Format(store.DateLayout),
		Days: make([]dayTotalsJSON, 0, len(days)),
	}
	for _, d := range days {
		out.Days = append(out.Days, dayTotalsJSON{
			Date: d.Date, Sessions: d.Sessions, DurationS: d.DurationS,
			DistanceM: d.DistanceM, Steps: d.Steps, Kcal: d.Kcal,
		})
	}
	writeJSON(w, http.StatusOK, out)
}

// --- /sync/argo ------------------------------------------------------------

func (s *Server) handleSyncArgo(w http.ResponseWriter, r *http.Request) {
	synced, failed, err := s.deps.Syncer.SyncNow(r.Context())
	if err != nil {
		if errors.Is(err, ErrSyncDisabled) {
			writeError(w, http.StatusServiceUnavailable, "argo sync disabled (no token)")
			return
		}
		s.writeInternalError(w, r, "api.sync_failed", "sync failed", err)
		return
	}
	writeJSON(w, http.StatusOK, syncResponse{Synced: synced, Failed: failed})
}

// --- shared --------------------------------------------------------------

// validatedSpeed enforces docs/protocol.md §8, POST /speed: 0.5–6.0 inclusive, rounded to
// 0.1. Returns (rounded, true) on success; on failure writes the 400 response
// and returns (_, false).
func validatedSpeed(w http.ResponseWriter, raw float64) (float64, bool) {
	if raw < 0.5 || raw > ble.MaxSpeedKmh {
		writeError(w, http.StatusBadRequest,
			fmt.Sprintf("speed_kmh must be in [0.5, %.1f]", ble.MaxSpeedKmh))
		return 0, false
	}
	return math.Round(raw*10) / 10, true
}

// decodeOptionalSpeed reads a /start body. The body is optional; a missing or
// empty body returns (nil, true).
func decodeOptionalSpeed(w http.ResponseWriter, r *http.Request) (*float64, bool) {
	if r.ContentLength == 0 {
		return nil, true
	}
	var body speedRequest
	if err := decodeJSON(w, r, &body); err != nil {
		return nil, false
	}
	return &body.SpeedKmh, true
}

func decodeJSON(w http.ResponseWriter, r *http.Request, dst any) error {
	dec := json.NewDecoder(r.Body)
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		writeError(w, http.StatusBadRequest, fmt.Sprintf("invalid JSON body: %v", err))
		return err
	}
	return nil
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func writeError(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, errorResponse{Error: msg})
}

// writeInternalError answers 500 with a fixed message and logs the cause: the
// token listener hands bodies to tailnet clients, so they carry no Go error text.
func (s *Server) writeInternalError(w http.ResponseWriter, r *http.Request, event, msg string, err error, attrs ...any) {
	s.deps.Logger.ErrorContext(r.Context(), event, append(attrs, "err", err)...)
	writeError(w, http.StatusInternalServerError, msg)
}

func (s *Server) writeControllerError(w http.ResponseWriter, r *http.Request, err error) {
	if errors.Is(err, ErrControllerUnavailable) {
		writeError(w, http.StatusServiceUnavailable, "ble controller not connected")
		return
	}
	if errors.Is(err, ErrStopped) || errors.Is(err, ErrStarted) || errors.Is(err, ErrNotRunning) {
		writeError(w, http.StatusConflict, err.Error())
		return
	}
	if errors.Is(err, ErrStopUnconfirmed) {
		writeError(w, http.StatusGatewayTimeout, ErrStopUnconfirmed.Error())
		return
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		writeError(w, http.StatusGatewayTimeout, err.Error())
		return
	}
	s.writeInternalError(w, r, "api.command_failed", "belt command failed", err, "path", r.URL.Path)
}

func sessionToJSON(s store.Session) sessionJSON {
	out := sessionJSON{
		UUID:        s.UUID,
		StartedAt:   s.StartedAt.UTC().Format(time.RFC3339Nano),
		DurationS:   s.DurationS,
		DistanceM:   s.DistanceM,
		Steps:       s.Steps,
		AvgSpeedKmh: s.AvgSpeedKmh,
		MaxSpeedKmh: s.MaxSpeedKmh,
		Kcal:        s.Kcal,
		PauseCount:  s.PauseCount,
	}
	if s.EndedAt.Valid {
		t := s.EndedAt.Time.UTC().Format(time.RFC3339Nano)
		out.EndedAt = &t
	}
	if s.SyncedAt.Valid {
		t := s.SyncedAt.Time.UTC().Format(time.RFC3339Nano)
		out.SyncedAt = &t
	}
	return out
}
