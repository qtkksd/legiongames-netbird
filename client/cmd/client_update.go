package cmd

import (
	"context"
	"encoding/json"
	"fmt"
	"runtime"

	"github.com/spf13/cobra"

	"github.com/netbirdio/netbird/client/internal"
	"github.com/netbirdio/netbird/client/proto"
	"github.com/netbirdio/netbird/version"
)

type clientUpdateStatusOutput struct {
	Supported       bool   `json:"supported"`
	CurrentVersion  string `json:"current_version"`
	LatestVersion   string `json:"latest_version"`
	UpdateAvailable bool   `json:"update_available"`
	Required        bool   `json:"required"`
	Installing      bool   `json:"installing"`
	Error           string `json:"error"`
}

type clientUpdateInstallOutput struct {
	OK             bool   `json:"ok"`
	Installing     bool   `json:"installing"`
	CurrentVersion string `json:"current_version"`
	LatestVersion  string `json:"latest_version"`
	Message        string `json:"message"`
	Error          string `json:"error"`
}

var (
	clientUpdateJSON bool

	clientUpdateCmd = &cobra.Command{
		Use:   "client-update",
		Short: "Check for and install NetBird client updates",
		Long:  "Check for and install NetBird client updates through the daemon. Installation only runs when explicitly triggered.",
	}

	clientUpdateStatusCmd = &cobra.Command{
		Use:   "status",
		Short: "Show client update status",
		RunE:  clientUpdateStatusFunc,
	}

	clientUpdateInstallCmd = &cobra.Command{
		Use:   "install",
		Short: "Install the latest NetBird client update",
		RunE:  clientUpdateInstallFunc,
	}
)

func init() {
	clientUpdateStatusCmd.Flags().BoolVar(&clientUpdateJSON, "json", false, "print JSON output")
	clientUpdateInstallCmd.Flags().BoolVar(&clientUpdateJSON, "json", false, "print JSON output")
	clientUpdateCmd.AddCommand(clientUpdateStatusCmd, clientUpdateInstallCmd)
	rootCmd.AddCommand(clientUpdateCmd)
}

func clientUpdateContext(cmd *cobra.Command) context.Context {
	ctx := cmd.Context()
	if ctx == nil {
		ctx = context.Background()
	}
	return internal.CtxInitState(ctx)
}

func localPlatformUpdateSupported() bool {
	switch runtime.GOOS {
	case "linux", "windows", "darwin":
		return true
	default:
		return false
	}
}

func writeClientUpdateJSON(cmd *cobra.Command, v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	_, err = fmt.Fprintln(cmd.OutOrStdout(), string(data))
	return err
}

func clientUpdateStatusFunc(cmd *cobra.Command, _ []string) error {
	cmd.SetOut(cmd.OutOrStdout())
	ctx := clientUpdateContext(cmd)

	out := clientUpdateStatusOutput{
		Supported:      localPlatformUpdateSupported(),
		CurrentVersion: version.NetbirdVersion(),
	}

	conn, err := DialClientGRPCServer(ctx, daemonAddr)
	if err != nil {
		out.Error = err.Error()
		return printClientUpdateStatus(cmd, out)
	}
	defer func() { _ = conn.Close() }()

	resp, err := proto.NewDaemonServiceClient(conn).ClientUpdateStatus(ctx, &proto.ClientUpdateStatusRequest{})
	if err != nil {
		out.Error = err.Error()
		return printClientUpdateStatus(cmd, out)
	}

	out.Supported = resp.GetSupported()
	out.CurrentVersion = resp.GetCurrentVersion()
	out.LatestVersion = resp.GetLatestVersion()
	out.UpdateAvailable = resp.GetUpdateAvailable()
	out.Required = resp.GetRequired()
	out.Installing = resp.GetInstalling()
	out.Error = resp.GetError()
	return printClientUpdateStatus(cmd, out)
}

func printClientUpdateStatus(cmd *cobra.Command, out clientUpdateStatusOutput) error {
	if clientUpdateJSON {
		return writeClientUpdateJSON(cmd, out)
	}
	cmd.Printf("Supported: %t\n", out.Supported)
	cmd.Printf("Current version: %s\n", out.CurrentVersion)
	cmd.Printf("Latest version: %s\n", out.LatestVersion)
	cmd.Printf("Update available: %t\n", out.UpdateAvailable)
	cmd.Printf("Required: %t\n", out.Required)
	cmd.Printf("Installing: %t\n", out.Installing)
	if out.Error != "" {
		cmd.Printf("Error: %s\n", out.Error)
	}
	return nil
}

func clientUpdateInstallFunc(cmd *cobra.Command, _ []string) error {
	cmd.SetOut(cmd.OutOrStdout())
	ctx := clientUpdateContext(cmd)

	out := clientUpdateInstallOutput{
		CurrentVersion: version.NetbirdVersion(),
	}

	fail := func() error {
		if err := printClientUpdateInstall(cmd, out); err != nil {
			return err
		}
		if clientUpdateJSON {
			return errOutputAlreadyReported
		}
		if out.Error != "" {
			return fmt.Errorf("%s", out.Error)
		}
		return fmt.Errorf("client update failed")
	}

	conn, err := DialClientGRPCServer(ctx, daemonAddr)
	if err != nil {
		out.Error = err.Error()
		return fail()
	}
	defer func() { _ = conn.Close() }()

	resp, err := proto.NewDaemonServiceClient(conn).ClientUpdateInstall(ctx, &proto.ClientUpdateInstallRequest{})
	if err != nil {
		out.Error = err.Error()
		return fail()
	}

	out.OK = resp.GetOk()
	out.Installing = resp.GetInstalling()
	out.CurrentVersion = resp.GetCurrentVersion()
	out.LatestVersion = resp.GetLatestVersion()
	out.Message = resp.GetMessage()
	out.Error = resp.GetError()
	if !out.OK {
		if out.Error == "" {
			out.Error = "client update failed"
		}
	}
	if err := printClientUpdateInstall(cmd, out); err != nil {
		return err
	}
	if !out.OK {
		if clientUpdateJSON {
			return errOutputAlreadyReported
		}
		return fmt.Errorf("%s", out.Error)
	}
	return nil
}

func printClientUpdateInstall(cmd *cobra.Command, out clientUpdateInstallOutput) error {
	if clientUpdateJSON {
		return writeClientUpdateJSON(cmd, out)
	}
	if out.OK {
		cmd.Printf("OK: %t\n", out.OK)
		cmd.Printf("Installing: %t\n", out.Installing)
		cmd.Printf("Current version: %s\n", out.CurrentVersion)
		cmd.Printf("Latest version: %s\n", out.LatestVersion)
		if out.Message != "" {
			cmd.Printf("Message: %s\n", out.Message)
		}
		return nil
	}
	cmd.Printf("OK: %t\n", out.OK)
	cmd.Printf("Error: %s\n", out.Error)
	return nil
}
