// Package api owns the loopback HTTP server defined in
// docs/protocol.md §8.
//
// The server is loopback-only by design (no TLS). Routes that need to write to
// the belt go through the Controller port; live status reads go through
// StatusProvider; Argo trigger goes through Syncer. The package never imports
// internal/ble's transport code directly — only the wire types — so handler
// tests can run with in-memory fakes.
package api

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"strings"
	"time"

	"github.com/jkrumm/walkingpad-mac/internal/session"
	"github.com/jkrumm/walkingpad-mac/internal/store"
)

// Errors returned across handler / port boundaries.
var (
	// ErrControllerUnavailable signals the BLE link is down.
	// Handlers translate to HTTP 503.
	ErrControllerUnavailable = errors.New("ble controller unavailable")
	// ErrStopped ends a start or speed command that a later stop cancelled.
	// Handlers translate it to 409.
	ErrStopped = errors.New("cancelled by a stop")
	// ErrStarted ends a stop that a later start replaced before the belt was
	// seen stopping. Handlers translate it to 409.
	ErrStarted = errors.New("cancelled by a start")
	// ErrNotRunning refuses a speed command on a belt that is not running or
	// that a stop still holds. Handlers translate it to 409.
	ErrNotRunning = errors.New("belt is not running")
	// ErrStopUnconfirmed means the belt was not seen stopping or standing in
	// time. Handlers translate it to 504.
	ErrStopUnconfirmed = errors.New("stop not confirmed, use the pad's remote")
	// ErrSyncDisabled signals the Argo sync worker has no credentials.
	// Handlers translate to HTTP 503.
	ErrSyncDisabled = errors.New("argo sync disabled")
)

// Config carries the few knobs the server needs. Pulled from internal/config
// by the caller — we don't want a cross-package dep just for two fields.
type Config struct {
	// Addr is the listen address (e.g. "127.0.0.1:7706").
	Addr string
	// Token, if non-empty, is required as a Bearer header on every route
	// except /health.
	Token string
	// RequireToken makes the listener fail closed: every route, /health
	// included, answers 401 without the bearer token, and an empty Token
	// matches nothing. Set on the remote listener; the loopback listener
	// leaves it off so a probe of /health and a tokenless local setup keep
	// working.
	RequireToken bool
	// Version is reported by /health.
	Version string
	// SyncEnabled says whether the Argo sync worker runs; /health reports it.
	SyncEnabled bool
	// Location decides which calendar day a session belongs to in
	// /summary/days. Nil means the host's local time zone.
	Location *time.Location
	// AppFeedDir holds the menu bar app's update feed (appcast.xml and the
	// zips, written by scripts/publish-app.sh), served under /app/. Empty
	// serves none.
	AppFeedDir string
}

// Deps bundles the runtime collaborators the handlers need.
type Deps struct {
	Store      *store.Store
	Manager    *session.Manager
	Controller Controller
	Status     StatusProvider
	Syncer     Syncer
	Logger     *slog.Logger
}

// Server holds the http.Server and the resolved handler. Construct with New,
// run with ListenAndServe, or attach to a custom listener via Handler.
type Server struct {
	cfg     Config
	deps    Deps
	handler http.Handler
	http    *http.Server
}

// New wires the mux and middleware. Returns a ready-to-serve Server.
func New(cfg Config, deps Deps) *Server {
	if deps.Logger == nil {
		deps.Logger = slog.Default()
	}
	s := &Server{cfg: cfg, deps: deps}
	s.handler = s.routes()
	s.http = &http.Server{
		Addr:              cfg.Addr,
		Handler:           s.handler,
		ReadHeaderTimeout: 5 * time.Second,
	}
	return s
}

// Handler exposes the resolved handler for tests using httptest.
func (s *Server) Handler() http.Handler { return s.handler }

// ListenAndServe binds the configured address and serves until ctx is
// cancelled, at which point it triggers a graceful shutdown.
func (s *Server) ListenAndServe(ctx context.Context) error {
	errCh := make(chan error, 1)
	go func() { errCh <- s.http.ListenAndServe() }()

	select {
	case err := <-errCh:
		if errors.Is(err, http.ErrServerClosed) {
			return nil
		}
		return fmt.Errorf("http serve: %w", err)
	case <-ctx.Done():
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		return s.http.Shutdown(shutdownCtx)
	}
}

// --- routing ----------------------------------------------------------------

