package easypatch

// defaultBootstrapCA is the Linux patching agent's /etc/easypatch/agent.conf.
func defaultBootstrapCA() BootstrapCA { return confBootstrap{path: "/etc/easypatch/agent.conf"} }
