package updater

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"path"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/netbirdio/netbird/client/internal/peer"
	"github.com/netbirdio/netbird/client/internal/statemanager"
)

type fakeInstaller struct {
	tempDir string
	targets []string
	runErr  error
}

func (f *fakeInstaller) RunInstallation(_ context.Context, targetVersion string) error {
	f.targets = append(f.targets, targetVersion)
	return f.runErr
}

func (f *fakeInstaller) TempDir() string { return f.tempDir }

func withFakeVersionServer(t *testing.T, versionBody, manifestStatus string, manifestBody string) {
	t.Helper()

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/version":
			_, _ = w.Write([]byte(versionBody))
		case "/manifest.json":
			if manifestStatus == "missing" {
				http.NotFound(w, r)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(manifestBody))
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(srv.Close)

	origVersionURL := clientUpdateVersionURL
	origManifestURL := clientUpdateManifestURL
	origClient := clientUpdateHTTPClient
	clientUpdateVersionURL = srv.URL + "/version"
	clientUpdateManifestURL = srv.URL + "/manifest.json"
	clientUpdateHTTPClient = srv.Client()
	t.Cleanup(func() {
		clientUpdateVersionURL = origVersionURL
		clientUpdateManifestURL = origManifestURL
		clientUpdateHTTPClient = origClient
	})
}

func TestClientUpdateStatus_RequiredAndAvailable(t *testing.T) {
	withFakeVersionServer(t, "1.2.0\n", "ok", `{"version":"1.2.0","min_supported":"1.1.0"}`)

	m := NewManager(context.Background(), peer.NewRecorder(""), statemanager.New(path.Join(t.TempDir(), "state.json")))
	m.currentVersion = "1.0.0"
	m.autoUpdateSupported = func() bool { return true }

	st := m.ClientUpdateStatus(context.Background())
	assert.True(t, st.Supported)
	assert.Equal(t, "1.0.0", st.CurrentVersion)
	assert.Equal(t, "1.2.0", st.LatestVersion)
	assert.True(t, st.UpdateAvailable)
	assert.True(t, st.Required)
	assert.False(t, st.Installing)
	assert.Empty(t, st.Error)
}

func TestClientUpdateStatus_NotRequiredWhenAboveMinSupported(t *testing.T) {
	withFakeVersionServer(t, "1.2.0", "missing", "")

	m := NewManager(context.Background(), peer.NewRecorder(""), statemanager.New(path.Join(t.TempDir(), "state.json")))
	m.currentVersion = "1.2.0"
	m.autoUpdateSupported = func() bool { return true }

	st := m.ClientUpdateStatus(context.Background())
	assert.Empty(t, st.Error, "a missing manifest must not hide a successfully fetched version")
	assert.Equal(t, "1.2.0", st.LatestVersion)
	assert.False(t, st.UpdateAvailable)
	assert.False(t, st.Required)
}

func TestClientUpdateStatus_OfflineReportsError(t *testing.T) {
	origVersionURL := clientUpdateVersionURL
	origManifestURL := clientUpdateManifestURL
	origClient := clientUpdateHTTPClient
	clientUpdateVersionURL = "http://127.0.0.1:1/version"
	clientUpdateManifestURL = "http://127.0.0.1:1/manifest.json"
	clientUpdateHTTPClient = &http.Client{}
	t.Cleanup(func() {
		clientUpdateVersionURL = origVersionURL
		clientUpdateManifestURL = origManifestURL
		clientUpdateHTTPClient = origClient
	})

	m := NewManager(context.Background(), peer.NewRecorder(""), statemanager.New(path.Join(t.TempDir(), "state.json")))
	m.currentVersion = "1.0.0"
	m.autoUpdateSupported = func() bool { return true }

	st := m.ClientUpdateStatus(context.Background())
	assert.True(t, st.Supported)
	assert.Equal(t, "1.0.0", st.CurrentVersion)
	assert.Empty(t, st.LatestVersion)
	assert.NotEmpty(t, st.Error)
}

func TestClientUpdateInstall_SuccessStartsExplicitInstall(t *testing.T) {
	withFakeVersionServer(t, "1.2.0", "ok", `{"min_supported":"1.0.0"}`)

	origNewInstaller := newInstaller
	fake := &fakeInstaller{tempDir: t.TempDir()}
	newInstaller = func() installerRunner { return fake }
	t.Cleanup(func() { newInstaller = origNewInstaller })

	m := NewManager(context.Background(), peer.NewRecorder(""), statemanager.New(path.Join(t.TempDir(), "state.json")))
	m.currentVersion = "1.0.0"
	m.autoUpdateSupported = func() bool { return true }

	res := m.ClientUpdateInstall(context.Background())
	require.True(t, res.OK, "install error: %s", res.Error)
	assert.True(t, res.Installing)
	assert.Equal(t, "1.0.0", res.CurrentVersion)
	assert.Equal(t, "1.2.0", res.LatestVersion)
	assert.Empty(t, res.Error)
	assert.Equal(t, []string{"1.2.0"}, fake.targets)

	st := m.ClientUpdateStatus(context.Background())
	assert.True(t, st.Installing)
}

func TestClientUpdateInstall_FailureIsReportedAndRetryable(t *testing.T) {
	withFakeVersionServer(t, "1.2.0", "ok", `{}`)

	origNewInstaller := newInstaller
	fake := &fakeInstaller{tempDir: t.TempDir(), runErr: errors.New("verification failed")}
	newInstaller = func() installerRunner { return fake }
	t.Cleanup(func() { newInstaller = origNewInstaller })

	m := NewManager(context.Background(), peer.NewRecorder(""), statemanager.New(path.Join(t.TempDir(), "state.json")))
	m.currentVersion = "1.0.0"
	m.autoUpdateSupported = func() bool { return true }

	res := m.ClientUpdateInstall(context.Background())
	assert.False(t, res.OK)
	assert.False(t, res.Installing)
	assert.Contains(t, res.Error, "verification failed")
	assert.Equal(t, "1.2.0", res.LatestVersion)

	st := m.ClientUpdateStatus(context.Background())
	assert.False(t, st.Installing, "a failed install must not leave status stuck as installing")
}

func TestClientUpdateInstall_AlreadyUpToDateDoesNotInstall(t *testing.T) {
	withFakeVersionServer(t, "1.2.0", "ok", `{}`)

	origNewInstaller := newInstaller
	fake := &fakeInstaller{tempDir: t.TempDir()}
	newInstaller = func() installerRunner { return fake }
	t.Cleanup(func() { newInstaller = origNewInstaller })

	m := NewManager(context.Background(), peer.NewRecorder(""), statemanager.New(path.Join(t.TempDir(), "state.json")))
	m.currentVersion = "1.2.0"
	m.autoUpdateSupported = func() bool { return true }

	res := m.ClientUpdateInstall(context.Background())
	assert.True(t, res.OK)
	assert.False(t, res.Installing)
	assert.Contains(t, res.Message, "already up to date")
	assert.Empty(t, fake.targets)
}
