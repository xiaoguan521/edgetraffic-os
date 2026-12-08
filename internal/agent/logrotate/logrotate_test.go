package logrotate

import (
	"compress/gzip"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
	"time"
)

func TestRotate(t *testing.T) {
	dir := t.TempDir()
	access := filepath.Join(dir, "access.json")
	errlog := filepath.Join(dir, "error.log")
	empty := filepath.Join(dir, "stream.log")
	_ = os.WriteFile(access, []byte(`{"a":1}`+"\n"), 0o644)
	_ = os.WriteFile(errlog, []byte("boom\n"), 0o644)
	_ = os.WriteFile(empty, nil, 0o644)
	reopened := 0
	now := time.Date(2026, 11, 5, 0, 5, 0, 0, time.UTC)
	r := &Rotator{Files: []string{access, errlog, empty, filepath.Join(dir, "missing.log")}, Keep: 2, MaxBytes: 1 << 20,
		Reopen: func() error {
			reopened++
			_ = os.WriteFile(access, nil, 0o644)
			_ = os.WriteFile(errlog, nil, 0o644)
			return nil
		},
		Now: func() time.Time { return now }}

	// 首次检查只记下日期，不轮转（不知道文件属于哪一天）
	if n, err := r.Check(); err != nil || n != 0 || reopened != 0 {
		t.Fatalf("first check: %d %v reopen=%d", n, err, reopened)
	}
	// 跨天：轮转非空文件、压缩、通知数据面重新打开一次
	now = now.Add(24 * time.Hour)
	n, err := r.Check()
	if err != nil || n != 2 || reopened != 1 {
		t.Fatalf("daily rotate: %d %v reopen=%d", n, err, reopened)
	}
	gz := filepath.Join(dir, "access.json.20261106-000500.gz")
	f, err := os.Open(gz)
	if err != nil {
		t.Fatal(err)
	}
	zr, _ := gzip.NewReader(f)
	b, _ := io.ReadAll(zr)
	_ = f.Close()
	if string(b) != `{"a":1}`+"\n" {
		t.Fatalf("rotated content = %q", b)
	}
	if st, _ := os.Stat(empty); st == nil {
		t.Fatal("empty file must stay in place")
	}
	// 同一天内再检查：不轮转
	if n, _ := r.Check(); n != 0 {
		t.Fatal("rotated twice on the same day")
	}
	// 超过大小上限：当天也轮转
	r.MaxBytes = 4
	_ = os.WriteFile(errlog, []byte("0123456789"), 0o644)
	now = now.Add(time.Minute)
	if n, _ := r.Check(); n != 1 {
		t.Fatalf("size rotate: %d", n)
	}
	// 只保留 Keep 份
	for i := 0; i < 3; i++ {
		_ = os.WriteFile(errlog, []byte("0123456789"), 0o644)
		now = now.Add(time.Minute)
		_, _ = r.Check()
	}
	var kept []string
	ents, _ := os.ReadDir(dir)
	for _, e := range ents {
		if strings.HasPrefix(e.Name(), "error.log.") {
			kept = append(kept, e.Name())
		}
	}
	sort.Strings(kept)
	if len(kept) != 2 {
		t.Fatalf("kept %v, want 2", kept)
	}
}

func TestReopenFailureKeepsFiles(t *testing.T) {
	dir := t.TempDir()
	f := filepath.Join(dir, "error.log")
	_ = os.WriteFile(f, []byte("x\n"), 0o644)
	now := time.Date(2026, 11, 5, 23, 0, 0, 0, time.UTC)
	r := &Rotator{Files: []string{f}, Keep: 3, MaxBytes: 1, Reopen: func() error { return os.ErrPermission }, Now: func() time.Time { return now }}
	if _, err := r.Check(); err == nil {
		t.Fatal("reopen failure not reported")
	}
	// 重命名后的文件没有被压缩删除：数据面仍在写它，不能丢
	ents, _ := os.ReadDir(dir)
	for _, e := range ents {
		if strings.HasSuffix(e.Name(), ".gz") {
			t.Fatal("compressed a file the data plane may still be writing")
		}
	}
}

func TestRotateDirDiscovery(t *testing.T) {
	dir := t.TempDir()
	access := filepath.Join(dir, "access.json")
	custom := filepath.Join(dir, "shop.access.log")
	ignored := filepath.Join(dir, "readme.txt")
	link := filepath.Join(dir, "link.log")
	sub := filepath.Join(dir, "sub.log")
	_ = os.WriteFile(access, []byte("{\"a\":1}\n"), 0o644)
	_ = os.WriteFile(custom, []byte("line1\n"), 0o644)
	_ = os.WriteFile(ignored, []byte("keep me\n"), 0o644)
	_ = os.Symlink(custom, link)
	_ = os.Mkdir(sub, 0o755)

	reopened := 0
	now := time.Date(2026, 12, 8, 23, 55, 0, 0, time.UTC)
	r := &Rotator{
		Dir:      dir,
		Keep:     2,
		MaxBytes: 1 << 20,
		Reopen: func() error {
			reopened++
			return nil
		},
		Now: func() time.Time { return now },
	}

	if n, err := r.Check(); err != nil || n != 0 {
		t.Fatalf("first check: n=%d err=%v", n, err)
	}
	now = now.Add(10 * time.Minute) // 跨天到 2026-12-09 00:05
	n, err := r.Check()
	if err != nil || n != 2 || reopened != 1 {
		t.Fatalf("daily dir rotate: n=%d err=%v reopened=%d", n, err, reopened)
	}
	if _, err := os.Stat(filepath.Join(dir, "access.json.20261209-000500.gz")); err != nil {
		t.Fatalf("missing rotated access.json: %v", err)
	}
	if _, err := os.Stat(filepath.Join(dir, "shop.access.log.20261209-000500.gz")); err != nil {
		t.Fatalf("missing rotated shop.access.log: %v", err)
	}
	if _, err := os.Stat(ignored); err != nil {
		t.Fatalf("non-log file should stay untouched: %v", err)
	}
	if fi, err := os.Lstat(link); err != nil || fi.Mode()&os.ModeSymlink == 0 {
		t.Fatalf("symlink should not be rotated: fi=%v err=%v", fi, err)
	}
	if fi, err := os.Stat(sub); err != nil || !fi.IsDir() {
		t.Fatalf("directory should not be rotated: fi=%v err=%v", fi, err)
	}
}

func TestRotateDisableDaily(t *testing.T) {
	dir := t.TempDir()
	f := filepath.Join(dir, "access.json")
	_ = os.WriteFile(f, []byte("small\n"), 0o644)

	now := time.Date(2026, 12, 8, 23, 55, 0, 0, time.UTC)
	r := &Rotator{
		Dir:          dir,
		Keep:         2,
		MaxBytes:     16,
		DisableDaily: true,
		Now:          func() time.Time { return now },
	}
	if n, err := r.Check(); err != nil || n != 0 {
		t.Fatalf("first check: n=%d err=%v", n, err)
	}
	// 跨天但未超过 MaxBytes：不轮转
	now = now.Add(24 * time.Hour)
	if n, err := r.Check(); err != nil || n != 0 {
		t.Fatalf("cross-day with DisableDaily should not rotate: n=%d err=%v", n, err)
	}
	// 超过 MaxBytes：触发轮转
	_ = os.WriteFile(f, []byte("0123456789abcdef0123"), 0o644)
	if n, err := r.Check(); err != nil || n != 1 {
		t.Fatalf("size threshold should rotate: n=%d err=%v", n, err)
	}
}
