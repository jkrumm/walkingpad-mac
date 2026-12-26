package api

import (
	"bytes"
	"log/slog"
	"strings"
	"sync"
	"testing"
)

// lockedBuffer collects the log lines the server's goroutines write.
type lockedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *lockedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

// At info the access log keeps successful GETs silent: clients poll /status,
// and those lines bury the walks and faults. Commands and refused requests
// still log at info.
func TestAccessLog_SuccessfulGetIsSilentAtInfo(t *testing.T) {
	var out lockedBuffer
	log := slog.New(slog.NewTextHandler(&out, &slog.HandlerOptions{Level: slog.LevelInfo}))
	r := newRigLogged(t, Config{Token: "secret-token"}, log)

	if got, _ := r.do(t, "GET", "/status", nil); got != 200 {
		t.Fatalf("GET /status = %d, want 200", got)
	}
	if s := out.String(); s != "" {
		t.Errorf("GET /status 200 logged at info: %q", s)
	}

	r.do(t, "POST", "/stop", nil)
	if n := strings.Count(out.String(), "method=POST"); n != 1 {
		t.Errorf("POST /stop: want one info line, got %d in %q", n, out.String())
	}

	r.bearerDo(t, "GET", "/status", "") // no bearer: refused
	if n := strings.Count(out.String(), "status=401"); n != 1 {
		t.Errorf("GET /status without bearer: want one info line with status=401, got %q", out.String())
	}
}

func TestAccessLog_SuccessfulGetIsDebug(t *testing.T) {
	var out lockedBuffer
	log := slog.New(slog.NewTextHandler(&out, &slog.HandlerOptions{Level: slog.LevelDebug}))
	r := newRigLogged(t, Config{Token: "secret-token"}, log)

	r.do(t, "GET", "/status", nil)
	if want := "level=DEBUG msg=http method=GET path=/status status=200"; !strings.Contains(out.String(), want) {
		t.Errorf("want %q in debug output, got %q", want, out.String())
	}
}
