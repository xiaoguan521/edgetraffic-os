package conn

import (
	"os"
	"path/filepath"
	"testing"
)

// /etc/machine-id 缺失或为空（容器镜像中常见）时不上报指纹：否则所有这样的机器都得到同一个指纹，被当成同一台主机。
func TestMachineFingerprintEmpty(t *testing.T) {
	d := t.TempDir()
	for _, c := range []struct{ content, want string }{
		{"", ""},
		{"  \n", ""},
		{"0123456789abcdef0123456789abcdef\n", fp([]byte("0123456789abcdef0123456789abcdef"))},
	} {
		p := filepath.Join(d, "machine-id")
		if err := os.WriteFile(p, []byte(c.content), 0o644); err != nil {
			t.Fatal(err)
		}
		if got := fingerprintOf(p); got != c.want {
			t.Errorf("%q: got %q want %q", c.content, got, c.want)
		}
	}
	if got := fingerprintOf(filepath.Join(d, "missing")); got != "" {
		t.Errorf("missing file: %q", got)
	}
}

func TestContainerMachineFingerprint(t *testing.T) {
	p := filepath.Join(t.TempDir(), "machine-id")
	t.Setenv("SYEDGE_MACHINE_ID_FILE", p)
	for _, tc := range []struct{ id, want string }{
		{"00000000000000000000000000000000", ""},
		{"uninitialized", ""},
		{"0123456789abcdef0123456789abcdef", fp([]byte("0123456789abcdef0123456789abcdef"))},
	} {
		if err := os.WriteFile(p, []byte(tc.id+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		if got := machineFingerprint(); got != tc.want {
			t.Fatalf("machine fingerprint got %q, want %q", got, tc.want)
		}
	}
}
