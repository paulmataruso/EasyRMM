package main

// hyperVHost is what a module that runs something on the computer leaves on it (ADR-0099 section 1b.8; winmod/hostrun): a task, its files
// in %ProgramFiles%\EasyRMM\<root>, and a journal under HKLM\SOFTWARE\EasyRMM\<root>. Hyper-V is the root HyperV (the runner's task, the
// journal and the holds); a keep-or-revert change is the root Change; a CA restore the root CA.
type hyperVHost interface {
	// OpenOperations says how many journal entries are not over: starting, running, interrupted, or (a change) arming, armed or reverting.
	OpenOperations() (int, error)
	// Remove deletes the tasks, the files, the journal and the holds.
	Remove() error
}

// newHyperVHost is the computer's own; the tests replace it.
var newHyperVHost = platformHyperVHost

// newHostRunHosts are the computer's other roots, the change record and the CA restore; the tests replace it.
var newHostRunHosts = platformHostRunHosts

// removeHostRun applies the uninstall rule to every root the agent knows: Hyper-V's, the change record's and the CA restore's. A change
// that is armed keeps its task, so the computer still puts it back at its deadline with the agent gone.
func removeHostRun() {
	removeHyperV(newHyperVHost())
	for _, h := range newHostRunHosts() {
		removeHyperV(h)
	}
}

// removeHyperV applies the uninstall rule to one root: while any journal entry is open the runner, its task, the journal and the holds
// stay, so a restart or a person can still find the operation (the runner removes them itself once the agent is gone and nothing is
// open); otherwise everything goes. It reports whether it kept them. A computer without Hyper-V has nothing to remove. A journal that cannot
// be read is kept: nothing is deleted on a doubt.
func removeHyperV(h hyperVHost) (kept bool) {
	if h == nil {
		return false
	}
	open, err := h.OpenOperations()
	if err != nil || open > 0 {
		return true
	}
	return h.Remove() != nil
}
