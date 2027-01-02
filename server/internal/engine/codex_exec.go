package engine

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"

	"github.com/mizaawa/mewhub/server/internal/protocol"
	"github.com/mizaawa/mewhub/server/internal/sandbox"
)

// CodexExecAdapter implements Tier-2 fallback driving `codex exec --json`.
type CodexExecAdapter struct {
	DefaultBinaryPath string
}

func (a *CodexExecAdapter) ID() string { return EngineCodexExec }

func (a *CodexExecAdapter) Capabilities() EngineCapabilities {
	bin := a.resolveBinary("")
	_, err := os.Stat(bin)
	if err != nil {
		if _, lpErr := exec.LookPath("codex"); lpErr == nil {
			err = nil
		}
	}
	return EngineCapabilities{
		ID:               EngineCodexExec,
		Name:             "Codex CLI (Exec JSONL Fallback)",
		MidTurnSteer:     false,
		ThreadFork:       false,
		StructuredDiff:   true,
		GranularApproval: false,
		MCPNative:        true,
		ImageInput:       false,
		CostTelemetry:    true,
		ProtocolVersion:  "codex-exec-jsonl",
		Available:        err == nil,
	}
}

func (a *CodexExecAdapter) resolveBinary(override string) string {
	if override != "" {
		return override
	}
	if a.DefaultBinaryPath != "" {
		return a.DefaultBinaryPath
	}
	return "codex"
}

func (a *CodexExecAdapter) StartWorker(_ context.Context, cfg LaunchConfig, cb Callbacks) (Worker, error) {
	cfg.CodexBinary = a.resolveBinary(cfg.CodexBinary)
	if _, err := WriteCodexConfigTOML(cfg); err != nil {
		return nil, err
	}
	return &codexExecWorker{cfg: cfg, cb: cb}, nil
}

type codexExecActiveTool struct {
	callID    string
	kind      string
	name      string
	startedAt time.Time
}

type codexExecWorker struct {
	cfg            LaunchConfig
	cb             Callbacks
	mu             sync.Mutex
	threadID       string
	activeTurnID   string
	activeTools    map[string]codexExecActiveTool
	completedTools map[string]bool
	cmd            *exec.Cmd
	cancel         context.CancelFunc
}

func (w *codexExecWorker) EngineID() string { return EngineCodexExec }

func (w *codexExecWorker) SetApprovalPolicy(policy string) {
	norm := NormalizeApprovalPolicy(policy)
	w.mu.Lock()
	w.cfg.ApprovalPolicy = norm
	w.cfg.SandboxMode = NormalizeCodexSandboxMode(norm, "")
	cfgCopy := w.cfg
	w.mu.Unlock()
	if cfgCopy.CodexHome != "" {
		_, _ = WriteCodexConfigTOML(cfgCopy)
	}
}

func (w *codexExecWorker) StartThread(_ context.Context) (string, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.threadID == "" {
		w.threadID = "thr_" + uuid.NewString()
	}
	return w.threadID, nil
}

func (w *codexExecWorker) ResumeThread(_ context.Context, threadID string) error {
	w.mu.Lock()
	w.threadID = threadID
	w.mu.Unlock()
	return nil
}

func (w *codexExecWorker) ForkThread(_ context.Context, _ string) (string, error) {
	return "", errors.New("thread fork unsupported in codex-exec mode")
}

func isCodexExecNonToolItemType(itemType string) bool {
	switch strings.ToLower(strings.TrimSpace(itemType)) {
	case "agent_message", "agentmessage", "reasoning",
		"user_message", "usermessage",
		"hook_prompt", "hookprompt",
		"context_compaction", "contextcompaction":
		return true
	default:
		return false
	}
}

func (w *codexExecWorker) recordActiveTool(callID, kind, name string) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	if callID != "" && w.completedTools != nil && w.completedTools[callID] {
		return false
	}
	if w.activeTools == nil {
		w.activeTools = make(map[string]codexExecActiveTool)
	}
	if callID != "" {
		w.activeTools[callID] = codexExecActiveTool{
			callID:    callID,
			kind:      kind,
			name:      name,
			startedAt: time.Now(),
		}
	}
	return true
}

