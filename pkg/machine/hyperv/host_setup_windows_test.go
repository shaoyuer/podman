package hyperv

import (
	"testing"

	"github.com/stretchr/testify/require"
)

func TestNoHostSetup(t *testing.T) {
	t.Setenv("PODMAN_MACHINE_NO_HOST_SETUP", "1")
	require.ErrorContains(t, launchElevate("test"), "automatic Hyper-V elevation disabled")
}
