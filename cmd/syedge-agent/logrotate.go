package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/xiaoguan521/edgetraffic-os/internal/agent/conn"
	"github.com/xiaoguan521/edgetraffic-os/internal/agent/logrotate"
	"github.com/xiaoguan521/edgetraffic-os/internal/brand"
	"github.com/xiaoguan521/edgetraffic-os/internal/layout"
)

type rotateLogsOptions struct {
	prefix   string
	dir      string
	mode     string
	keep     int
	maxMB    int64
	interval time.Duration
}

func parseRotateLogsOptions(args []string, getenv func(string) string, out io.Writer) (rotateLogsOptions, error) {
	if getenv == nil {
		getenv = os.Getenv
	}
	defPrefix := strings.TrimSpace(getenv(brand.Env("PREFIX")))
	if defPrefix == "" {
		defPrefix = layout.DefaultSystemRoot()
	}
	defMode := strings.TrimSpace(getenv(brand.Env("LOG_ROTATE")))
	if defMode == "" {
		defMode = "daily"
	}
	defKeep := 14
	if raw := strings.TrimSpace(getenv(brand.Env("LOG_KEEP"))); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil {
			return rotateLogsOptions{}, fmt.Errorf("%s=%q: 必须是非负整数", brand.Env("LOG_KEEP"), raw)
		}
		defKeep = n
	}
	var defMaxMB int64 = 256
	if raw := strings.TrimSpace(getenv(brand.Env("LOG_MAX_MB"))); raw != "" {
		n, err := strconv.ParseInt(raw, 10, 64)
		if err != nil {
			return rotateLogsOptions{}, fmt.Errorf("%s=%q: 必须是非负整数", brand.Env("LOG_MAX_MB"), raw)
		}
		defMaxMB = n
	}

	fs := flag.NewFlagSet("rotate-logs", flag.ContinueOnError)
	fs.SetOutput(out)
	var o rotateLogsOptions
	fs.StringVar(&o.prefix, "prefix", defPrefix, "数据面安装根目录（默认读取 "+brand.Env("PREFIX")+"）")
	fs.StringVar(&o.dir, "dir", "", "日志目录（默认 <prefix>/logs）")
	fs.StringVar(&o.mode, "mode", defMode, "轮转模式：daily | size | off（默认读取 "+brand.Env("LOG_ROTATE")+"）")
	fs.IntVar(&o.keep, "keep", defKeep, "每个文件保留的历史归档份数，0 表示不清理（默认读取 "+brand.Env("LOG_KEEP")+"）")
	fs.Int64Var(&o.maxMB, "max-mb", defMaxMB, "单文件达到该大小（MiB）当天也轮转，0 表示不限（默认读取 "+brand.Env("LOG_MAX_MB")+"）")
	fs.DurationVar(&o.interval, "interval", 5*time.Minute, "轮转检查周期")
	if err := fs.Parse(args); err != nil {
		return rotateLogsOptions{}, err
	}
	o.mode = strings.ToLower(strings.TrimSpace(o.mode))
	switch o.mode {
	case "daily", "size", "off":
	default:
		return rotateLogsOptions{}, fmt.Errorf("不支持的轮转模式 %q（仅支持 daily、size、off）", o.mode)
	}
	if o.keep < 0 {
		return rotateLogsOptions{}, fmt.Errorf("keep=%d 不能小于 0", o.keep)
	}
	if o.maxMB < 0 {
		return rotateLogsOptions{}, fmt.Errorf("max-mb=%d 不能小于 0", o.maxMB)
	}
	if o.mode == "size" && o.maxMB == 0 {
		return rotateLogsOptions{}, fmt.Errorf("mode=size 时 max-mb 必须大于 0")
	}
	if o.interval <= 0 {
		return rotateLogsOptions{}, fmt.Errorf("interval 必须大于 0")
	}
	o.prefix = filepath.Clean(o.prefix)
	if o.dir == "" {
		o.dir = filepath.Join(o.prefix, "logs")
	} else {
		o.dir = filepath.Clean(o.dir)
	}
	return o, nil
}

func rotateLogsMain(args []string, out io.Writer) error {
	o, err := parseRotateLogsOptions(args, os.Getenv, out)
	if err != nil {
		return err
	}
	if o.mode == "off" {
		return nil
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	log := slog.New(slog.NewTextHandler(out, &slog.HandlerOptions{Level: slog.LevelInfo}))
	bin := filepath.Join(o.prefix, "sbin", brand.ID())
	errLog := filepath.Join(o.dir, "error.log")
	conf := filepath.Join(o.prefix, "conf", "current", brand.ID()+".conf")
	reopen := func() error {
		// Even -s reopen parses the current configuration before signalling.
		if os.Geteuid() == 0 {
			a := conn.New(conn.Config{StateDir: filepath.Join(o.prefix, "agent")}, log)
			if err := a.CheckRootConfig(conf); err != nil {
				return err
			}
		}
		return exec.CommandContext(ctx, bin, "-p", o.prefix, "-e", errLog, "-c", conf, "-s", "reopen").Run()
	}
	return runRotateLogs(ctx, log, o, reopen, nil)
}

func runRotateLogs(ctx context.Context, log *slog.Logger, o rotateLogsOptions, reopen func() error, now func() time.Time) error {
	if o.mode == "off" {
		return nil
	}
	r := &logrotate.Rotator{
		Dir:          o.dir,
		Keep:         o.keep,
		MaxBytes:     o.maxMB << 20,
		DisableDaily: o.mode == "size",
		Reopen:       reopen,
		Now:          now,
	}
	log.Info("log rotator started", "dir", o.dir, "mode", o.mode, "keep", o.keep, "max_mb", o.maxMB, "interval", o.interval)
	t := time.NewTicker(o.interval)
	defer t.Stop()
	for {
		if n, err := r.Check(); err != nil {
			log.Warn("log rotation", "err", err)
		} else if n > 0 {
			log.Info("logs rotated", "files", n)
		}
		select {
		case <-ctx.Done():
			return nil
		case <-t.C:
		}
	}
}
