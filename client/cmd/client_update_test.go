package cmd

import (
	"bytes"
	"encoding/json"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestClientUpdateStatusJSONContract(t *testing.T) {
	out := clientUpdateStatusOutput{
		Supported:       true,
		CurrentVersion:  "1.0.0",
		LatestVersion:   "1.2.0",
		UpdateAvailable: true,
		Required:        false,
		Installing:      false,
		Error:           "",
	}
	data, err := json.Marshal(out)
	require.NoError(t, err)
	assert.JSONEq(t,
		`{"supported":true,"current_version":"1.0.0","latest_version":"1.2.0","update_available":true,"required":false,"installing":false,"error":""}`,
		string(data))
	assert.Contains(t, string(data), `"error":""`, "empty fields must be present")
}

func TestClientUpdateInstallJSONContract(t *testing.T) {
	out := clientUpdateInstallOutput{
		OK:             true,
		Installing:     true,
		CurrentVersion: "1.0.0",
		LatestVersion:  "1.2.0",
		Message:        "started",
		Error:          "",
	}
	data, err := json.Marshal(out)
	require.NoError(t, err)
	assert.JSONEq(t,
		`{"ok":true,"installing":true,"current_version":"1.0.0","latest_version":"1.2.0","message":"started","error":""}`,
		string(data))
	assert.Contains(t, string(data), `"error":""`, "empty fields must be present")
}

func TestClientUpdateStatusPrintsJSON(t *testing.T) {
	origJSON := clientUpdateJSON
	t.Cleanup(func() { clientUpdateJSON = origJSON })
	clientUpdateJSON = true

	var buf bytes.Buffer
	cmd := clientUpdateStatusCmd
	cmd.SetOut(&buf)
	t.Cleanup(func() { cmd.SetOut(nil) })

	err := printClientUpdateStatus(cmd, clientUpdateStatusOutput{
		Supported: true, CurrentVersion: "1.0.0", LatestVersion: "1.2.0",
		UpdateAvailable: true, Required: true, Installing: false, Error: "offline",
	})
	require.NoError(t, err)
	assert.JSONEq(t,
		`{"supported":true,"current_version":"1.0.0","latest_version":"1.2.0","update_available":true,"required":true,"installing":false,"error":"offline"}`,
		buf.String())
}
