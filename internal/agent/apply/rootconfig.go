package apply

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"github.com/xiaoguan521/edgetraffic-os/internal/brand"
	"github.com/xiaoguan521/edgetraffic-os/internal/pkg/configbundle"
	"github.com/xiaoguan521/edgetraffic-os/internal/render"
)

// CheckRootRevision validates the revision ID before resolving a remote test request.
func (a *Applier) CheckRootRevision(rev string) error {
	if !revRe.MatchString(rev) {
		return errors.New("invalid revision id")
	}
	return a.CheckRootConfig(filepath.Join(a.releases(), rev, brand.ConfName()))
}

// CheckRootConfig checks a persisted configuration before a container runs
// even a syntax test as root. No live master exists at first startup. An
// operator may edit the standalone baseline, but a published revision must
// match the separately persisted approval, even if its marker was removed.
func (a *Applier) CheckRootConfig(file string) error {
	if info, err := os.Lstat(file); err != nil {
		return err
	} else if !info.Mode().IsRegular() {
		return errors.New("expected a regular configuration file")
	}
	dir, err := filepath.EvalSymlinks(filepath.Dir(file))
	if err != nil {
		return err
	}
	rev := filepath.Base(dir)
	marker := filepath.Join(dir, configbundle.LegacyMarker)
	_, err = os.Lstat(marker)
	if errors.Is(err, os.ErrNotExist) {
		if rev == render.BaselineRevision || !revRe.MatchString(rev) {
			return nil
		}
	} else if err != nil {
		return err
	}
	if !revRe.MatchString(rev) {
		return errors.New("native configuration outside a revision directory")
	}
	if a.ApprovedLookup == nil {
		return errors.New("no approval store configured")
	}
	want, err := a.ApprovedLookup(rev)
	if err != nil {
		return fmt.Errorf("cannot read approved.json: %w", err)
	}
	if info, err := os.Lstat(filepath.Join(dir, manifestName)); err != nil {
		return err
	} else if !info.Mode().IsRegular() {
		return errors.New("expected a regular manifest")
	}
	m, err := readManifest(dir)
	if err != nil {
		return err
	}
	if m.Revision != rev {
		return errors.New("revision does not match the saved approval")
	}
	if err := verifyDir(dir, m); err != nil {
		return err
	}
	return checkRootApproval(dir, m, want)
}

func checkRootApproval(dir string, m *manifest, want string) error {
	if _, native := m.Files[configbundle.LegacyMarker]; !native && m.Revision == render.BaselineRevision {
		return nil
	}
	if want == "" || m.Digest != want {
		return fmt.Errorf("missing or mismatched approval for %s", m.Revision)
	}
	return checkRootDeclaration(dir, m)
}

// A failed switch can put a locally edited directory back under current.
// Recheck it before asking a root master to parse those files again.
func (a *Applier) reloadPrevious(ctx context.Context) (string, error) {
	if a.C.RootMaster {
		if err := a.CheckRootConfig(filepath.Join(a.link("current"), brand.ConfName())); err != nil {
			return err.Error(), err
		}
	}
	return a.wrapper(ctx, "reload")
}

// On a new deployment, the signed command supplies the approved digest.
// Check the authenticated declaration before invoking the root wrapper.
// switchTo still independently checks the actual running master's UID.
func checkRootDeclaration(dir string, m *manifest) error {
	if _, native := m.Files[configbundle.LegacyMarker]; !native {
		return nil
	}
	raw, err := os.ReadFile(filepath.Join(dir, configbundle.LegacyMarker))
	if err != nil {
		return err
	}
	policy, err := configbundle.ParseLegacyPolicy(raw)
	if err != nil {
		return err
	}
	if !policy.AllowRootMaster {
		return errors.New("native bundle was not approved for root masters")
	}
	return nil
}
