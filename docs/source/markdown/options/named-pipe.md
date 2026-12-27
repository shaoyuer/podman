####> This option file is used in:
####>   podman machine init, machine set
#### **--named-pipe**=*true|false*

Expose the machine-specific Windows named pipe. Supported by both the WSL
and Hyper-V providers on Windows. Defaults to `true`.

Setting this to `false` does not disable SSH, the host Unix API socket, or
the guest API. It does not change **--docker-compatibility**. For
**podman machine set**, the machine must be stopped and omitted settings
are preserved.
