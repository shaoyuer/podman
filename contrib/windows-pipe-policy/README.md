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
