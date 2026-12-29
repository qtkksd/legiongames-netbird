package server

import (
	"context"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/netbirdio/netbird/client/proto"
	"github.com/netbirdio/netbird/version"
)

func TestClientUpdateHandlersWithoutManager(t *testing.T) {
	s := &Server{}

	st, err := s.ClientUpdateStatus(context.Background(), &proto.ClientUpdateStatusRequest{})
	require.NoError(t, err)
	assert.False(t, st.GetSupported())
	assert.Equal(t, version.NetbirdVersion(), st.GetCurrentVersion())
	assert.NotEmpty(t, st.GetError())

	res, err := s.ClientUpdateInstall(context.Background(), &proto.ClientUpdateInstallRequest{})
	require.NoError(t, err)
	assert.False(t, res.GetOk())
	assert.False(t, res.GetInstalling())
	assert.Equal(t, version.NetbirdVersion(), res.GetCurrentVersion())
	assert.NotEmpty(t, res.GetError())
}
