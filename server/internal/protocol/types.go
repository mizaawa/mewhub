package protocol

import "encoding/json"

const ProtocolVersion = 1

// Unified MewHub v2.0.0 Agent Event Stream types.
const (
	EventSessionCreated       = "session.created"
	EventSessionUpdated       = "session.updated"
	EventSessionArchived      = "session.archived"
	EventSessionStateChanged  = "session.state_changed"
	EventSessionSnapshotReset = "session.snapshot_reset"
	EventCheckpointCreated    = "checkpoint.created"

	EventTurnStarted     = "turn.started"
	EventTurnSteered     = "turn.steered"
	EventTurnCommand     = "turn.command"
	EventTurnCompleted   = "turn.completed"
	EventTurnInterrupted = "turn.interrupted"
	EventTurnFailed      = "turn.failed"

	EventQueueUpdated = "queue.updated"

	EventPlanUpdated = "plan.updated"

	EventReasoningDelta     = "reasoning.delta"
	EventReasoningCompleted = "reasoning.completed"

	EventMessageDelta     = "message.delta"
	EventMessageCompleted = "message.completed"

	EventToolStarted     = "tool.started"
	EventToolOutputDelta = "tool.output_delta"
	EventToolCompleted   = "tool.completed"

	EventApprovalRequested = "approval.requested"
	EventApprovalResolved  = "approval.resolved"

	EventFileDiffUpdated    = "file.diff_updated"
	EventWorkspaceGitChange = "workspace.git_changed"
	EventArtifactUpdated    = "artifact.updated"

	EventPreviewPortDetected = "preview.port_detected"
	EventPreviewPortClosed   = "preview.port_closed"

	EventTerminalChunk  = "terminal.chunk"
	EventTerminalExited = "terminal.exited"

	EventUsageMetrics = "usage.metrics"
	EventSystemNotice = "system.notice"

	EventSyncConflictDetected = "sync.conflict_detected"

	EventPackUpdateProgress = "pack.update_progress"
	EventPackUpdated        = "pack.updated"
	EventPackStatusChanged  = "pack.status_changed"
	EventPackRolledBack     = "pack.rolled_back"

	EventAgentSpawned   = "agent.spawned"
	EventAgentUpdated   = "agent.updated"
	EventAgentOutput    = "agent.output"
	EventAgentCompleted = "agent.completed"
	EventAgentFailed    = "agent.failed"
)

// NodeSessionID is the reserved pseudo-session ID for node-level broadcast events (pack updates, sync conflicts).
const NodeSessionID = "_node"

// Session lifecycle states.
const (
	SessionStateIdle            = "idle"
	SessionStateRunning         = "running"
	SessionStateWaitingApproval = "waiting_approval"
	SessionStateWaitingInput    = "waiting_input"
	SessionStateDraining        = "draining"
	SessionStateError           = "error"
	SessionStateArchived        = "archived"
)

// EventEnvelope is the authoritative event format persisted in SQLite and streamed over WS/SSE.
type EventEnvelope struct {
	Proto     int             `json:"proto"`
	EventID   string          `json:"event_id"`
	NodeID    string          `json:"node_id"`
	SessionID string          `json:"session_id"`
	TurnID    string          `json:"turn_id,omitempty"`
	ItemID    string          `json:"item_id,omitempty"`
	Seq       int64           `json:"seq"`
	TSMs      int64           `json:"ts_ms"`
	Type      string          `json:"type"`
	Payload   json.RawMessage `json:"payload"`
}

// Session represents a persistent work session in SQLite.
type Session struct {
	SessionID           string  `json:"session_id"`
	WorkspaceID         string  `json:"workspace_id"`
	WorkspaceName       string  `json:"workspace_name,omitempty"`
	WorkspacePath       string  `json:"workspace_path,omitempty"`
	GitBranch           string  `json:"git_branch,omitempty"`
	Title               string  `json:"title"`
	EngineID            string  `json:"engine_id"`
	ThreadID            string  `json:"thread_id,omitempty"`
	State               string  `json:"state"`
	ModelRef            string  `json:"model_ref,omitempty"`
	ApprovalPolicy      string  `json:"approval_policy"`
	ReasoningEffort     string  `json:"reasoning_effort,omitempty"`
	ExecutionTier       string  `json:"execution_tier,omitempty"`
	Pinned              bool    `json:"pinned"`
	WorktreePath        string  `json:"worktree_path,omitempty"`
	LastSeq             int64   `json:"last_seq"`
	TotalInputTokens    int64   `json:"total_input_tokens"`
	TotalOutputTokens   int64   `json:"total_output_tokens"`
	EstimatedUSD        float64 `json:"estimated_usd"`
	LastPreview         string  `json:"last_preview,omitempty"`
	ActiveAgentCount    int     `json:"active_agent_count"`
	FilesChanged        int     `json:"files_changed"`
	Additions           int     `json:"additions"`
	Deletions           int     `json:"deletions"`
	CreatedAt           int64   `json:"created_at"`
	UpdatedAt           int64   `json:"updated_at"`
	Archived            bool    `json:"archived"`
	LastCompletedSeq    int64   `json:"last_completed_seq"`
	LastCompletedAt     int64   `json:"last_completed_at"`
	LastReadSeq         int64   `json:"last_read_seq"`
	LastReadAt          int64   `json:"last_read_at"`
	HasUnreadCompletion bool    `json:"has_unread_completion"`
	HasHistory          bool    `json:"has_history"`
	TitleSource         string  `json:"title_source,omitempty"`
	QueuedCount         int     `json:"queued_count,omitempty"`
	MetaJSON            string  `json:"meta_json,omitempty"`
}

