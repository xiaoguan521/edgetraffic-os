package conn

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	agentv1 "github.com/xiaoguan521/edgetraffic-os/api/gen/agent/v1"

	"github.com/xiaoguan521/edgetraffic-os/internal/agent/apply"
	"github.com/xiaoguan521/edgetraffic-os/internal/brand"
	"github.com/xiaoguan521/edgetraffic-os/internal/pkg/configbundle"
	"github.com/xiaoguan521/edgetraffic-os/internal/render"
)

func TestRootConfigOnContainerUpgrade(t *testing.T) {
	for _, tc := range []struct {
		name, policy, mutation string
		wantOK                 bool
	}{
		{"approved", `{"allow_root_master":true}`, "", true},
		{"not declared", `{}`, "", false},
		{"not approved for root", `{"allow_root_master":false}`, "", false},
		{"malformed marker", `{"allow_root_master":`, "", false},
		{"approval lost", `{"allow_root_master":true}`, "missing approval", false},
		{"approval symlink", `{"allow_root_master":true}`, "link approval", false},
		{"null approval", `{"allow_root_master":true}`, "null approval", false},
		{"approval damaged", `{"allow_root_master":true}`, "corrupt approval", false},
		{"approval mismatch", `{"allow_root_master":true}`, "other digest", false},
		{"changed config", `{"allow_root_master":true}`, "changed", false},
		{"missing marker", `{"allow_root_master":true}`, "missing marker", false},
		{"missing manifest", `{"allow_root_master":true}`, "missing manifest", false},
		{"marker symlink", `{"allow_root_master":true}`, "symlink", false},
		{"managed", "", "", true},
		{"standalone edits", "", "standalone", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			state, conf := t.TempDir(), t.TempDir()
			rev := "r000025"
			if tc.mutation == "standalone" {
				rev = render.BaselineRevision
			}
			files := map[string][]byte{brand.ConfName(): []byte("events {}")}
			if tc.policy != "" {
				files[configbundle.LegacyMarker] = []byte(tc.policy)
			}
			b := render.Repack(rev, files)
			dir := filepath.Join(conf, "releases", rev)
			must := func(err error) {
				t.Helper()
				if err != nil {
					t.Fatal(err)
				}
			}
			must(b.WriteDir(dir))
			must(os.Symlink(filepath.Join("releases", rev), filepath.Join(conf, "current")))
			a := New(Config{StateDir: state, Apply: apply.Config{ConfRoot: conf}}, nil)
			marker := filepath.Join(dir, configbundle.LegacyMarker)
			if tc.mutation != "missing approval" && tc.mutation != "standalone" {
				must(a.recordApproved(rev, b.Manifest.Digest))
			}
			switch tc.mutation {
			case "missing approval":
				a.recordCurrentApproved()
				if a.approvedDigest(rev) != "" {
					t.Fatal("reconnect must not manufacture approval for a native bundle")
				}
			case "link approval":
				must(os.Rename(a.path("approved.json"), a.path("other")))
				must(os.Symlink("other", a.path("approved.json")))
			case "null approval":
				must(os.WriteFile(a.path("approved.json"), []byte("null"), 0o600))
			case "corrupt approval":
				must(os.WriteFile(a.path("approved.json"), []byte("{"), 0o600))
			case "other digest":
				must(a.recordApproved(rev, "sha256:other"))
			case "changed", "standalone":
				must(os.WriteFile(filepath.Join(dir, brand.ConfName()), []byte("events { }"), 0o600))
			case "missing marker":
				must(os.Remove(marker))
			case "missing manifest":
				must(os.Remove(filepath.Join(dir, render.ManifestName)))
			case "symlink":
				must(os.Rename(marker, filepath.Join(state, "other")))
				must(os.Symlink(filepath.Join(state, "other"), marker))
			}
			for _, path := range []string{filepath.Join(conf, "current"), dir} {
				err := a.CheckRootConfig(filepath.Join(path, brand.ConfName()))
				if (err == nil) != tc.wantOK {
					t.Fatalf("%s: wantOK %v, got %v", path, tc.wantOK, err)
				}
			}
		})
	}
}

func TestRootCommandsRespectApprovalAfterDrift(t *testing.T) {
	e := newApprovedEnv(t)
	e.a.C.Apply.RootMaster = true
	e.a.applier.C.RootMaster = true
	e.forgeSelfConsistent("r000002")
	for _, msg := range []*agentv1.ServerMessage{
		{Body: &agentv1.ServerMessage_Probe{Probe: &agentv1.Probe{RevisionId: "r000002"}}},
		{Body: &agentv1.ServerMessage_Probe{Probe: &agentv1.Probe{RevisionId: "../current"}}},
		{Body: &agentv1.ServerMessage_Signal{Signal: &agentv1.Signal{Kind: agentv1.Signal_REOPEN}}},
		{Body: &agentv1.ServerMessage_Upgrade{Upgrade: &agentv1.UpgradeDataplane{Action: agentv1.UpgradeDataplane_START, Version: "1.2.3"}}},
	} {
		if r := e.exec(msg); r.Status != agentv1.CommandResult_REJECTED || !strings.Contains(r.Message, "root configuration") {
			t.Errorf("expected root configuration refusal for %T, got %+v", msg.Body, r)
		}
	}

	// A failed switch must not feed the previous, drifted files to a root reload.
	script := "#!/bin/sh\nif [ \"$1\" = reload ]; then readlink '" + e.confRoot + "/current' >> \"$0.calls\"; exit 1; fi\n"
	if err := os.WriteFile(e.wrapper, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	if r := e.rollback("r000001"); r.Status == agentv1.CommandResult_APPLIED {
		t.Fatalf("expected a reload failure: %+v", r)
	}
	b, err := os.ReadFile(e.wrapper + ".calls")
	if err != nil || strings.TrimSpace(string(b)) != "releases/r000001" {
		t.Fatalf("unexpected root reload attempts: %q, %v", b, err)
	}
}
