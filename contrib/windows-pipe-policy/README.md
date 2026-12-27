# Windows machine named pipe policy patch set

This downstream patch set starts from upstream commit
`61d45a5d1145f3342c53de242be8ea554aa0a2a8`.
It keeps private machine named pipes, the conventional Docker alias and the
host Unix API socket separate for WSL and Hyper-V.

## Compatibility and migration

- Old machine configurations without `WindowsPipe` use the same defaults as
  new machines: private named pipe enabled, conventional Docker alias disabled.
- Stop existing machines before using the patched client. A running proxy does
  not change its listeners until it is restarted.
- No Docker context, `DOCKER_HOST`, Docker Desktop setting, guest socket,
  image store or container data is changed by these new flags.
- The alias is opt-in and best-effort if another process is already listening.
  The Docker-compatible REST API is unchanged.
- A failed private pipe bind is an error. If WSL forwarding fails after boot,
  the newly started distribution is stopped instead of reporting success.
- Stale proxy recovery uses the machine-specific Unix socket and recorded
  proxy state, not an unrelated named pipe. If a partial/crashed proxy no
  longer listens on that socket but still holds the private pipe, startup fails
  rather than terminating a process based on a pipe name alone.

## Build and test

From the checkout on Windows, install the Go version specified in go.mod
and the normal Podman build prerequisites. Run:

```powershell
$tags = 'remote exclude_graphdriver_btrfs containers_image_openpgp'
go test -tags $tags ./pkg/machine/define ./pkg/machine/vmconfigs ./pkg/machine -run '^(TestWindowsPipe|TestWindowsForwarding|TestCleanupStale)'
go test -tags $tags ./pkg/machine/e2e -run '^$'
.\winmake.ps1 podman-remote
.\winmake.ps1 win-gvproxy
```

The e2e test suite requires real Windows machine providers and machine images.
Run the Windows machine API endpoint policy test on each provider using the
existing machine e2e harness. Also test the following states with both WSL
and Hyper-V, with a separate test machine:

| Private pipe | Docker alias | Expected Windows pipe listeners |
| --- | --- | --- |
| on | off | machine-specific pipe |
| off | off | none |
| on | on | machine-specific pipe; docker_engine if available |
| off | on | docker_engine if available |

Test an occupied custom pipe, custom name changes and reset, a failed launch,
and an externally stopped VM. Check `podman machine inspect` for the
`WindowsPipe` policy and nullable `ConnectionInfo.PodmanPipe`, and confirm
that the Unix socket and SSH transport continue to work.

With Docker Desktop running, record `docker context ls` and
`docker context show` before and after starting/stopping a Podman machine
whose Docker alias is disabled. Verify the Docker Desktop context still works
with an explicit `docker --context desktop-linux version`. Do not stop Docker
Desktop or alter its contexts just to perform these checks.

## Portable Windows integration bundle

The downstream branch's Windows GitHub Actions workflow uploads an AMD64
artifact for each successful build. Download its `podman-windows-amd64-pipe-policy-<commit>`
artifact from the run's Artifacts section, extract it into a new directory and
keep all three executables alongside each other:

- `podman.exe` (built from this fork)
- `gvproxy.exe` and `win-sshproxy.exe` (upstream helper release matching go.mod)
- `Test-WindowsPipePolicy.ps1`, `Initialize-DisposableHyperVGuest.ps1`, `README.md`, `manifest.json`, `SHA256SUMS.txt`

The harness verifies the three executable hashes against the manifest when
present. The CI self-test checks real isolated Machine paths and connections,
pipe enumeration and repeat owner identification, default report filtering,
UTF-16LE WSL output decoding, read-only inventory shape, and container state
comparison without creating a VM.
GitHub artifacts are retained for 30 days; downloading may require sign-in.

Run in a **non-elevated PowerShell 7** terminal. No MSI, PATH edit, execution
policy change, `docker context use`, system connection default change or
uninstall is needed.

```powershell
# Read-only provider prerequisites (no temporary VM provisioned):
.\Test-WindowsPipePolicy.ps1 -Provider both

# Exercise both providers sequentially; unsafe/unavailable ones are skipped.
.\Test-WindowsPipePolicy.ps1 -Run -Provider both

# Start with only WSL on a workstation with Docker Desktop running.
.\Test-WindowsPipePolicy.ps1 -Run -Provider wsl

# Optional crash recovery of the uniquely named test VM.
.\Test-WindowsPipePolicy.ps1 -Run -Provider wsl -CrashRecovery
```

