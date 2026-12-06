package main

// hyperVHost is what the Hyper-V module leaves on a computer (ADR-0099 section 1b.8): the runner's task, its files in
// %ProgramFiles%\EasyRMM\HyperV, the journal and the holds under HKLM\SOFTWARE\EasyRMM\HyperV, and any revert task.
type hyperVHost interface {
	// OpenOperations says how many journal entries are not ended: starting, running or interrupted.
	OpenOperations() (int, error)
	// Remove deletes the tasks, the files, the journal and the holds.
	Remove() error
}

// newHyperVHost is the computer's own; the tests replace it.
var newHyperVHost = platformHyperVHost

// removeHyperV applies the uninstall rule: while any journal entry is open the runner, its task, the journal and the holds stay, so a
// restart or a person can still find the operation (the runner removes them itself once the agent is gone and nothing is open);
// otherwise everything goes. It reports whether it kept them. A computer without Hyper-V has nothing to remove. A journal that cannot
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