func (s *Server) routes() http.Handler {
	mux := http.NewServeMux()

	// /health is unauthenticated unless the listener requires a token.
	mux.Handle("GET /health", s.guard(s.handleHealth, s.cfg.RequireToken))

	// Authenticated routes via subhandler. Pattern-routing requires Go 1.22+;
	// we're on 1.26.
	mux.Handle("GET /status", s.auth(s.handleStatus))
	mux.Handle("POST /start", s.auth(s.handleStart))
	mux.Handle("POST /stop", s.auth(s.handleStop))
	mux.Handle("POST /speed", s.auth(s.handleSpeed))
	mux.Handle("POST /pref/start-speed", s.auth(s.handlePrefStartSpeed))
	mux.Handle("GET /sessions", s.auth(s.handleListSessions))
	mux.Handle("GET /sessions/{uuid}", s.auth(s.handleGetSession))
	mux.Handle("GET /summary", s.auth(s.handleSummary))
	mux.Handle("GET /summary/days", s.auth(s.handleSummaryDays))
	mux.Handle("POST /sync/argo", s.auth(s.handleSyncArgo))
	if s.cfg.AppFeedDir != "" {
		mux.Handle("GET /app/{file}", s.auth(s.handleAppFeed))
	}

	var h http.Handler = mux
	if !s.cfg.RequireToken {
		h = refuseBrowsers(mux)
	}
	return logRequest(s.deps.Logger, h)
}

// refuseBrowsers guards the listener that takes commands without a token: a web
// page open in a browser on the same machine reaches loopback too. A page's
// cross-origin write carries Origin or Sec-Fetch-Site, and a name rebound to
// 127.0.0.1 shows in Host. The app, the CLI and curl send neither.
func refuseBrowsers(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !loopbackHost(r) {
			writeError(w, http.StatusForbidden, "host not allowed")
			return
		}
		if r.Method != http.MethodGet {
			site := r.Header.Get("Sec-Fetch-Site")
			if len(r.Header.Values("Origin")) > 0 || (site != "" && site != "none" && site != "same-origin") {
				writeError(w, http.StatusForbidden, "cross-origin request refused")
				return
			}
		}
		next.ServeHTTP(w, r)
	})
}

// loopbackHost reports whether Host names loopback with the port the request
// arrived on.
func loopbackHost(r *http.Request) bool {
	local, ok := r.Context().Value(http.LocalAddrContextKey).(net.Addr)
	if !ok {
		return false
	}
	_, port, err := net.SplitHostPort(local.String())
	if err != nil {
		return false
	}
	host, hostPort, err := net.SplitHostPort(r.Host)
	return err == nil && hostPort == port && (host == "127.0.0.1" || strings.EqualFold(host, "localhost"))
}

// auth wraps a handler with the Bearer-token check. When cfg.Token is empty
// and the listener does not require a token, the middleware is a no-op and
// the handler is called directly.
func (s *Server) auth(h http.HandlerFunc) http.Handler {
	return s.guard(h, s.cfg.Token != "" || s.cfg.RequireToken)
}

func (s *Server) guard(h http.HandlerFunc, enforce bool) http.Handler {
	if !enforce {
		return h
	}
	want := sha256.Sum256([]byte("Bearer " + s.cfg.Token))
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// Hash both sides so the constant-time compare also hides the length.
		got := sha256.Sum256([]byte(r.Header.Get("Authorization")))
		if s.cfg.Token == "" || subtle.ConstantTimeCompare(got[:], want[:]) != 1 {
			writeError(w, http.StatusUnauthorized, "missing or bad bearer token")
			return
		}
		h(w, r)
	})
}

// logRequest is a tiny access-log middleware. A GET that does not fail logs at
// debug: clients poll /status, and at info those lines bury the walks and
// faults. Everything else logs at info.
func logRequest(log *slog.Logger, next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		rw := &statusRecorder{ResponseWriter: w, status: 200}
		next.ServeHTTP(rw, r)
		lvl := slog.LevelInfo
		// An update check is rare and is the only trace of the app taking a build.
		if r.Method == http.MethodGet && rw.status < 400 && !strings.HasPrefix(r.URL.Path, "/app/") {
			lvl = slog.LevelDebug
		}
		log.Log(r.Context(), lvl, "http",
			"method", r.Method,
			"path", r.URL.Path,
			"status", rw.status,
			"duration_ms", time.Since(start).Milliseconds(),
		)
	})
}

type statusRecorder struct {
	http.ResponseWriter
	status int
}

func (r *statusRecorder) WriteHeader(code int) {
	r.status = code
	r.ResponseWriter.WriteHeader(code)
}