Each real provider test downloads a matching machine image if needed and creates
a unique temporary VM/distro (2 CPUs, 2048 MiB, 20 GiB virtual disk by default).
If your Windows temporary directory yields an excessively long Unix socket
path, specify a short, existing writable directory using `-SandboxParent`.
The script creates a new randomly named child directory there.
The machine image, SSH keys, machine configuration, API socket, connections
file and cache use a fresh directory; environment overrides are scoped to the
child processes. No existing VM is stopped or removed. The WSL test does not
enable shared user-mode networking and Hyper-V uses no host-directory mounts.
The host may still perform normal virtualization operations for the new VM.

Hyper-V is skipped unless all matching Podman HVSock registry entries are
persistent and both Network and Events entries already exist. It is also
skipped if another Hyper-V VM is not Off, except the recognized Docker Desktop
VM names. The test does not prepare the host, elevate, change group membership,
or install WSL features. The fork honors `PODMAN_MACHINE_NO_HOST_SETUP=1` to
disable automatic feature installation and elevation. In particular, do not
run `hyperv-prep` against an existing Podman setup just to make this test pass;
use a separate prepared test host if needed. The nested guest workflow below
allows that without preparing the physical workstation.

The default coexistence suite exercises the private-only, no-pipe, occupied
private name, rename, reset-to-default and optional external-stop recovery
cases. It checks the private pipe's server PID and executable and the Podman
API, local Unix socket and explicit isolated SSH connection. The occupied-pipe
case checks the same synthetic listener's server PID before and after the
expected startup failure. Before/after inventories include:

- Docker context/config hashes, protected Docker and configured Podman pipe
  owners, plus the full HVSock service registry **fingerprint** (not its values).
- Local desktop-linux API, only after verifying its context points to a known
  local named pipe. Container IDs, states, start/finish timestamps and restart
  counts are read using explicit local read-only `ps` and `inspect` requests.
- Registered WSL distribution GUID/version and observed running state, and
  Hyper-V VM GUID/state. Names of unrelated distributions/VMs are omitted.
- Existing local Podman machine name, VM identity and state. For already-running
  machines, the harness attempts a read-only container inventory using the
  machine's configured rootful/rootless mode and its known loopback SSH port
  and key through an isolated portable client. No implicit/default or remote
  connection is queried and stopped machines are not started. SSH can activate
  the machine's on-demand API service. The other privilege mode is not queried.

Observations unavailable at baseline are explicit SKIPs; if an observed
inventory changes or becomes unobservable, the test fails. These are sampled
observations, not proof of uninterrupted operation or unchanged container data.
Reading a protected pipe owner opens and immediately closes a client handle,
without sending an API request. If rights prevent obtaining the owner, the
report only compares presence. Concurrent changes by other applications are
reported, not attributed to the test.

The two global-alias-enabled combinations are deliberately skipped on a
coexistence workstation. On a **separate disposable Windows host** only, use:

```powershell
.\Test-WindowsPipePolicy.ps1 -Run -Provider both -TestGlobalAliasOnIsolatedHost
```

This explicitly permits the test VM to claim the real `docker_engine` pipe.
The harness refuses that option if it detects Docker/Podman processes, protected
Docker pipes, existing Podman machine configurations or a reachable Docker
Desktop context. It will never stop Docker Desktop to try to claim the alias.

On successful verification, the temporary VM is removed and its absence is
checked. The temporary directory is removed only after both the test and
cleanup succeed; use `-KeepSandbox` to retain downloaded files for inspection.
If provisioning or cleanup fails, the script retains the sandbox rather than
blindly unregistering a distro, terminating a proxy or deleting an attached
VHD. Cleanup after an interrupted process may require manual inspection.

Reports appear in a new `pipe-policy-report-<id>` directory, or use
`-ReportDirectory <new-directory>`. Schema version 2 includes the commit, check
results, filtered pipe snapshots, observable owner PIDs, VM/container
inventories, hashes (not configuration contents), and bounded diagnostics.
Only the explicitly selected Docker endpoints, configured Podman pipes, and
unique current test names are included in the default `pipes` arrays; an
explicit `-IncludeAllPipes` enables full raw enumeration for local diagnosis.
Inventory command diagnostics omit actual SSH identities, URLs and unrelated
names. Review the report for local paths or other information before sharing. Exit codes: 0 = requested tests passed (or preflight/self-test
completed), 1 = failed assertion or cleanup, 2 = a requested provider was
skipped. Optional global and crash scenarios do not make the default suite
incomplete.

## Hyper-V testing without preparing the physical workstation

Windows requires host-side registry registration for Hyper-V Socket services.
Podman's Hyper-V provider uses these services for networking and guest-ready
notification. There is no supported per-user registration substitute. Do not
reuse another application's service GUID, spoof registry entries, or change
the workstation's HVSock permissions. The normal preflight remains fail-closed.

