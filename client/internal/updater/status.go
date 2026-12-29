package updater

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	goversion "github.com/hashicorp/go-version"
	log "github.com/sirupsen/logrus"

	"github.com/netbirdio/netbird/version"
)

const (
	latestVersionURL   = "https://pkgs.legiongames.ru/netbird/latest/version"
	versionManifestURL = "https://pkgs.legiongames.ru/netbird/latest/manifest.json"

	maxVersionMetadataSize = 64 * 1024
)

var (
	clientUpdateHTTPClient  = &http.Client{Timeout: 15 * time.Second}
	clientUpdateVersionURL  = latestVersionURL
	clientUpdateManifestURL = versionManifestURL
	clientUpdateUserAgent   = "nb/client"
)

// VersionManifest is the subset of the pkgs manifest needed by the client
// updater. min_supported marks releases that must be installed explicitly.
type VersionManifest struct {
	Version      string `json:"version"`
	MinSupported string `json:"min_supported"`
}

// LatestInfo is the version information fetched from pkgs.
type LatestInfo struct {
	Version      string
	MinSupported string
}

// ClientUpdateStatusResult is the daemon-side update status.
type ClientUpdateStatusResult struct {
	Supported       bool
	CurrentVersion  string
	LatestVersion   string
	UpdateAvailable bool
	Required        bool
	Installing      bool
	Error           string
}

// ClientUpdateInstallResult is the daemon-side result of an explicit install.
type ClientUpdateInstallResult struct {
	OK             bool
	Installing     bool
	CurrentVersion string
	LatestVersion  string
	Message        string
	Error          string
}

func fetchVersionMetadata(ctx context.Context, rawURL, userAgent string) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return nil, fmt.Errorf("create request: %w", err)
	}
	req.Header.Set("User-Agent", userAgent)

	resp, err := clientUpdateHTTPClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer func() {
		if cerr := resp.Body.Close(); cerr != nil {
			log.Debugf("close version metadata response: %v", cerr)
		}
	}()

	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("unexpected HTTP status: %d", resp.StatusCode)
	}

	data, err := io.ReadAll(io.LimitReader(resp.Body, maxVersionMetadataSize+1))
	if err != nil {
		return nil, fmt.Errorf("read response: %w", err)
	}
	if len(data) > maxVersionMetadataSize {
		return nil, fmt.Errorf("version metadata response too large")
	}
	return data, nil
}

func parseVersionText(data []byte) (string, error) {
	text := strings.TrimSpace(string(data))
	if text == "" {
		return "", fmt.Errorf("empty version response")
	}
	if strings.HasPrefix(text, "{") {
		var manifest VersionManifest
		if err := json.Unmarshal([]byte(text), &manifest); err != nil {
			return "", fmt.Errorf("parse version JSON: %w", err)
		}
		text = strings.TrimSpace(manifest.Version)
		if text == "" {
			return "", fmt.Errorf("version missing from JSON response")
		}
	}
	parsed, err := goversion.NewVersion(text)
	if err != nil {
		return "", fmt.Errorf("invalid version %q: %w", text, err)
	}
	return parsed.String(), nil
}

func fetchManifest(ctx context.Context) (*VersionManifest, error) {
	data, err := fetchVersionMetadata(ctx, clientUpdateManifestURL, clientUpdateUserAgent)
	if err != nil {
		return nil, err
	}
	var manifest VersionManifest
	if err := json.Unmarshal(data, &manifest); err != nil {
		return nil, fmt.Errorf("parse manifest: %w", err)
	}
	return &manifest, nil
}

