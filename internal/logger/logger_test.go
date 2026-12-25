package logger

import (
	"bytes"
	"strings"
	"testing"

	"github.com/jkrumm/walkingpad-mac/internal/config"
)

func TestNewTo_WritesTextWithAttrs(t *testing.T) {
	var out bytes.Buffer
	log, err := NewTo(config.Default(), &out)
	if err != nil {
		t.Fatalf("NewTo: %v", err)
	}

	log.Info("hello", "k", 1)

	if !strings.Contains(out.String(), "msg=hello") {
		t.Errorf("output missing message: %q", out.String())
	}
	if !strings.Contains(out.String(), "k=1") {
		t.Errorf("output missing attr: %q", out.String())
	}
}

func TestNewTo_LevelFiltering(t *testing.T) {
	cfg := config.Default()
	cfg.Daemon.LogLevel = "warn"
	var out bytes.Buffer

	log, err := NewTo(cfg, &out)
	if err != nil {
		t.Fatal(err)
	}

	log.Debug("debug-msg")
	log.Info("info-msg")
	log.Warn("warn-msg")

	s := out.String()
	if strings.Contains(s, "debug-msg") || strings.Contains(s, "info-msg") {
		t.Errorf("below-threshold records leaked: %q", s)
	}
	if !strings.Contains(s, "warn-msg") {
		t.Errorf("warn-msg missing: %q", s)
	}
}

func TestNewTo_UnknownLevelRejected(t *testing.T) {
	cfg := config.Default()
	cfg.Daemon.LogLevel = "trace"

	if _, err := NewTo(cfg, &bytes.Buffer{}); err == nil {
		t.Fatal("expected error for unknown level")
	}
}

func TestNewTo_WithAttrsAppliesToOutput(t *testing.T) {
	var out bytes.Buffer
	log, err := NewTo(config.Default(), &out)
	if err != nil {
		t.Fatal(err)
	}

	log.With("component", "test").Info("scoped")

	if !strings.Contains(out.String(), "component=test") {
		t.Errorf("output missing scoped attr: %s", out.String())
	}
}
