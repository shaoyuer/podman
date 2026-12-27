//go:build amd64 || arm64

package machine

import (
	"runtime"

	"github.com/spf13/cobra"
	"go.podman.io/common/pkg/completion"
	"go.podman.io/podman/v6/pkg/machine/define"
)

type windowsPipeFlags struct {
	enabled             bool
	name                string
	dockerCompatibility bool
}

func (f *windowsPipeFlags) register(cmd *cobra.Command) {
	if runtime.GOOS != "windows" {
		return
	}
	cmd.Flags().BoolVar(&f.enabled, "named-pipe", true, "Expose a machine-specific Windows named pipe")
	cmd.Flags().StringVar(&f.name, "named-pipe-name", "", "Override the machine-specific named pipe name")
	cmd.Flags().BoolVar(&f.dockerCompatibility, "docker-compatibility", false, "Attempt to expose the global docker_engine named pipe")
	_ = cmd.RegisterFlagCompletionFunc("named-pipe-name", completion.AutocompleteNone)
}

func (f *windowsPipeFlags) options(cmd *cobra.Command) define.WindowsPipeOptions {
	var opts define.WindowsPipeOptions
	if cmd.Flags().Changed("named-pipe") {
		opts.NamedPipe = &f.enabled
	}
	if cmd.Flags().Changed("named-pipe-name") {
		opts.NamedPipeName = &f.name
	}
	if cmd.Flags().Changed("docker-compatibility") {
		opts.DockerCompatibility = &f.dockerCompatibility
	}
	return opts
}
