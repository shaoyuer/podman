package vmconfigs

import (
	"go.podman.io/podman/v6/pkg/machine/define"
	"go.podman.io/podman/v6/pkg/machine/env"
)

func getPipe(mc *MachineConfig) *define.VMFile {
	cfg := mc.WindowsPipeConfig()
	if !cfg.NamedPipe {
		return nil
	}
	pipeName := cfg.EffectiveName(env.WithPodmanPrefix(mc.Name))
	return &define.VMFile{Path: `\\.\pipe\` + pipeName}
}
