####> This option file is used in:
####>   podman machine init, machine set
#### **--named-pipe-name**=*name*

Override the machine-specific Windows named pipe name. Supply a bare name
without the `\\.\pipe\` prefix, using 1–240 ASCII letters, digits, dots,
underscores or hyphens, with no trailing dot. An empty string restores the
default name derived from the machine name. The name `docker_engine` is
reserved regardless of case.

The name is retained when **--named-pipe=false**. A name already in use
does not replace the process that owns it. Supported by both the WSL and
Hyper-V providers on Windows. Changes require a stopped machine.
