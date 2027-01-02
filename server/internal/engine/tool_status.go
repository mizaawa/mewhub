package engine

import "strings"

// isTerminalToolStatus reports whether rawStatus represents a terminal tool lifecycle state.
func isTerminalToolStatus(rawStatus string) bool {
	switch strings.ToLower(strings.TrimSpace(rawStatus)) {
	case "completed", "done", "success", "succeeded", "finished", "ok", "skipped",
		"failed", "error", "errored", "timeout", "timed_out",
		"denied", "declined", "rejected",
		"cancelled", "canceled", "aborted", "stopped", "interrupted":
		return true
	default:
		return false
	}
}

// isToolFailureStatus reports whether rawStatus explicitly denotes a tool error/timeout.
func isToolFailureStatus(rawStatus string) bool {
	switch strings.ToLower(strings.TrimSpace(rawStatus)) {
	case "failed", "error", "errored", "timeout", "timed_out":
		return true
	default:
		return false
	}
}

// normalizeTerminalToolStatus maps any raw tool status (including empty or non-terminal strings)
// to a canonical terminal status: completed, failed, denied, declined, or cancelled.
func normalizeTerminalToolStatus(rawStatus string, isErr bool) string {
	switch strings.ToLower(strings.TrimSpace(rawStatus)) {
	case "denied":
		return "denied"
	case "declined", "rejected":
		return "declined"
	case "cancelled", "canceled", "aborted", "stopped", "interrupted":
		return "cancelled"
	case "failed", "error", "errored", "timeout", "timed_out":
		return "failed"
	case "completed", "done", "success", "succeeded", "finished", "ok", "skipped":
		if isErr {
			return "failed"
		}
		return "completed"
	case "", "running", "in_progress", "inprogress", "pending", "started", "queued", "active", "executing":
		if isErr {
			return "failed"
		}
		return "completed"
	default:
		if isErr {
			return "failed"
		}
		return "completed"
	}
}
