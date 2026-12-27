package e2e_test

import (
	"context"
	"os/exec"
	"path/filepath"
	"runtime"
	"time"

	jsoniter "github.com/json-iterator/go"
	"github.com/moby/moby/client"
	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"
	. "github.com/onsi/gomega/gexec"
	"go.podman.io/podman/v6/pkg/machine"
)

type windowsPipeSetCommand []string

func (c windowsPipeSetCommand) buildCmd(m *machineTestBuilder) []string {
	cmd := append([]string{"machine", "set"}, c...)
	return append(cmd, m.name)
}

var _ = Describe("Windows machine API endpoint policy", func() {
	It("changes the private pipe and supports Unix-socket-only forwarding", func() {
		if runtime.GOOS != "windows" {
			Skip("Windows named pipes")
		}
		name := randomString()
		pipeName := "podman-test-" + name
		i := new(initMachine)
		session, err := mb.setName(name).setCmd(i.withImage(mb.imagePath)).run()
		Expect(err).ToNot(HaveOccurred())
		Expect(session).To(Exit(0))

		inspect := func() machine.InspectInfo {
			session, err := mb.setCmd(new(inspectMachine)).run()
			Expect(err).ToNot(HaveOccurred())
			Expect(session).To(Exit(0))
			var info []machine.InspectInfo
			Expect(jsoniter.Unmarshal(session.Bytes(), &info)).To(Succeed())
			Expect(info).To(HaveLen(1))
			return info[0]
		}
		run := func(cmd machineCommand) {
			session, err := mb.setCmd(cmd).run()
			Expect(err).ToNot(HaveOccurred())
			Expect(session).To(Exit(0))
		}

		run(windowsPipeSetCommand{"--named-pipe=true", "--named-pipe-name=" + pipeName, "--docker-compatibility=false"})
		run(new(startMachine))
		info := inspect()
		Expect(info.WindowsPipe).ToNot(BeNil())
		Expect(info.WindowsPipe.NamedPipe).To(BeTrue())
		Expect(info.WindowsPipe.DockerCompatibility).To(BeFalse())
		Expect(info.WindowsPipe.NamedPipeName).To(Equal(pipeName))
		Expect(info.ConnectionInfo.PodmanPipe).ToNot(BeNil())
		cli, err := client.New(client.WithHost(NamedPipeProto + filepath.ToSlash(info.ConnectionInfo.PodmanPipe.GetPath())))
		Expect(err).ToNot(HaveOccurred())
		_, err = cli.Ping(context.Background(), client.PingOptions{})
		Expect(err).ToNot(HaveOccurred())
		_ = cli.Close()

		run(new(stopMachine))
		run(windowsPipeSetCommand{"--named-pipe=false"})
		run(new(startMachine))
		info = inspect()
		Expect(info.WindowsPipe.NamedPipe).To(BeFalse())
		Expect(info.WindowsPipe.NamedPipeName).To(Equal(pipeName))
		Expect(info.WindowsPipe.DockerCompatibility).To(BeFalse())
		Expect(info.ConnectionInfo.PodmanPipe).To(BeNil())
		sockPath := info.ConnectionInfo.PodmanSocket.GetPath()
		Eventually(sockPath, 10*time.Second).Should(BeAnExistingFile())
		Expect(exec.Command("curl", "--fail", "--unix-socket", sockPath, "http://d/_ping").Run()).To(Succeed())
		run(new(stopMachine))
	})
})