// FetchLatestInfo fetches the latest version from pkgs' version endpoint and,
// when available, the manifest carrying min_supported. Missing manifests are
// not fatal: min_supported is simply empty.
func FetchLatestInfo(ctx context.Context) (LatestInfo, error) {
	var info LatestInfo
	var versionErr error

	if data, err := fetchVersionMetadata(ctx, clientUpdateVersionURL, clientUpdateUserAgent); err != nil {
		versionErr = err
		log.Debugf("failed to fetch latest version: %v", err)
	} else if parsed, err := parseVersionText(data); err != nil {
		versionErr = err
		log.Debugf("failed to parse latest version: %v", err)
	} else {
		info.Version = parsed
		if strings.HasPrefix(strings.TrimSpace(string(data)), "{") {
			var manifest VersionManifest
			if json.Unmarshal(data, &manifest) == nil {
				info.MinSupported = strings.TrimSpace(manifest.MinSupported)
			}
		}
	}

	manifest, manifestErr := fetchManifest(ctx)
	if manifestErr != nil {
		log.Debugf("failed to fetch version manifest: %v", manifestErr)
	} else if manifest != nil {
		if info.Version == "" && strings.TrimSpace(manifest.Version) != "" {
			if parsed, err := goversion.NewVersion(strings.TrimSpace(manifest.Version)); err == nil {
				info.Version = parsed.String()
				versionErr = nil
			}
		}
		if info.MinSupported == "" {
			info.MinSupported = strings.TrimSpace(manifest.MinSupported)
		}
	}

	if info.Version == "" {
		if versionErr == nil {
			versionErr = fmt.Errorf("latest version unavailable")
		}
		return LatestInfo{}, fmt.Errorf("failed to fetch latest version: %w", versionErr)
	}
	if parsed, err := goversion.NewVersion(info.Version); err != nil {
		return LatestInfo{}, fmt.Errorf("invalid latest version %q: %w", info.Version, err)
	} else {
		info.Version = parsed.String()
	}
	return info, nil
}

func versionAvailable(current, latest string) bool {
	if latest == "" || version.IsDevelopmentVersion(current) {
		return false
	}
	currentVer, err := goversion.NewVersion(current)
	if err != nil {
		return false
	}
	latestVer, err := goversion.NewVersion(latest)
	if err != nil {
		return false
	}
	return latestVer.GreaterThan(currentVer)
}

func versionRequired(current, minSupported string) bool {
	if minSupported == "" || version.IsDevelopmentVersion(current) {
		return false
	}
	currentVer, err := goversion.NewVersion(current)
	if err != nil {
		return false
	}
	minVer, err := goversion.NewVersion(minSupported)
	if err != nil {
		return false
	}
	return currentVer.LessThan(minVer)
}

// ClientUpdateStatus reports update status without changing any state. It
// fetches the latest metadata from pkgs so callers can inspect availability
// even when the background loop has not run yet.
func (m *Manager) ClientUpdateStatus(ctx context.Context) ClientUpdateStatusResult {
	m.installMutex.Lock()
	installing := m.installing
	m.installMutex.Unlock()

	result := ClientUpdateStatusResult{
		Supported:      m.autoUpdateSupported(),
		CurrentVersion: m.currentVersion,
		Installing:     installing,
	}

	info, err := FetchLatestInfo(ctx)
	if err != nil {
		result.Error = err.Error()
		return result
	}

	result.LatestVersion = info.Version
	result.UpdateAvailable = versionAvailable(m.currentVersion, info.Version)
	result.Required = versionRequired(m.currentVersion, info.MinSupported)
	return result
}

// ClientUpdateInstall starts an explicit user-triggered installation of the
// latest version available on pkgs. It is never called from the background
// update loop or from management directives.
func (m *Manager) ClientUpdateInstall(ctx context.Context) ClientUpdateInstallResult {
	result := ClientUpdateInstallResult{
		CurrentVersion: m.currentVersion,
	}

	if !m.autoUpdateSupported() {
		result.Error = "auto-update not supported on this platform"
		return result
	}

	info, err := FetchLatestInfo(ctx)
	if err != nil {
		result.Error = err.Error()
		return result
	}
	result.LatestVersion = info.Version

	target, err := goversion.NewVersion(info.Version)
	if err != nil {
		result.Error = fmt.Sprintf("invalid target version %q: %v", info.Version, err)
		return result
	}

	if current, err := goversion.NewVersion(m.currentVersion); err == nil && current.GreaterThanOrEqual(target) {
		result.OK = true
		result.Message = fmt.Sprintf("NetBird is already up to date (%s)", m.currentVersion)
		return result
	}

	if err := m.tryInstall(ctx, target, false); err != nil {
		result.Error = err.Error()
		return result
	}

	result.OK = true
	result.Installing = true
	result.Message = fmt.Sprintf("Update to %s started; NetBird will restart to finish installation", info.Version)
	return result
}
