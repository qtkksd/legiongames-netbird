package server

import (
	"context"

	"github.com/netbirdio/netbird/client/proto"
	"github.com/netbirdio/netbird/version"
)

// ClientUpdateStatus reports update availability without starting anything.
// It is available to any identified local caller so a headless GUI can query
// the privileged daemon.
func (s *Server) ClientUpdateStatus(ctx context.Context, _ *proto.ClientUpdateStatusRequest) (*proto.ClientUpdateStatusResponse, error) {
	s.mutex.Lock()
	mgr := s.updateManager
	s.mutex.Unlock()

	if mgr == nil {
		return &proto.ClientUpdateStatusResponse{
			Supported:      false,
			CurrentVersion: version.NetbirdVersion(),
			Error:          "update manager not available",
		}, nil
	}

	st := mgr.ClientUpdateStatus(ctx)
	return &proto.ClientUpdateStatusResponse{
		Supported:       st.Supported,
		CurrentVersion:  st.CurrentVersion,
		LatestVersion:   st.LatestVersion,
		UpdateAvailable: st.UpdateAvailable,
		Required:        st.Required,
		Installing:      st.Installing,
		Error:           st.Error,
	}, nil
}

// ClientUpdateInstall starts an explicit user-triggered headless update. The
// daemon runs privileged, so an unprivileged local caller can trigger it after
// the user explicitly invokes the CLI or GUI action.
func (s *Server) ClientUpdateInstall(ctx context.Context, _ *proto.ClientUpdateInstallRequest) (*proto.ClientUpdateInstallResponse, error) {
	s.mutex.Lock()
	mgr := s.updateManager
	s.mutex.Unlock()

	if mgr == nil {
		return &proto.ClientUpdateInstallResponse{
			Ok:             false,
			CurrentVersion: version.NetbirdVersion(),
			Error:          "update manager not available",
		}, nil
	}

	res := mgr.ClientUpdateInstall(ctx)
	return &proto.ClientUpdateInstallResponse{
		Ok:             res.OK,
		Installing:     res.Installing,
		CurrentVersion: res.CurrentVersion,
		LatestVersion:  res.LatestVersion,
		Message:        res.Message,
		Error:          res.Error,
	}, nil
}
