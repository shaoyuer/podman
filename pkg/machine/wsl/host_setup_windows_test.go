package wsl

import (
	"testing"

	"github.com/stretchr/testify/require"
)

func TestNoHostSetup(t *testing.T) {
	t.Setenv("PODMAN_MACHINE_NO_HOST_SETUP", "1")
	require.ErrorContains(t, attemptFeatureInstall(false, false), "automatic WSL feature installation disabled")
}
