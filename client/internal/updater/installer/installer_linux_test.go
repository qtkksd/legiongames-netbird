//go:build linux

package installer

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"
)

type fakeVerifier struct {
	err          error
	calls        int
	lastArtifact string
}

func (f *fakeVerifier) Verify(_ context.Context, _ string, artifactFile string) error {
	f.calls++
	f.lastArtifact = filepath.Base(artifactFile)
	return f.err
}

func testInstaller(t *testing.T) (*Installer, string) {
	t.Helper()
	tempDir := t.TempDir()
	return &Installer{tempDir: tempDir}, tempDir
}

func TestTypeOfInstallerLinux(t *testing.T) {
	typ := TypeOfInstaller(context.Background())
	if !typ.Downloadable() {
		t.Fatal("Linux installer must be downloadable")
	}
}

func TestLinuxBinaryURL(t *testing.T) {
	oldArch := linuxGoArch
	t.Cleanup(func() { linuxGoArch = oldArch })

	for _, arch := range []string{"amd64", "arm64"} {
		linuxGoArch = arch
		url, err := linuxBinaryURL()
		if err != nil {
			t.Fatalf("arch %s: %v", arch, err)
		}
		want := "https://pkgs.legiongames.ru/netbird/latest/linux/" + arch + "/netbird.bin"
		if url != want {
			t.Errorf("arch %s: url = %q, want %q", arch, url, want)
		}
	}

	linuxGoArch = "mips"
	if _, err := linuxBinaryURL(); err == nil {
		t.Fatal("unsupported architecture must be rejected")
	}
}

func TestLinuxLocalArtifactNameForArch(t *testing.T) {
	oldArch := linuxGoArch
	t.Cleanup(func() { linuxGoArch = oldArch })

	for _, arch := range []string{"amd64", "arm64"} {
		linuxGoArch = arch
		name, err := linuxLocalArtifactNameForArch()
		if err != nil {
			t.Fatalf("arch %s: %v", arch, err)
		}
		want := "netbird-" + arch + ".bin"
		if name != want {
			t.Errorf("arch %s: local artifact name = %q, want %q", arch, name, want)
		}
	}
}

func TestResolveInstallTarget(t *testing.T) {
	dir := t.TempDir()
	exe := filepath.Join(dir, "netbird")
	if err := os.WriteFile(exe, []byte("exe"), 0o755); err != nil {
		t.Fatal(err)
	}
	other := filepath.Join(dir, "other")
	if err := os.WriteFile(other, []byte("other"), 0o755); err != nil {
		t.Fatal(err)
	}
	serviceDir := t.TempDir()
	serviceBin := filepath.Join(serviceDir, "netbird")
	if err := os.WriteFile(serviceBin, []byte("service"), 0o755); err != nil {
		t.Fatal(err)
	}

	oldResolve := resolveExecutable
	oldService := serviceBinaryPath
	t.Cleanup(func() {
		resolveExecutable = oldResolve
		serviceBinaryPath = oldService
	})

	resolveExecutable = func() (string, error) { return exe, nil }
	serviceBinaryPath = filepath.Join(dir, "missing")
	got, err := resolveInstallTarget()
	if err != nil || got != exe {
		t.Fatalf("current executable not selected: got %q err %v", got, err)
	}

	resolveExecutable = func() (string, error) { return other, nil }
	serviceBinaryPath = serviceBin
	got, err = resolveInstallTarget()
	if err != nil || got != serviceBin {
		t.Fatalf("configured service binary not selected: got %q err %v", got, err)
	}

	resolveExecutable = func() (string, error) { return other, nil }
	serviceBinaryPath = filepath.Join(dir, "missing")
	if _, err := resolveInstallTarget(); err == nil {
		t.Fatal("missing service binary must fail")
	}
}

func TestReplaceBinaryAtomic(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "netbird")
	if err := os.WriteFile(target, []byte("old"), 0o700); err != nil {
		t.Fatal(err)
	}
	src := filepath.Join(dir, "downloaded")
	if err := os.WriteFile(src, []byte("new-binary"), 0o600); err != nil {
		t.Fatal(err)
	}

	if err := replaceBinaryAtomic(src, target); err != nil {
		t.Fatalf("replaceBinaryAtomic: %v", err)
	}

	data, err := os.ReadFile(target)
	if err != nil {
		t.Fatal(err)
	}
	if string(data) != "new-binary" {
		t.Fatalf("target content = %q, want new-binary", string(data))
	}
	info, err := os.Stat(target)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o755 {
		t.Fatalf("target mode = %o, want 0755", info.Mode().Perm())
	}
}

