package define

import (
	"fmt"
	"regexp"
	"strings"
)

const DockerGlobalPipeName = "docker_engine"

// WindowsPipeConfig controls host API transports independently of the guest API.
type WindowsPipeConfig struct {
	NamedPipe           bool
	NamedPipeName       string
	DockerCompatibility bool
}

func DefaultWindowsPipeConfig() WindowsPipeConfig {
	return WindowsPipeConfig{NamedPipe: true}
}

// WindowsPipeOptions distinguishes an omitted option from an explicit false or empty name.
type WindowsPipeOptions struct {
	NamedPipe           *bool
	NamedPipeName       *string
	DockerCompatibility *bool
}

func (o WindowsPipeOptions) Changed() bool {
	return o.NamedPipe != nil || o.NamedPipeName != nil || o.DockerCompatibility != nil
}

func (o WindowsPipeOptions) Apply(c WindowsPipeConfig) (WindowsPipeConfig, error) {
	if o.NamedPipe != nil {
		c.NamedPipe = *o.NamedPipe
	}
	if o.NamedPipeName != nil {
		c.NamedPipeName = *o.NamedPipeName
	}
	if o.DockerCompatibility != nil {
		c.DockerCompatibility = *o.DockerCompatibility
	}
	return c, c.Validate()
}

var windowsPipeNamePattern = regexp.MustCompile(`^[A-Za-z0-9_.-]{1,240}$`)

func (c WindowsPipeConfig) Validate() error {
	name := c.NamedPipeName
	if name == "" {
		return nil
	}
	if strings.EqualFold(name, DockerGlobalPipeName) {
		return fmt.Errorf("named pipe %q is reserved; use --docker-compatibility to enable it", name)
	}
	if !windowsPipeNamePattern.MatchString(name) || strings.HasSuffix(name, ".") {
		return fmt.Errorf("invalid named pipe name %q: use 1–240 ASCII letters, digits, dots, underscores or hyphens (no trailing dot)", name)
	}
	return nil
}

func (c WindowsPipeConfig) EffectiveName(defaultName string) string {
	if c.NamedPipeName != "" {
		return c.NamedPipeName
	}
	return defaultName
}

func SupportsWindowsPipes(vmType VMType) bool {
	return vmType == WSLVirt || vmType == HyperVVirt
}

// WindowsPipePlan contains only the named pipes that should be bound. The
// machine API's Unix socket is independent and is added by each provider.
type WindowsPipePlan struct {
	MachinePipe  string
	DockerGlobal bool
}

// PlanWindowsPipes never probes a disabled endpoint. A busy private pipe is
// an error; the optional Docker alias is best-effort.
func PlanWindowsPipes(c WindowsPipeConfig, defaultName string, available func(name string, global bool) bool) (WindowsPipePlan, error) {
	var plan WindowsPipePlan
	if err := c.Validate(); err != nil {
		return plan, err
	}
	if c.NamedPipe {
		name := c.EffectiveName(defaultName)
		if strings.EqualFold(name, DockerGlobalPipeName) {
			return plan, fmt.Errorf("machine pipe name %q is reserved", name)
		}
		if !available(name, false) {
			return plan, fmt.Errorf("could not start API proxy: named pipe %q is in use", name)
		}
		plan.MachinePipe = name
	}
	if c.DockerCompatibility {
		plan.DockerGlobal = available(DockerGlobalPipeName, true)
	}
	return plan, nil
}
