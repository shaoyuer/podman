package define

import (
	"reflect"
	"testing"
)

func TestWindowsPipePlan(t *testing.T) {
	for _, tt := range []struct {
		name       string
		config     WindowsPipeConfig
		busy       string
		want       WindowsPipePlan
		wantProbes []string
		wantError  bool
	}{
		{
			name: "default private only", config: DefaultWindowsPipeConfig(),
			want: WindowsPipePlan{MachinePipe: "podman-test"}, wantProbes: []string{"podman-test"},
		},
		{
			name: "custom private only", config: WindowsPipeConfig{NamedPipe: true, NamedPipeName: "custom"},
			want: WindowsPipePlan{MachinePipe: "custom"}, wantProbes: []string{"custom"},
		},
		{
			name: "both disabled", config: WindowsPipeConfig{NamedPipeName: "custom"},
		},
		{
			name: "global only", config: WindowsPipeConfig{DockerCompatibility: true},
			want: WindowsPipePlan{DockerGlobal: true}, wantProbes: []string{"docker_engine"},
		},
		{
			name: "global only busy", config: WindowsPipeConfig{DockerCompatibility: true},
			busy: "docker_engine", wantProbes: []string{"docker_engine"},
		},
		{
			name: "both enabled", config: WindowsPipeConfig{NamedPipe: true, DockerCompatibility: true},
			want: WindowsPipePlan{MachinePipe: "podman-test", DockerGlobal: true}, wantProbes: []string{"podman-test", "docker_engine"},
		},
		{
			name: "global busy", config: WindowsPipeConfig{NamedPipe: true, DockerCompatibility: true},
			busy: "docker_engine", want: WindowsPipePlan{MachinePipe: "podman-test"}, wantProbes: []string{"podman-test", "docker_engine"},
		},
		{
			name: "private busy", config: WindowsPipeConfig{NamedPipe: true, NamedPipeName: "custom"},
			busy: "custom", wantProbes: []string{"custom"}, wantError: true,
		},
	} {
		t.Run(tt.name, func(t *testing.T) {
			var probes []string
			got, err := PlanWindowsPipes(tt.config, "podman-test", func(name string, global bool) bool {
				if global != (name == DockerGlobalPipeName) {
					t.Errorf("incorrect global classification for %q", name)
				}
				probes = append(probes, name)
				return name != tt.busy
			})
			if (err != nil) != tt.wantError {
				t.Fatalf("unexpected error result: %v", err)
			}
			if got != tt.want || !reflect.DeepEqual(probes, tt.wantProbes) {
				t.Errorf("got plan %+v, probes %v; want %+v, probes %v", got, probes, tt.want, tt.wantProbes)
			}
		})
	}
}

func TestWindowsPipeOptions(t *testing.T) {
	enabled, disabled := true, false
	name, reset := "custom", ""
	base := DefaultWindowsPipeConfig()
	cfg, err := (WindowsPipeOptions{NamedPipe: &disabled, NamedPipeName: &name}).Apply(base)
	if err != nil || cfg.NamedPipe || cfg.NamedPipeName != name || cfg.DockerCompatibility {
		t.Fatalf("unexpected config: %+v, %v", cfg, err)
	}
	cfg, err = (WindowsPipeOptions{DockerCompatibility: &enabled}).Apply(cfg)
	if err != nil || cfg.NamedPipe || cfg.NamedPipeName != name || !cfg.DockerCompatibility {
		t.Fatalf("unrelated settings changed: %+v, %v", cfg, err)
	}
	cfg, err = (WindowsPipeOptions{NamedPipeName: &reset}).Apply(cfg)
	if err != nil || cfg.EffectiveName("podman-test") != "podman-test" || !cfg.DockerCompatibility {
		t.Fatalf("name reset failed: %+v, %v", cfg, err)
	}
}

func TestWindowsPipeInvalidNames(t *testing.T) {
	for _, name := range []string{"docker_engine", "DOCKER_ENGINE", "docker_engine.", ".", "..", "a/b", `a\b`, "a b", "a:b", "a\n"} {
		t.Run(name, func(t *testing.T) {
			cfg := WindowsPipeConfig{NamedPipe: true, NamedPipeName: name}
			_, err := PlanWindowsPipes(cfg, "podman-test", func(string, bool) bool {
				t.Fatal("invalid name must not cause a pipe probe")
				return false
			})
			if err == nil {
				t.Errorf("accepted invalid name %q", name)
			}
		})
	}
}