Use a **dedicated disposable Windows VM** with nested Hyper-V. The outer Windows
host only manages this VM; the inner Windows guest is the actual host for the
Podman Hyper-V VM. The guest's HKEY_LOCAL_MACHINE/group membership are separate
from the physical workstation's. This exercises the real Hyper-V provider and
Windows pipe namespace, not a mock; it does not prove native Hyper-V Podman
coexistence on the outer workstation. For same-namespace coexistence coverage,
a separately prepared test host with Docker Desktop and the necessary persistent
Podman HVSock services is still required.

1. Create a new, dedicated Windows 11 Pro/Enterprise or Windows Server guest.
   Use a valid Windows installation/licence and a local account with admin
   rights for initial setup. Size it to run another VM (for example 4 vCPUs,
   8 GiB RAM and adequate disk space). Do not use the Docker Desktop VM or an
   existing production VM. AMD Ryzen/EPYC nested virtualization requires
   Windows 11/Server 2022 or later on the outer host and VM configuration
   version 9.3 or later; Intel requirements differ. See Microsoft's
   [nested virtualization instructions](https://learn.microsoft.com/en-us/windows-server/virtualization/hyper-v/enable-nested-virtualization).
2. With only the **new guest powered off**, expose its virtualization extensions
   on the outer host. This changes that VM's processor configuration only,
   not the outer host's global Hyper-V settings. Example; replace the name with
   the dedicated VM you created:

       Get-VM -Name 'Podman-HyperV-Test'
       Set-VMProcessor -VMName 'Podman-HyperV-Test' -ExposeVirtualizationExtensions $true

   Start that guest and enable Hyper-V **inside it**. Reboot the guest as
   required, install PowerShell 7 inside it, and ensure internet access for
   the machine image. The test tool does not install features on either host.
3. Copy the complete extracted CI bundle into the guest. Inside the guest,
   from an elevated PowerShell 7 session of the same guest user who will run
   tests, supply the guest's actual computer name (not the outer host name):

       .\Initialize-DisposableHyperVGuest.ps1 -ExpectedComputerName 'PODMAN-TEST' -ConfirmDisposableGuest -WhatIf
       .\Initialize-DisposableHyperVGuest.ps1 -ExpectedComputerName 'PODMAN-TEST' -ConfirmDisposableGuest

   The script verifies guest model, computer name, explicit acknowledgement,
   empty Hyper-V inventory, absence of running Docker/Podman and existing
   machine configurations, and the binary manifest. It invokes
   "podman system hyperv-prep --mounts=0" only inside that guest to prepare
   persistent Network/Events HVSock services and group membership. It never
   removes existing services, enables Windows features or modifies the
   outer workstation. The VM-model check is a guard against accidents, not
   a proof of disposability; never use an important Windows guest.
4. Sign out and back in to the guest so group membership takes effect. In a
   **non-elevated PowerShell 7 terminal inside the guest**, run:

       .\Test-WindowsPipePolicy.ps1 -Provider hyperv -RequireHyperVGuest
       .\Test-WindowsPipePolicy.ps1 -Run -Provider hyperv -RequireHyperVGuest

   The extra guard refuses a non-Hyper-V guest. Once the ordinary test passes,
   on that disposable guest with no Docker/Podman environment you can also
   exercise crash recovery and both global alias combinations:

       .\Test-WindowsPipePolicy.ps1 -Run -Provider hyperv -RequireHyperVGuest -CrashRecovery -TestGlobalAliasOnIsolatedHost

   Keep the guest report separate from the outer workstation's WSL report.
   Delete the disposable guest when no longer needed through your normal
   Hyper-V management workflow. Never run the guest's preparation or reset
   command on the outer host.

The Microsoft [Hyper-V integration service registration documentation](https://learn.microsoft.com/virtualization/hyper-v-on-windows/user-guide/make-integration-service)
explains the host registry requirement, and the
[Podman hyperv-prep manual](https://docs.podman.io/en/latest/markdown/podman-system-hyperv-prep.1.html)
describes the preparation operation.

## Following upstream

Keep main tracking upstream, and work on the patch branch. Export the linear
commits relative to their base:

```bash
git switch fix/windows-machine-pipe-policy
git format-patch 61d45a5d1145f3342c53de242be8ea554aa0a2a8..HEAD
```

After fetching upstream, first preserve the current branch, then rebase:

```bash
git remote add upstream https://github.com/podman-container-tools/podman.git
git fetch upstream
git branch backup/windows-machine-pipe-policy
git rebase upstream/main
```

Skip the remote-add command if upstream already exists. Review conflicts in
the machine lifecycle and API forwarding code, rerun the tests, and use
`git range-diff` against the backup branch to review the refreshed patches.
The fork-only CI workflow, if present, is not required for an upstream
submission. Do not submit this patch without reviewing and testing it.
