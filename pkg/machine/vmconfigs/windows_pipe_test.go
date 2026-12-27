package vmconfigs

import (
	"encoding/json"
	"testing"

	"go.podman.io/podman/v6/pkg/machine/define"
)

func TestWindowsPipeConfigPersistence(t *testing.T) {
	var mc MachineConfig
	if err := json.Unmarshal([]byte(`{"Name":"podman-test"}`), &mc); err != nil {
		t.Fatal(err)
	}
	if got := mc.WindowsPipeConfig(); got != define.DefaultWindowsPipeConfig() {
		t.Fatalf("legacy config default = %+v", got)
	}
	want := define.WindowsPipeConfig{NamedPipe: false, NamedPipeName: "custom", DockerCompatibility: true}
	mc.WindowsPipe = &want
	data, err := json.Marshal(&mc)
	if err != nil {
		t.Fatal(err)
	}
	var decoded MachineConfig
	if err := json.Unmarshal(data, &decoded); err != nil {
		t.Fatal(err)
	}
	if got := decoded.WindowsPipeConfig(); got != want {
		t.Fatalf("round-trip config = %+v, want %+v", got, want)
	}
}
