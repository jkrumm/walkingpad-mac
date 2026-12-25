// Package logger wires the daemon's slog setup.
//
// One sink: pretty text on stderr. The LaunchAgent sends stderr to
// ~/Library/Logs/walkingpad.err (scripts/install-launch-agent.sh), and
// `make logs` tails it. Level filtering comes from the configured log level.
package logger

import (
	"fmt"
	"io"
	"log/slog"
	"os"
	"strings"

	"github.com/jkrumm/walkingpad-mac/internal/config"
)

// New builds the daemon logger configured by cfg, writing to stderr.
func New(cfg config.Config) (*slog.Logger, error) {
	return NewTo(cfg, os.Stderr)
}

// NewTo is New with the destination injected. Production callers use New.
func NewTo(cfg config.Config, w io.Writer) (*slog.Logger, error) {
	lvl, err := parseLevel(cfg.Daemon.LogLevel)
	if err != nil {
		return nil, err
	}
	return slog.New(slog.NewTextHandler(w, &slog.HandlerOptions{Level: lvl})), nil
}

func parseLevel(s string) (slog.Level, error) {
	switch strings.ToLower(s) {
	case "debug":
		return slog.LevelDebug, nil
	case "info":
		return slog.LevelInfo, nil
	case "warn":
		return slog.LevelWarn, nil
	case "error":
		return slog.LevelError, nil
	default:
		return 0, fmt.Errorf("unknown log level: %q", s)
	}
}