// QueuedMessage represents a persisted follow-up prompt waiting in a session's FIFO cloud queue.
type QueuedMessage struct {
	QueueID         string   `json:"queue_id"`
	SessionID       string   `json:"session_id"`
	ClientMsgID     string   `json:"client_msg_id,omitempty"`
	Prompt          string   `json:"prompt"`
	Images          []string `json:"images,omitempty"`
	ModelRef        string   `json:"model_ref,omitempty"`
	ReasoningEffort string   `json:"reasoning_effort,omitempty"`
	ExecutionTier   string   `json:"execution_tier,omitempty"`
	ApprovalPolicy  string   `json:"approval_policy,omitempty"`
	Position        int64    `json:"position"`
	CreatedAt       int64    `json:"created_at"`
	UpdatedAt       int64    `json:"updated_at"`
}

// AgentRecord tracks a primary, coordinator, or helper sub-agent inside a session.
type AgentRecord struct {
	AgentID         string `json:"agent_id"`
	SessionID       string `json:"session_id"`
	TurnID          string `json:"turn_id,omitempty"`
	ParentAgentID   string `json:"parent_agent_id,omitempty"`
	Name            string `json:"name"`
	Role            string `json:"role"`
	Status          string `json:"status"`
	ModelRef        string `json:"model_ref,omitempty"`
	ReasoningEffort string `json:"reasoning_effort,omitempty"`
	TaskSummary     string `json:"task_summary,omitempty"`
	Prompt          string `json:"prompt,omitempty"`
	CurrentAction   string `json:"current_action,omitempty"`
	OutputPreview   string `json:"output_preview,omitempty"`
	TokensUsed      int64  `json:"tokens_used,omitempty"`
	StartedAt       int64  `json:"started_at"`
	UpdatedAt       int64  `json:"updated_at"`
	CompletedAt     int64  `json:"completed_at,omitempty"`
}

// PendingApproval represents a persisted interactive approval request awaiting mobile decision.
type PendingApproval struct {
	ApprovalID       string           `json:"approval_id"`
	SessionID        string           `json:"session_id"`
	TurnID           string           `json:"turn_id,omitempty"`
	RPCID            string           `json:"rpc_id,omitempty"`
	Kind             string           `json:"kind"` // command | file_change | network | mcp_tool | permission_escalation
	RiskLevel        string           `json:"risk_level"`
	RiskReasons      []string         `json:"risk_reasons,omitempty"`
	Command          string           `json:"command,omitempty"`
	DiffPreview      string           `json:"diff_preview,omitempty"`
	BlastRadius      any              `json:"blast_radius,omitempty"`
	Title            string           `json:"title,omitempty"`
	CallID           string           `json:"call_id,omitempty"`
	MCPArgs          any              `json:"mcp_args,omitempty"`
	Rationale        string           `json:"rationale,omitempty"`
	AllowedDecisions []string         `json:"allowed_decisions,omitempty"`
	Questions        []map[string]any `json:"questions,omitempty"`
	Status           string           `json:"status"` // pending | resolved | expired | aborted_on_restart
	Decision         string           `json:"decision,omitempty"`
	ResolvedBy       string           `json:"resolved_by,omitempty"`
	ExpiresAt        int64            `json:"expires_at"`
	CreatedAt        int64            `json:"created_at"`
	ResolvedAt       int64            `json:"resolved_at,omitempty"`
}

// ClientFrame is an uplink command sent over WSS or POST /api/v1/rpc.
type ClientFrame struct {
	ID          string          `json:"id,omitempty"`
	ClientMsgID string          `json:"client_msg_id,omitempty"`
	Method      string          `json:"method"`
	Params      json.RawMessage `json:"params,omitempty"`
}

// RPCResponse is returned over WSS or POST /api/v1/rpc.
type RPCResponse struct {
	Type   string `json:"type"`
	ID     string `json:"id,omitempty"`
	OK     bool   `json:"ok"`
	Result any    `json:"result,omitempty"`
	Error  string `json:"error,omitempty"`
}

// IsDeltaEvent returns true for high-frequency streaming events eligible for 40ms/4KB coalescing.
func IsDeltaEvent(eventType string) bool {
	switch eventType {
	case EventMessageDelta, EventReasoningDelta, EventToolOutputDelta, EventTerminalChunk:
		return true
	default:
		return false
	}
}
