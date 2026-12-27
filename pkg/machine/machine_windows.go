//go:build windows

package machine

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"math"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	winio "github.com/Microsoft/go-winio"
	"github.com/sirupsen/logrus"
	"go.podman.io/common/pkg/config"
	"go.podman.io/podman/v6/pkg/machine/define"
	"go.podman.io/podman/v6/pkg/machine/env"
	"go.podman.io/podman/v6/pkg/machine/sockets"
	"go.podman.io/storage/pkg/fileutils"
	"golang.org/x/sys/windows"
)

const (
	NamedPipePrefix = "npipe:////./pipe/"
	GlobalNamedPipe = define.DockerGlobalPipeName
	winSSHProxy     = "win-sshproxy.exe"
	winSSHProxyTid  = "win-sshproxy.tid"
	rootfulSock     = "/run/podman/podman.sock"
	rootlessSock    = "/run/user/1000/podman/podman.sock"

	// machine wait is longer since we must hard fail
	MachineNameWait = 5 * time.Second
	GlobalNameWait  = 250 * time.Millisecond
)

const WM_QUIT = 0x12

type WinProxyOpts struct {
	Name           string
	IdentityPath   string
	Port           int
	RemoteUsername string
	Rootful        bool
	VMType         define.VMType
	Socket         *define.VMFile
	PipeConfig     define.WindowsPipeConfig
}

func GetProcessState(pid int) (active bool, exitCode int) {
	const da = syscall.STANDARD_RIGHTS_READ | syscall.PROCESS_QUERY_INFORMATION | syscall.SYNCHRONIZE
	handle, err := syscall.OpenProcess(da, false, uint32(pid))
	if err != nil {
		logrus.Debugf("Error retrieving process %d: %v", pid, err)
		return false, int(syscall.ERROR_PROC_NOT_FOUND)
	}

	defer syscall.CloseHandle(handle)

	var code uint32
	if err := syscall.GetExitCodeProcess(handle, &code); err != nil {
		logrus.Errorf("Error retrieving process %d exit code: %v", pid, err)
	}
	return code == 259, int(code)
}

