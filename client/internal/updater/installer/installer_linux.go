//go:build linux

package installer

import (
	"context"
	"fmt"
	"io"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"time"

	"github.com/hashicorp/go-multierror"
	goversion "github.com/hashicorp/go-version"
	log "github.com/sirupsen/logrus"

	"github.com/netbirdio/netbird/client/internal/updater/downloader"
	"github.com/netbirdio/netbird/client/internal/updater/reposign"
)

const (
	daemonName    = "netbird"
	updaterBinary = "updater"
	serviceName   = "netbird"

	defaultTempDir       = "/var/lib/netbird/tmp-install"
	defaultServiceBinary = "/usr/bin/netbird"

	linuxRemoteArtifactName = "netbird.bin"
	linuxLocalArtifactName  = "netbird-%s.bin"
	linuxBinaryDownloadURL  = "https://pkgs.legiongames.ru/netbird/latest/linux/%s/%s"

	linuxRestartDelay = 2 * time.Second
)

var (
	binaryExtensions = []string{"bin"}

	// Overridable in tests so unit tests never need root, systemd or network.
	isRoot                  = func() bool { return os.Geteuid() == 0 }
	linuxGoArch             = runtime.GOARCH
	newArtifactVerifier     = func() (artifactVerifier, error) { return reposign.NewArtifactVerify(DefaultSigningKeysBaseURL) }
	downloadArtifactFile    = downloader.DownloadToFile
	verifyBinaryVersionFunc = verifyBinaryVersion
	resolveTargetBinary     = resolveInstallTarget
	scheduleServiceRestart  = defaultScheduleServiceRestart
	resolveExecutable       = os.Executable
	serviceBinaryPath       = defaultServiceBinary
)

type artifactVerifier interface {
	Verify(ctx context.Context, version string, artifactFile string) error
}

var (
	TypeLinux = Type{name: "bin", downloadable: true}
)

func TypeOfInstaller(_ context.Context) Type {
	return TypeLinux
}

// New used by the service.
func New() *Installer {
	return &Installer{tempDir: defaultTempDir}
}

// NewWithDir is used when a temporary directory is supplied explicitly.
func NewWithDir(tempDir string) *Installer {
	return &Installer{tempDir: tempDir}
}

type Installer struct {
	tempDir string
}

func (u *Installer) TempDir() string {
	return u.tempDir
}

func (u *Installer) LogFiles() []string {
	return []string{filepath.Join(u.tempDir, LogFile)}
}

func (u *Installer) CleanUpInstallerFiles() error {
	info, err := os.Stat(u.tempDir)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	if !info.IsDir() {
		return nil
	}

	entries, err := os.ReadDir(u.tempDir)
	if err != nil {
		return err
	}

	var merr *multierror.Error
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		name := entry.Name()
		for _, ext := range binaryExtensions {
			if strings.HasSuffix(strings.ToLower(name), "."+ext) {
				if err := os.Remove(filepath.Join(u.tempDir, name)); err != nil {
					merr = multierror.Append(merr, fmt.Errorf("remove %s: %w", name, err))
				}
				break
			}
		}
	}
	return merr.ErrorOrNil()
}

// Setup is the updater-process entry point on Windows/macOS. Linux replaces
// the binary in the daemon process and schedules the restart directly.
func (u *Installer) Setup(context.Context, bool, string, string) error {
	return fmt.Errorf("unsupported platform")
}

// RunInstallation downloads, verifies and atomically installs the latest Linux
// binary, then schedules a detached service restart. Verification and
// replacement happen before returning, so any failure leaves the old binary
// intact and is reported to the caller. The restart is delayed so the RPC
// response can be flushed before the daemon exits.
func (u *Installer) RunInstallation(ctx context.Context, targetVersion string) (retErr error) {
	resultHandler := NewResultHandler(u.tempDir)
	if err := resultHandler.ClearStaleResult(); err != nil {
		log.Warnf("clear stale installer result: %v", err)
	}
	defer func() {
		var err error
		if retErr == nil {
			err = resultHandler.WriteSuccess()
		} else {
			err = resultHandler.WriteErr(retErr)
		}
		if err != nil {
			log.Errorf("failed to write update result: %v", err)
		}
	}()

	return u.runInstallation(ctx, targetVersion)
}