func (w *codexExecWorker) finishActiveTool(callID string) (codexExecActiveTool, bool) {
	w.mu.Lock()
	defer w.mu.Unlock()
	var tool codexExecActiveTool
	var had bool
	if callID != "" && w.activeTools != nil {
		tool, had = w.activeTools[callID]
		delete(w.activeTools, callID)
	}
	if callID != "" {
		if w.completedTools == nil || len(w.completedTools) > 1024 {
			w.completedTools = make(map[string]bool)
		}
		w.completedTools[callID] = true
	}
	return tool, had
}

func (w *codexExecWorker) flushActiveTools(turnID, status string, isErr bool) {
	w.mu.Lock()
	if len(w.activeTools) == 0 {
		w.mu.Unlock()
		return
	}
	pending := make([]codexExecActiveTool, 0, len(w.activeTools))
	for callID, tool := range w.activeTools {
		pending = append(pending, tool)
		delete(w.activeTools, callID)
		if callID != "" {
			if w.completedTools == nil || len(w.completedTools) > 1024 {
				w.completedTools = make(map[string]bool)
			}
			w.completedTools[callID] = true
		}
	}
	w.mu.Unlock()

	sort.Slice(pending, func(i, j int) bool {
		if !pending[i].startedAt.Equal(pending[j].startedAt) {
			return pending[i].startedAt.Before(pending[j].startedAt)
		}
		return pending[i].callID < pending[j].callID
	})
	normStatus := normalizeTerminalToolStatus(status, isErr)
	for _, tool := range pending {
		payload := map[string]any{
			"call_id":  tool.callID,
			"kind":     tool.kind,
			"status":   normStatus,
			"is_error": isErr,
		}
		if tool.name != "" {
			payload["name"] = tool.name
		}
		if !tool.startedAt.IsZero() {
			payload["duration_ms"] = time.Since(tool.startedAt).Milliseconds()
		}
		w.emit(protocol.EventToolCompleted, turnID, tool.callID, payload)
	}
}