func PipeNameAvailable(pipeName string, maxWait time.Duration) bool {
	const interval = 250 * time.Millisecond
	var wait time.Duration
	for {
		err := fileutils.Exists(`\\.\pipe\` + pipeName)
		if errors.Is(err, fs.ErrNotExist) {
			return true
		}
		if wait >= maxWait {
			return false
		}
		time.Sleep(interval)
		wait += interval
	}
}

func WaitPipeExists(pipeName string, retries int, checkFailure func() error) error {
	return waitProxyEndpoint(`\\.\pipe\`+pipeName, retries, checkFailure)
}

func waitProxyEndpoint(path string, retries int, checkFailure func() error) error {
	var err error
	for range retries {
		if fail := checkFailure(); fail != nil {
			return fail
		}
		err = fileutils.Exists(path)
		if err == nil {
			return nil
		}
		time.Sleep(250 * time.Millisecond)
	}
	return err
}

func DialNamedPipe(ctx context.Context, path string) (net.Conn, error) {
	path = strings.ReplaceAll(path, "/", "\\")
	return winio.DialPipeContext(ctx, path)
}

// A machine-specific Unix socket exists independently of named pipe settings.
// A private pipe name can be shared with unrelated software; its existence
// alone is not sufficient evidence that a recorded proxy should be stopped.
func apiSocketListening(socket *define.VMFile) bool {
	conn, err := net.DialTimeout("unix", socket.GetPath(), 250*time.Millisecond)
	if err != nil {
		return false
	}
	_ = conn.Close()
	return true
}

func verifyProxyProcess(pid uint32, executable string) error {
	handle, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	if err != nil {
		return err
	}
	defer windows.CloseHandle(handle)
	buf := make([]uint16, 32768)
	size := uint32(len(buf))
	if err := windows.QueryFullProcessImageName(handle, 0, &buf[0], &size); err != nil {
		return err
	}
	if !strings.EqualFold(filepath.Base(windows.UTF16ToString(buf[:size])), executable) {
		return fmt.Errorf("PID %d does not belong to %s", pid, executable)
	}
	return nil
}

// CleanupStaleGVProxy recovers the host forwarder of an externally stopped VM.
func CleanupStaleGVProxy(socket *define.VMFile, pidFile define.VMFile) error {
	if !apiSocketListening(socket) {
		return nil
	}
	pid, err := pidFile.ReadPIDFrom()
	if err != nil {
		return fmt.Errorf("reading gvproxy PID file while machine API socket is in use: %w", err)
	}
	if pid <= 0 || uint64(pid) > uint64(math.MaxUint32) {
		return fmt.Errorf("invalid gvproxy PID %d", pid)
	}
	if err := verifyProxyProcess(uint32(pid), ForwarderBinaryName+".exe"); err != nil {
		return fmt.Errorf("verifying gvproxy process: %w", err)
	}
	if err := cleanupGVProxy(pid, pidFile); err != nil {
		return err
	}
	if apiSocketListening(socket) {
		return fmt.Errorf("machine API socket %q is still in use", socket.GetPath())
	}
	return nil
}

// CleanupStaleWinProxy recovers the API forwarder of an externally stopped WSL VM.
func CleanupStaleWinProxy(name string, vmtype define.VMType, socket *define.VMFile) error {
	if !apiSocketListening(socket) {
		return nil
	}
	pid, tid, tidFile, err := readWinProxyTid(name, vmtype)
	if err != nil {
		return fmt.Errorf("reading win-sshproxy state while machine API socket is in use: %w", err)
	}
	if pid == 0 || tid == 0 {
		return fmt.Errorf("invalid win-sshproxy state %d:%d", pid, tid)
	}
	if err := verifyProxyProcess(pid, winSSHProxy); err != nil {
		return fmt.Errorf("verifying win-sshproxy process: %w", err)
	}
	if err := stopWinProxy(pid, tid, tidFile); err != nil {
		return err
	}
	if apiSocketListening(socket) {
		return fmt.Errorf("machine API socket %q is still in use", socket.GetPath())
	}
	return nil
}

// WindowsForwardingEndpoints is the common endpoint selection for both WSL
// and Hyper-V. The final endpoint is always the machine Unix socket.
func WindowsForwardingEndpoints(cfg define.WindowsPipeConfig, name string, socket *define.VMFile) ([]string, string, APIForwardingState, error) {
	plan, err := define.PlanWindowsPipes(cfg, env.WithPodmanPrefix(name), func(name string, global bool) bool {
		if global {
			return PipeNameAvailable(name, GlobalNameWait)
		}
		return PipeNameAvailable(name, MachineNameWait)
	})
	if err != nil {
		return nil, "", NoForwarding, err
	}
	hostURL, err := sockets.ToUnixURL(socket)
	if err != nil {
		return nil, "", NoForwarding, err
	}
	var endpoints []string
	primary := socket.GetPath()
	state := MachineSocketOnly
	if plan.MachinePipe != "" {
		primary = NamedPipePrefix + plan.MachinePipe
		endpoints = append(endpoints, primary)
		state = DockerCompatibilityDisabled
		if cfg.DockerCompatibility {
			state = MachineLocal
		}
	}
	if plan.DockerGlobal {
		primary = NamedPipePrefix + GlobalNamedPipe
		endpoints = append(endpoints, primary)
		state = DockerGlobal
	}
	endpoints = append(endpoints, hostURL.String())
	return endpoints, primary, state, nil
}

func LaunchWinProxy(opts WinProxyOpts, noInfo bool) error {
	state, endpoint, err := launchWinProxy(opts)
	if err != nil {
		return fmt.Errorf("starting API forwarding: %w", err)
	}
	WaitAPIAndPrintInfo(state, opts.Name, "", endpoint, noInfo, opts.Rootful)
	return nil
}

func launchWinProxy(opts WinProxyOpts) (APIForwardingState, string, error) {
	endpoints, primary, state, err := WindowsForwardingEndpoints(opts.PipeConfig, opts.Name, opts.Socket)
	if err != nil {
		return NoForwarding, "", err
	}

	cfg, err := config.Default()
	if err != nil {
		return NoForwarding, "", err
	}
	command, err := cfg.FindHelperBinary(winSSHProxy, false)
	if err != nil {
		return NoForwarding, "", err
	}

	stateDir, err := GetWinProxyStateDir(opts.Name, opts.VMType)
	if err != nil {
		return NoForwarding, "", err
	}

	destSock := rootlessSock
	forwardUser := opts.RemoteUsername

	if opts.Rootful {
		destSock = rootfulSock
		forwardUser = "root"
	}

	dest := fmt.Sprintf("ssh://%s@localhost:%d%s", forwardUser, opts.Port, destSock)
	args := []string{opts.Name, stateDir}
	for _, endpoint := range endpoints {
		args = append(args, endpoint, dest, opts.IdentityPath)
	}

	cmd := exec.Command(command, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{
		CreationFlags: windows.DETACHED_PROCESS,
	}
	logrus.Debugf("winssh command: %s %v", command, args)
	if err := cmd.Start(); err != nil {
		return NoForwarding, "", err
	}

	checkFailure := func() error {
		active, exitCode := GetProcessState(cmd.Process.Pid)
		if !active {
			return fmt.Errorf("win-sshproxy.exe failed to start, exit code: %d (see windows event logs)", exitCode)
		}
		return nil
	}
	// Wait for every requested endpoint, including the Unix socket when both
	// named pipes are disabled.
	for _, endpoint := range endpoints {
		if pipe, ok := strings.CutPrefix(endpoint, NamedPipePrefix); ok {
			err = WaitPipeExists(pipe, 80, checkFailure)
		} else {
			err = waitProxyEndpoint(opts.Socket.GetPath(), 80, checkFailure)
		}
		if err != nil {
			_ = cmd.Process.Kill()
			_ = cmd.Wait()
			return NoForwarding, "", err
		}
	}
	_ = cmd.Process.Release()
	return state, primary, nil
}

func StopWinProxy(name string, vmtype define.VMType) error {
	pid, tid, tidFile, err := readWinProxyTid(name, vmtype)
	if err != nil {
		return err
	}
	return stopWinProxy(pid, tid, tidFile)
}

func stopWinProxy(pid, tid uint32, tidFile string) error {
	proc, err := os.FindProcess(int(pid))
	if err != nil {
		//nolint:nilerr
		return nil
	}
	sendQuit(tid)
	_ = waitTimeout(proc, 20*time.Second)
	_ = os.Remove(tidFile)

	return nil
}

func readWinProxyTid(name string, vmtype define.VMType) (uint32, uint32, string, error) {
	stateDir, err := GetWinProxyStateDir(name, vmtype)
	if err != nil {
		return 0, 0, "", err
	}

	tidFile := filepath.Join(stateDir, winSSHProxyTid)
	contents, err := os.ReadFile(tidFile)
	if err != nil {
		return 0, 0, "", err
	}

	var pid, tid uint32
	_, err = fmt.Sscanf(string(contents), "%d:%d", &pid, &tid)
	return pid, tid, tidFile, err
}

func waitTimeout(proc *os.Process, timeout time.Duration) bool {
	done := make(chan bool)
	go func() {
		_, _ = proc.Wait()
		done <- true
	}()
	ret := false
	select {
	case <-time.After(timeout):
		_ = proc.Kill()
		<-done
	case <-done:
		ret = true
		break
	}

	return ret
}

func sendQuit(tid uint32) {
	user32 := syscall.NewLazyDLL("user32.dll")
	postMessage := user32.NewProc("PostThreadMessageW")
	//nolint:dogsled
	_, _, _ = postMessage.Call(uintptr(tid), WM_QUIT, 0, 0)
}

func GetWinProxyStateDir(name string, vmtype define.VMType) (string, error) {
	dir, err := env.GetDataDir(vmtype)
	if err != nil {
		return "", err
	}
	stateDir := filepath.Join(dir, name)
	if err = os.MkdirAll(stateDir, 0o755); err != nil {
		return "", err
	}

	return stateDir, nil
}

func GetEnvSetString(env string, val string) string {
	return fmt.Sprintf("$Env:%s=\"%s\"", env, val)
}