func (u *Installer) runInstallation(ctx context.Context, targetVersion string) error {
	if !isRoot() {
		return fmt.Errorf("client update installation requires root privileges")
	}

	if err := validateTargetVersion(targetVersion); err != nil {
		return err
	}

	if err := os.MkdirAll(u.tempDir, 0o755); err != nil {
		return fmt.Errorf("create temp dir: %w", err)
	}

	downloadURL, err := linuxBinaryURL()
	if err != nil {
		return err
	}
	localArtifactName, err := linuxLocalArtifactNameForArch()
	if err != nil {
		return err
	}
	log.Infof("downloading Linux update artifact from %s", downloadURL)

	artifactPath := filepath.Join(u.tempDir, localArtifactName)
	if err := downloadArtifactFile(ctx, downloader.DefaultRetryDelay, downloadURL, artifactPath); err != nil {
		return fmt.Errorf("download update artifact: %w", err)
	}

	verifier, err := newArtifactVerifier()
	if err != nil {
		return fmt.Errorf("create artifact verifier: %w", err)
	}
	if err := verifier.Verify(ctx, targetVersion, artifactPath); err != nil {
		return fmt.Errorf("verify update artifact: %w", err)
	}

	if err := os.Chmod(artifactPath, 0o755); err != nil {
		return fmt.Errorf("make update artifact executable: %w", err)
	}

	if err := verifyBinaryVersionFunc(ctx, artifactPath, targetVersion); err != nil {
		return fmt.Errorf("verify update binary: %w", err)
	}

	target, err := resolveTargetBinary()
	if err != nil {
		return fmt.Errorf("resolve install target: %w", err)
	}

	if err := replaceBinaryAtomic(artifactPath, target); err != nil {
		return fmt.Errorf("replace netbird binary: %w", err)
	}
	log.Infof("replaced %s with version %s", target, targetVersion)

	if err := scheduleServiceRestart(linuxRestartDelay); err != nil {
		return fmt.Errorf("schedule service restart: %w", err)
	}
	log.Infof("scheduled NetBird service restart in %s", linuxRestartDelay)
	return nil
}

func linuxArch() (string, error) {
	switch linuxGoArch {
	case "amd64", "arm64":
		return linuxGoArch, nil
	default:
		return "", fmt.Errorf("unsupported Linux architecture for updates: %s", linuxGoArch)
	}
}

func linuxBinaryURL() (string, error) {
	arch, err := linuxArch()
	if err != nil {
		return "", err
	}
	return fmt.Sprintf(linuxBinaryDownloadURL, arch, linuxRemoteArtifactName), nil
}

// linuxLocalArtifactNameForArch returns the local temp filename used for the
// downloaded artifact. reposign looks up the detached signature by the
// artifact's local basename, so it must be arch-specific even though the
// remote URL keeps the shared netbird.bin filename.
func linuxLocalArtifactNameForArch() (string, error) {
	arch, err := linuxArch()
	if err != nil {
		return "", err
	}
	return fmt.Sprintf(linuxLocalArtifactName, arch), nil
}

func resolveInstallTarget() (string, error) {
	if exe, err := resolveExecutable(); err == nil && exe != "" {
		if resolved, rerr := filepath.EvalSymlinks(exe); rerr == nil {
			exe = resolved
		}
		if filepath.Base(exe) == daemonName {
			return exe, nil
		}
	}

	if _, err := os.Stat(serviceBinaryPath); err == nil {
		if resolved, rerr := filepath.EvalSymlinks(serviceBinaryPath); rerr == nil {
			return resolved, nil
		}
		return serviceBinaryPath, nil
	} else {
		return "", fmt.Errorf("service binary %s not found", serviceBinaryPath)
	}
}