func (w *codexExecWorker) handleExecLine(turnID string, raw map[string]any) {
	evType := firstString(raw, "type")
	switch evType {
	case "thread.started":
		if newTID := firstString(raw, "thread_id", "threadId"); newTID != "" {
			w.mu.Lock()
			w.threadID = newTID
			w.mu.Unlock()
		}
	case "item.started":
		item, _ := raw["item"].(map[string]any)
		if item == nil {
			return
		}
		it := firstString(item, "type")
		iid := firstString(item, "id", "callId", "call_id", "toolCallId")
		if IsCollabItemType(it) {
			w.emit(protocol.EventAgentSpawned, turnID, iid, BuildCollabAgentPayload(w.cfg.SessionID, turnID, iid, item, "running"))
		} else if !isCodexExecNonToolItemType(it) {
			kind := mapCodexItemKind(it)
			name := firstString(item, "tool", "name", "type")
			if !w.recordActiveTool(iid, kind, name) {
				return
			}
			w.emit(protocol.EventToolStarted, turnID, iid, map[string]any{
				"call_id":      iid,
				"kind":         kind,
				"title":        firstString(item, "command", "tool", "title", "query", "path", "review", "type"),
				"args_preview": firstString(item, "command", "query", "path", "review"),
				"item":         item,
			})
		}
	case "item.completed":
		item, _ := raw["item"].(map[string]any)
		if item == nil {
			item = raw
		}
		it := firstString(item, "type")
		iid := firstString(item, "id", "callId", "call_id", "toolCallId")
		lowerType := strings.ToLower(strings.TrimSpace(it))
		if IsCollabItemType(it) {
			st := strings.ToLower(firstString(item, "status"))
			if st == "failed" || st == "error" || st == "cancelled" || st == "canceled" {
				w.emit(protocol.EventAgentFailed, turnID, iid, BuildCollabAgentPayload(w.cfg.SessionID, turnID, iid, item, normalizeTerminalToolStatus(st, true)))
			} else {
				w.emit(protocol.EventAgentCompleted, turnID, iid, BuildCollabAgentPayload(w.cfg.SessionID, turnID, iid, item, "completed"))
			}
		} else if lowerType == "agent_message" || lowerType == "agentmessage" {
			w.emit(protocol.EventMessageCompleted, turnID, iid, map[string]any{"text": firstString(item, "text")})
		} else if lowerType == "reasoning" {
			w.emit(protocol.EventReasoningCompleted, turnID, iid, map[string]any{"text": firstString(item, "text")})
		} else if lowerType == "user_message" || lowerType == "usermessage" || lowerType == "hook_prompt" || lowerType == "hookprompt" {
			return
		} else if lowerType == "context_compaction" || lowerType == "contextcompaction" {
			w.emit(protocol.EventSystemNotice, turnID, iid, map[string]any{
				"severity": "info",
				"code":     "context_compacted",
				"message":  "Context compacted.",
			})
		} else {
			tool, hadActive := w.finishActiveTool(iid)
			rawStatus := firstString(item, "status")
			exitCode, hasExitCode := int64FromMapAny(item, "exitCode", "exit_code")
			isErr := isToolFailureStatus(rawStatus) || (hasExitCode && exitCode != 0)
			status := normalizeTerminalToolStatus(rawStatus, isErr)
			kind := mapCodexItemKind(it)
			if kind == "tool" && tool.kind != "" {
				kind = tool.kind
			}
			payload := map[string]any{
				"call_id":  iid,
				"kind":     kind,
				"status":   status,
				"is_error": isErr,
				"output":   firstString(item, "aggregatedOutput", "output"),
				"item":     item,
			}
			if hasExitCode {
				payload["exit_code"] = exitCode
			}
			if hadActive && !tool.startedAt.IsZero() {
				payload["duration_ms"] = time.Since(tool.startedAt).Milliseconds()
			}
			w.emit(protocol.EventToolCompleted, turnID, iid, payload)
		}
	case "turn.completed":
		if usage, ok := raw["usage"].(map[string]any); ok {
			w.emit(protocol.EventUsageMetrics, turnID, "", usage)
		}
	case "error":
		sev := firstString(raw, "severity")
		if sev == "" {
			sev = "error"
		}
		w.emit(protocol.EventSystemNotice, turnID, "", map[string]any{
			"severity": sev,
			"message":  firstString(raw, "message"),
		})
	}
}