func TestReplaceBinaryAtomicFailureKeepsOldBinary(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "netbird")
	if err := os.WriteFile(target, []byte("old-binary"), 0o755); err != nil {
		t.Fatal(err)
	}

	err := replaceBinaryAtomic(filepath.Join(dir, "missing"), target)
	if err == nil {
		t.Fatal("expected error for missing source")
	}
	data, readErr := os.ReadFile(target)
	if readErr != nil {
		t.Fatal(readErr)
	}
	if string(data) != "old-binary" {
		t.Fatalf("old binary modified on failure: %q", string(data))
	}
}

func runInstallTest(t *testing.T, binaryContent, actualVersion string, verifyErr error) (string, *int, *fakeVerifier, error) {
	t.Helper()
	inst, tempDir := testInstaller(t)
	targetDir := t.TempDir()
	target := filepath.Join(targetDir, "netbird")
	if err := os.WriteFile(target, []byte("old-binary"), 0o755); err != nil {
		t.Fatal(err)
	}

	oldRoot := isRoot
	oldArch := linuxGoArch
	oldVerifier := newArtifactVerifier
	oldDownload := downloadArtifactFile
	oldResolve := resolveTargetBinary
	oldSchedule := scheduleServiceRestart
	t.Cleanup(func() {
		isRoot = oldRoot
		linuxGoArch = oldArch
		newArtifactVerifier = oldVerifier
		downloadArtifactFile = oldDownload
		resolveTargetBinary = oldResolve
		scheduleServiceRestart = oldSchedule
	})

	isRoot = func() bool { return true }
	linuxGoArch = "amd64"
	downloadArtifactFile = func(_ context.Context, _ time.Duration, _, dst string) error {
		return os.WriteFile(dst, []byte(binaryContent), 0o600)
	}
	verifier := &fakeVerifier{err: verifyErr}
	newArtifactVerifier = func() (artifactVerifier, error) { return verifier, nil }
	resolveTargetBinary = func() (string, error) { return target, nil }
	restartCalls := 0
	scheduleServiceRestart = func(time.Duration) error {
		restartCalls++
		return nil
	}

	err := inst.RunInstallation(context.Background(), actualVersion)
	_ = tempDir
	return target, &restartCalls, verifier, err
}

func TestRunInstallationSuccess(t *testing.T) {
	target, restarts, verifier, err := runInstallTest(t, "#!/bin/sh\necho 1.2.0\n", "1.2.0", nil)
	if err != nil {
		t.Fatalf("RunInstallation: %v", err)
	}
	if *restarts != 1 {
		t.Fatalf("restart calls = %d, want 1", *restarts)
	}
	if verifier.lastArtifact != "netbird-amd64.bin" {
		t.Fatalf("verified artifact basename = %q, want netbird-amd64.bin", verifier.lastArtifact)
	}
	data, err := os.ReadFile(target)
	if err != nil {
		t.Fatal(err)
	}
	if string(data) != "#!/bin/sh\necho 1.2.0\n" {
		t.Fatalf("target binary was not replaced: %q", string(data))
	}
}

func TestRunInstallationVerificationFailureKeepsOldBinary(t *testing.T) {
	target, restarts, _, err := runInstallTest(t, "#!/bin/sh\necho 1.2.0\n", "1.2.0", errors.New("bad signature"))
	if err == nil {
		t.Fatal("expected verification error")
	}
	if *restarts != 0 {
		t.Fatalf("restart must not be scheduled on verification failure, calls = %d", *restarts)
	}
	data, readErr := os.ReadFile(target)
	if readErr != nil {
		t.Fatal(readErr)
	}
	if string(data) != "old-binary" {
		t.Fatalf("old binary was modified on verification failure: %q", string(data))
	}
}

func TestRunInstallationVersionMismatchKeepsOldBinary(t *testing.T) {
	target, restarts, _, err := runInstallTest(t, "#!/bin/sh\necho 1.0.0\n", "1.2.0", nil)
	if err == nil {
		t.Fatal("expected version verification error")
	}
	if *restarts != 0 {
		t.Fatalf("restart must not be scheduled on version mismatch, calls = %d", *restarts)
	}
	data, readErr := os.ReadFile(target)
	if readErr != nil {
		t.Fatal(readErr)
	}
	if string(data) != "old-binary" {
		t.Fatalf("old binary was modified on version mismatch: %q", string(data))
	}
}