func replaceBinaryAtomic(src, dst string) error {
	if filepath.Clean(src) == filepath.Clean(dst) {
		return fmt.Errorf("source and destination are the same file: %s", dst)
	}
	if info, err := os.Stat(dst); err != nil {
		return fmt.Errorf("stat install target: %w", err)
	} else if info.IsDir() {
		return fmt.Errorf("install target is a directory: %s", dst)
	}

	in, err := os.Open(src)
	if err != nil {
		return fmt.Errorf("open downloaded binary: %w", err)
	}
	defer func() {
		if cerr := in.Close(); cerr != nil {
			log.Warnf("close downloaded binary: %v", cerr)
		}
	}()

	dir := filepath.Dir(dst)
	tmp, err := os.CreateTemp(dir, ".netbird-update-*")
	if err != nil {
		return fmt.Errorf("create temp file in %s: %w", dir, err)
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()

	if _, err := io.Copy(tmp, in); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp binary: %w", err)
	}
	if err := tmp.Chmod(0o755); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("chmod temp binary: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp binary: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp binary: %w", err)
	}

	if err := os.Rename(tmpPath, dst); err != nil {
		return fmt.Errorf("rename temp binary over %s: %w", dst, err)
	}
	cleanup = false
	return nil
}

func verifyBinaryVersion(ctx context.Context, binaryPath, expectedVersion string) error {
	expected, err := goversion.NewVersion(expectedVersion)
	if err != nil {
		return fmt.Errorf("invalid expected version %q: %w", expectedVersion, err)
	}

	runCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()

	cmd := exec.CommandContext(runCtx, binaryPath, "version")
	out, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("run version command: %w (output: %s)", err, strings.TrimSpace(string(out)))
	}

	fields := strings.Fields(strings.TrimSpace(string(out)))
	if len(fields) == 0 {
		return fmt.Errorf("downloaded binary returned an empty version")
	}
	actual, err := goversion.NewVersion(fields[0])
	if err != nil {
		return fmt.Errorf("parse downloaded binary version %q: %w", fields[0], err)
	}
	if !actual.Equal(expected) {
		return fmt.Errorf("downloaded binary version %s does not match expected %s", actual.String(), expected.String())
	}
	return nil
}

func defaultScheduleServiceRestart(delay time.Duration) error {
	seconds := int(math.Ceil(delay.Seconds()))
	if seconds < 0 {
		seconds = 0
	}

	if systemctl, err := exec.LookPath("systemctl"); err == nil {
		if systemdRun, err := exec.LookPath("systemd-run"); err == nil {
			unit := fmt.Sprintf("netbird-client-update-restart-%d", os.Getpid())
			cmd := exec.Command(systemdRun,
				"--quiet", "--collect",
				fmt.Sprintf("--on-active=%ds", seconds),
				"--unit="+unit,
				systemctl, "restart", serviceName,
			)
			if out, err := cmd.CombinedOutput(); err == nil {
				return nil
			} else {
				log.Warnf("systemd-run restart scheduling failed, falling back to detached shell: %v (%s)", err, strings.TrimSpace(string(out)))
			}
		}

		script := fmt.Sprintf("sleep %d; exec %s restart %s", seconds, shellQuote(systemctl), shellQuote(serviceName))
		return startDetachedShell(script)
	}

	if servicePath, err := exec.LookPath("service"); err == nil {
		script := fmt.Sprintf("sleep %d; exec %s %s restart", seconds, shellQuote(servicePath), shellQuote(serviceName))
		return startDetachedShell(script)
	}

	netbirdPath, err := exec.LookPath(daemonName)
	if err != nil {
		netbirdPath = defaultServiceBinary
	}
	script := fmt.Sprintf("sleep %d; exec %s service restart", seconds, shellQuote(netbirdPath))
	return startDetachedShell(script)
}

func startDetachedShell(script string) error {
	cmd := exec.Command("/bin/sh", "-c", script)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return err
	}
	if err := cmd.Process.Release(); err != nil {
		log.Warnf("release restart process: %v", err)
	}
	return nil
}

func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", "'\\''") + "'"
}
