package engine

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"sync"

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

type codexExecWorker struct {
	cfg      LaunchConfig
	cb       Callbacks
	mu       sync.Mutex
	threadID string
	cmd      *exec.Cmd
	cancel   context.CancelFunc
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
				it := firstString(item, "type")
				iid := firstString(item, "id")
				if IsCollabItemType(it) {
					w.emit(protocol.EventAgentSpawned, turnID, iid, BuildCollabAgentPayload(w.cfg.SessionID, turnID, iid, item, "running"))
				} else {
					w.emit(protocol.EventToolStarted, turnID, iid, item)
				}
			case "item.completed":
				item, _ := raw["item"].(map[string]any)
				if item == nil {
					item = raw
				}
				it := firstString(item, "type")
				iid := firstString(item, "id")
				if IsCollabItemType(it) {
					st := strings.ToLower(firstString(item, "status"))
					if st == "failed" || st == "error" || st == "cancelled" {
						w.emit(protocol.EventAgentFailed, turnID, iid, BuildCollabAgentPayload(w.cfg.SessionID, turnID, iid, item, st))
					} else {
						w.emit(protocol.EventAgentCompleted, turnID, iid, BuildCollabAgentPayload(w.cfg.SessionID, turnID, iid, item, "completed"))
					}
				} else if it == "agent_message" || it == "agentMessage" {
					w.emit(protocol.EventMessageCompleted, turnID, iid, map[string]any{"text": firstString(item, "text")})
				} else if it == "reasoning" {
					w.emit(protocol.EventReasoningCompleted, turnID, iid, map[string]any{"text": firstString(item, "text")})
				} else {
					w.emit(protocol.EventToolCompleted, turnID, iid, item)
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
		err := cmd.Wait()
		w.mu.Lock()
		w.cmd = nil
		w.cancel = nil
		w.mu.Unlock()

		if err != nil {
			w.emit(protocol.EventTurnFailed, turnID, "", map[string]any{"error": err.Error()})
		} else {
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
	w.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	if cmd != nil && cmd.Process != nil {
		_ = sandbox.KillProcessGroup(cmd.Process.Pid, 1000)
	}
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
