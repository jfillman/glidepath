package onboarding

import (
	"strings"
	"testing"
)

func TestRunNameFitsAndKeepsTheHash(t *testing.T) {
	h := KeyHash("a", "1", "k")
	for _, app := range []string{"shop", strings.Repeat("a-", 40), strings.Repeat("x", 63)} {
		n := RunName(app, h)
		if len(n) > 63 || !strings.HasSuffix(n, "-"+h[:8]) || !strings.HasPrefix(n, "resync-") || strings.Contains(n, "--") {
			t.Errorf("RunName(%q) = %q", app, n)
		}
	}
	if RunName("shop", KeyHash("shop", "1", "k")) == RunName("shop", KeyHash("shop", "2", "k")) {
		t.Error("two versions share a run name")
	}
}

func TestVersionLabels(t *testing.T) {
	for v, ok := range map[string]bool{"0.16.0": true, "2026-11-28": true, "v1.2.3+build.5": true, "0.16.0-2": true,
		"": false, "-x": false, "a/b": false, "a b": false, "a;b": false, "$(x)": false, "a\nb": false, strings.Repeat("a", 65): false} {
		if VersionRE.MatchString(v) != ok {
			t.Errorf("%q: want %v", v, ok)
		}
	}
	if Stamp("0.16.0") != "# glidepath-resync: 0.16.0" {
		t.Error(Stamp("0.16.0"))
	}
}
