package main

import (
	"bytes"
	"context"
	"log/slog"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/xiaoguan521/edgetraffic-os/internal/brand"
)

func TestParseRotateLogsOptions(t *testing.T) {
	env := func(m map[string]string) func(string) string {
		return func(k string) string { return m[k] }
	}

	// 默认值
	o, err := parseRotateLogsOptions(nil, env(nil), &bytes.Buffer{})
	if err != nil {
		t.Fatalf("defaults: %v", err)
	}
	if o.mode != "daily" || o.keep != 14 || o.maxMB != 256 {
		t.Fatalf("got %+v, want daily/14/256", o)
	}

	// 通过环境变量覆盖三个参数和前缀
	o, err = parseRotateLogsOptions(nil, env(map[string]string{
		brand.Env("PREFIX"):     "/home/demo/dp",
		brand.Env("LOG_ROTATE"): "SIZE",
		brand.Env("LOG_KEEP"):   "7",
		brand.Env("LOG_MAX_MB"): "100",
	}), &bytes.Buffer{})
	if err != nil {
		t.Fatalf("env override: %v", err)
	}
	if o.mode != "size" || o.keep != 7 || o.maxMB != 100 || o.dir != "/home/demo/dp/logs" {
		t.Fatalf("env override got %+v", o)
	}

	// 关闭轮转
	o, err = parseRotateLogsOptions(nil, env(map[string]string{
		brand.Env("LOG_ROTATE"): "off",
	}), &bytes.Buffer{})
	if err != nil || o.mode != "off" {
		t.Fatalf("off mode: %+v %v", o, err)
	}

	// 非法参数拒绝
	bad := []struct {
		name string
		env  map[string]string
		args []string
	}{
		{"bad mode", map[string]string{brand.Env("LOG_ROTATE"): "hourly"}, nil},
		{"bad keep", map[string]string{brand.Env("LOG_KEEP"): "abc"}, nil},
		{"negative keep", map[string]string{brand.Env("LOG_KEEP"): "-1"}, nil},
		{"bad max-mb", map[string]string{brand.Env("LOG_MAX_MB"): "xyz"}, nil},
		{"negative max-mb", map[string]string{brand.Env("LOG_MAX_MB"): "-5"}, nil},
		{"size with zero max-mb", map[string]string{brand.Env("LOG_ROTATE"): "size", brand.Env("LOG_MAX_MB"): "0"}, nil},
		{"bad interval", nil, []string{"-interval", "0s"}},
	}
	for _, tc := range bad {
		if _, err := parseRotateLogsOptions(tc.args, env(tc.env), &bytes.Buffer{}); err == nil {
			t.Errorf("%s: expected error", tc.name)
		}
	}
}

func TestRunRotateLogsLoop(t *testing.T) {
	dir := t.TempDir()
	logFile := filepath.Join(dir, "access.json")
	if err := os.WriteFile(logFile, []byte("{\"ok\":true}\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	var calls atomic.Int32
	now := func() time.Time {
		if calls.Add(1) == 1 {
			return time.Date(2026, 12, 8, 23, 59, 0, 0, time.UTC)
		}
		return time.Date(2026, 12, 9, 0, 1, 0, 0, time.UTC)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	var reopened atomic.Int32
	reopen := func() error {
		reopened.Add(1)
		cancel()
		return nil
	}

	o := rotateLogsOptions{dir: dir, mode: "daily", keep: 7, maxMB: 256, interval: 10 * time.Millisecond}
	var buf bytes.Buffer
	log := slog.New(slog.NewTextHandler(&buf, nil))
	if err := runRotateLogs(ctx, log, o, reopen, now); err != nil {
		t.Fatalf("runRotateLogs: %v", err)
	}
	if reopened.Load() != 1 {
		t.Fatalf("reopened = %d, want 1", reopened.Load())
	}
	if _, err := os.Stat(filepath.Join(dir, "access.json.20261209-000100.gz")); err != nil {
		t.Fatalf("expected rotated gz file: %v", err)
	}
}
