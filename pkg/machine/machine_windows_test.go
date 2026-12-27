//go:build windows

package machine

import (
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	winio "github.com/Microsoft/go-winio"
	"github.com/stretchr/testify/require"
	"go.podman.io/podman/v6/pkg/machine/define"
)

func testNamedPipe(t *testing.T) (string, func() error) {
	t.Helper()

	pipeName := fmt.Sprintf("podman-machine-test-%d", os.Getpid())
	listener, err := winio.ListenPipe(`\\.\pipe\`+pipeName, nil)
	require.NoError(t, err)
	t.Cleanup(func() { _ = listener.Close() })
	return pipeName, listener.Close
}

func TestCleanupStaleGVProxyFailsWithoutPIDFile(t *testing.T) {
	dir, err := os.MkdirTemp("", "pm")
	require.NoError(t, err)
	t.Cleanup(func() { _ = os.RemoveAll(dir) })

	socket := &define.VMFile{Path: filepath.Join(dir, "api.sock")}
	listener, err := net.Listen("unix", socket.GetPath())
	require.NoError(t, err)
	t.Cleanup(func() { _ = listener.Close() })

	pidFile := define.VMFile{Path: filepath.Join(dir, "missing.pid")}
	err = CleanupStaleGVProxy(socket, pidFile)
	require.ErrorContains(t, err, "reading gvproxy PID file")
}

func TestCleanupStaleGVProxyIgnoresUnrelatedPipe(t *testing.T) {
	pipeName, _ := testNamedPipe(t)
	socket := &define.VMFile{Path: filepath.Join(t.TempDir(), "missing.sock")}
	pidFile := define.VMFile{Path: filepath.Join(t.TempDir(), "missing.pid")}
	require.NoError(t, CleanupStaleGVProxy(socket, pidFile))
	require.False(t, PipeNameAvailable(pipeName, 0))
}

func TestWindowsForwardingEndpointsSocketOnly(t *testing.T) {
	socket := &define.VMFile{Path: filepath.Join(t.TempDir(), "api.sock")}
	endpoints, primary, state, err := WindowsForwardingEndpoints(define.WindowsPipeConfig{}, "test", socket)
	require.NoError(t, err)
	require.Len(t, endpoints, 1)
	require.Contains(t, endpoints[0], "unix://")
	require.Equal(t, socket.GetPath(), primary)
	require.Equal(t, MachineSocketOnly, state)
}

func TestWindowsForwardingEndpointsPrivateConflict(t *testing.T) {
	pipeName, _ := testNamedPipe(t)
	socket := &define.VMFile{Path: filepath.Join(t.TempDir(), "api.sock")}
	cfg := define.WindowsPipeConfig{NamedPipe: true, NamedPipeName: pipeName}
	_, _, _, err := WindowsForwardingEndpoints(cfg, "test", socket)
	require.ErrorContains(t, err, "is in use")
}

// CreateNewItemWithPowerShell creates a new item using PowerShell.
// It's an helper to easily create junctions on Windows (as well as other file types).
// It constructs a PowerShell command to create a new item at the specified path with the given item type.
// If a target is provided, it includes it in the command.
//
// Parameters:
//   - t: The testing.T instance.
//   - path: The path where the new item will be created.
//   - itemType: The type of the item to be created (e.g., "File", "SymbolicLink", "Junction").
//   - target: The target for the new item, if applicable.
func CreateNewItemWithPowerShell(t *testing.T, path string, itemType string, target string) {
	var pwshCmd, pwshPath string
	// Look for Powershell 7 first as it allow Symlink creation for non-admins too
	pwshPath, err := exec.LookPath("pwsh.exe")
	if err != nil {
		// Use Powershell 5 that is always present
		pwshPath = "powershell.exe"
	}
	pwshCmd = "New-Item -Path " + path + " -ItemType " + itemType
	if target != "" {
		pwshCmd += " -Target " + target
	}
	cmd := exec.Command(pwshPath, "-Command", pwshCmd)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	err = cmd.Run()
	require.NoError(t, err)
}