func (w *codexExecWorker) StartTurn(ctx context.Context, req TurnRequest) (string, error) {
	turnID := req.TurnID
	if turnID == "" {
		turnID = "trn_" + uuid.NewString()
	}

	w.mu.Lock()
	tid := w.threadID
	curPolicy := w.cfg.ApprovalPolicy
	w.mu.Unlock()

	args := []string{"exec"}
	if tid != "" && !strings.HasPrefix(tid, "thr_") {
		args = append(args, "resume", tid)
	}
	args = append(args, "--json")

	effectivePolicy := NormalizeApprovalPolicy(firstNonEmpty(req.ApprovalPolicy, curPolicy))
	switch effectivePolicy {
	case "full_bypass":
		args = append(args, "--ask-for-approval", "never", "--sandbox", "danger-full-access")
	case "plan":
		args = append(args, "--ask-for-approval", "never", "--sandbox", "read-only")
	case "sandbox_auto":
		args = append(args, "--full-auto")
	}

	effRaw := req.ReasoningEffort
	if strings.TrimSpace(effRaw) == "" {
		effRaw = w.cfg.ReasoningEffort
	}
	if eff := MapCodexReasoningEffort(effRaw); eff != "" {
		args = append(args, "-c", "model_reasoning_effort="+eff)
	}

	if req.ModelID != "" {
		args = append(args, "--model", req.ModelID)
	}
	args = append(args, req.Prompt)

	resolvedBin := ResolveCanonicalBinary(w.cfg.CodexBinary)
	if resolvedBin == "" {
		resolvedBin = w.cfg.CodexBinary
	}
	runCtx, cancel := context.WithCancel(context.Background())
	cmd := exec.CommandContext(runCtx, resolvedBin, args...)
	if w.cfg.WorkspacePath != "" {
		cmd.Dir = w.cfg.WorkspacePath
	}
	envCfg := w.cfg
	envCfg.CodexBinary = resolvedBin
	cmd.Env = BuildSubprocessEnv(envCfg)
	sandbox.ConfigureProcessGroup(cmd)

	stdout, err := cmd.StdoutPipe()
	if err != nil {
		cancel()
		return "", err
	}
	if err := cmd.Start(); err != nil {
		cancel()
		return "", fmt.Errorf("start codex exec: %w", err)
	}

	w.mu.Lock()
	w.cmd = cmd
	w.cancel = cancel
	w.activeTurnID = turnID
	w.activeTools = make(map[string]codexExecActiveTool)
	w.completedTools = make(map[string]bool)
	w.mu.Unlock()

	w.emit(protocol.EventTurnStarted, turnID, "", map[string]any{"prompt": req.Prompt})

	go func() {
		defer cancel()
		sc := bufio.NewScanner(stdout)
		sc.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)
		for sc.Scan() {
			line := strings.TrimSpace(sc.Text())
			if line == "" {
				continue
			}
			var raw map[string]any
			if err := json.Unmarshal([]byte(line), &raw); err != nil {
				continue
			}
			w.handleExecLine(turnID, raw)
		}
		err := cmd.Wait()
		w.mu.Lock()
		if w.cmd == cmd {
			w.cmd = nil
			w.cancel = nil
		}
		if w.activeTurnID == turnID {
			w.activeTurnID = ""
		}
		w.mu.Unlock()

		if err != nil {
			w.flushActiveTools(turnID, "failed", true)
			w.emit(protocol.EventTurnFailed, turnID, "", map[string]any{"error": err.Error()})
		} else {
			w.flushActiveTools(turnID, "completed", false)
			w.emit(protocol.EventTurnCompleted, turnID, "", map[string]any{"status": "completed"})
		}
	}()

	_ = ctx
	return turnID, nil
}

func (w *codexExecWorker) SteerTurn(_ context.Context, _, _ string) error {
	return errors.New("mid-turn steer unsupported in codex-exec mode")
}

func (w *codexExecWorker) InterruptTurn(_ context.Context, turnID string) error {
	w.mu.Lock()
	cmd := w.cmd
	cancel := w.cancel
	if turnID == "" {
		turnID = w.activeTurnID
	}
	w.activeTurnID = ""
	w.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	if cmd != nil && cmd.Process != nil {
		_ = sandbox.KillProcessGroup(cmd.Process.Pid, 1000)
	}
	w.flushActiveTools(turnID, "cancelled", true)
	w.emit(protocol.EventTurnInterrupted, turnID, "", map[string]any{"reason": "user_interrupt"})
	return nil
}

func (w *codexExecWorker) ResolveApproval(_ context.Context, _, _, _ string) error {
	return errors.New("interactive approval unsupported in codex-exec mode")
}

func (w *codexExecWorker) PID() int {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.cmd != nil && w.cmd.Process != nil {
		return w.cmd.Process.Pid
	}
	return 0
}

func (w *codexExecWorker) Close() error {
	return w.InterruptTurn(context.Background(), "")
}

func (w *codexExecWorker) emit(evType, turnID, itemID string, payload map[string]any) {
	if w.cb.OnEvent != nil {
		w.cb.OnEvent(Event{
			SessionID: w.cfg.SessionID,
			TurnID:    turnID,
			ItemID:    itemID,
			Type:      evType,
			Payload:   payload,
		})
	}
}
