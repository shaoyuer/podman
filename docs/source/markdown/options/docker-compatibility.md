####> This option file is used in:
####>   podman machine init, machine set
#### **--docker-compatibility**=*true|false*

Attempt to expose the global Windows Docker API named pipe
`npipe:////./pipe/docker_engine`, independently of the machine-specific pipe.
Defaults to `false`, including existing machines without an explicit setting.
When disabled, Podman does not check or claim the global named pipe.

When enabled, an existing listener on the global pipe takes precedence.
This option controls the conventional host endpoint only; it does not disable
the Docker-compatible REST API on other configured endpoints and does not
modify Docker contexts or environment variables. Supported by WSL and Hyper-V
on Windows. Changes require a stopped machine.
