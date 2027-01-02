package engine

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/google/uuid"

	"github.com/mizaawa/mewhub/server/internal/protocol"
	"github.com/mizaawa/mewhub/server/internal/sandbox"
	"github.com/mizaawa/mewhub/server/internal/workspace"
)

var codexSkillRefRe = regexp.MustCompile(`(?:\s|^)\$([A-Za-z0-9_-]{1,80})`)

// CodexAppServerAdapter drives Tier-1 `codex app-server --listen stdio://`.
type CodexAppServerAdapter struct {
	DefaultBinaryPath string
}

func (a *CodexAppServerAdapter) ID() string { return EngineCodexAppServer }

func (a *CodexAppServerAdapter) Capabilities() EngineCapabilities {
	bin := a.resolveBinary("")
	_, err := os.Stat(bin)
	if err != nil {
		if _, lpErr := exec.LookPath("codex"); lpErr == nil {
			err = nil
		}
	}
	return EngineCapabilities{
		ID:               EngineCodexAppServer,
		Name:             "Codex CLI (App Server)",
		MidTurnSteer:     true,
		ThreadFork:       true,
		StructuredDiff:   true,
		GranularApproval: true,
		MCPNative:        true,
		ImageInput:       true,
		CostTelemetry:    true,
		PtyAttach:        false,
		ProtocolVersion:  "codex-appserver-v2",
		Available:        err == nil,
	}
}

func (a *CodexAppServerAdapter) resolveBinary(override string) string {
	if override != "" {
		return override
	}
	if a.DefaultBinaryPath != "" {
		return a.DefaultBinaryPath
	}
	return "codex"
}

func (a *CodexAppServerAdapter) StartWorker(ctx context.Context, cfg LaunchConfig, cb Callbacks) (Worker, error) {
	cfg.CodexBinary = a.resolveBinary(cfg.CodexBinary)
	if cfg.ApprovalTimeout <= 0 {
		cfg.ApprovalTimeout = DefaultApprovalTimeout
	}
	if cfg.IdleSleepTimeout <= 0 {
		cfg.IdleSleepTimeout = DefaultIdleSleep
	}
	if _, err := WriteCodexConfigTOML(cfg); err != nil {
		return nil, err
	}

	w := &codexAppServerWorker{
		cfg:                   cfg,
		cb:                    cb,
		activePolicy:          NormalizeApprovalPolicy(cfg.ApprovalPolicy),
		pendingCalls:          make(map[int64]chan rpcResponseMsg),
		pendingApproval:       make(map[string]*activeApproval),
		pendingTurns:          make(map[string]*pendingTurnMeta),
		turnIDToSynthetic:     make(map[string]string),
		pendingFileChanges:    make(map[string]map[string]any),
		seenCollabAgents:      make(map[string]struct{}),
		completedCollabAgents: make(map[string]bool),
		threadToAgentID:       make(map[string]string),
		agentPathToAgentID:    make(map[string]string),
		agentStartedAt:        make(map[string]int64),
		subagentOutputs:       make(map[string]string),
		seenWarnings:          make(map[string]struct{}),
		failedTurnErrors:      make(map[string]string),
		pendingTurnError:      make(map[string]string),
		emittedFatalErr:       make(map[string]string),
		activeTools:           make(map[string]codexActiveTool),
		completedTools:        make(map[string]bool),
		lastActivity:          time.Now(),
		stopIdleCh:            make(chan struct{}),
	}
	if err := w.ensureStarted(ctx); err != nil {
		return nil, err
	}
	go w.idleMonitorLoop()
	return w, nil
}

type rpcResponseMsg struct {
	Result json.RawMessage
	Err    *rpcErrorObj
}

type rpcErrorObj struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

type rpcCallError struct {
	Method  string
	Code    int
	Message string
}

func (e *rpcCallError) Error() string {
	return fmt.Sprintf("codex rpc %s error %d: %s", e.Method, e.Code, e.Message)
}

func isRPCCodeError(err error, code int) bool {
	var re *rpcCallError
	return errors.As(err, &re) && re.Code == code
}

type codexTokenTotals struct {
	inputTokens     int64
	outputTokens    int64
	cachedTokens    int64
	reasoningTokens int64
	seen            bool
}

type pendingTurnMeta struct {
	prompt          string
	images          []string
	clientMsgID     string
	syntheticTurnID string
	consumed        bool
}

type activeApproval struct {
	approvalID string
	rpcID      json.RawMessage
	turnID     string
	method     string
	rawParams  map[string]any
	timer      *time.Timer
	resolved   bool
}

type codexPendingShell struct {
	startedCh   chan struct{}
	doneCh      chan ShellCommandResult
	stdoutBuf   strings.Builder
	stderrBuf   strings.Builder
	itemID      string
	startedOnce sync.Once
	doneOnce    sync.Once
}

type codexActiveTool struct {
	callID    string
	turnID    string
	kind      string
	name      string
	startedAt time.Time
}

type codexAppServerWorker struct {
	cfg LaunchConfig
	cb  Callbacks

	procMu                sync.Mutex
	cmd                   *exec.Cmd
	stdin                 io.WriteCloser
	writeMu               sync.Mutex
	running               bool
	initializing          bool
	closed                bool
	threadID              string
	activeTurnID          string
	activeCompactTurnID   string
	compactGraceTimer     *time.Timer
	activePolicy          string
	needsDefaultMode      bool
	turnHistory           []string
	pendingTurns          map[string]*pendingTurnMeta
	lastPendingTurn       *pendingTurnMeta
	turnIDToSynthetic     map[string]string
	pendingFileChanges    map[string]map[string]any
	activeTools           map[string]codexActiveTool
	completedTools        map[string]bool
	seenCollabAgents      map[string]struct{}
	completedCollabAgents map[string]bool
	threadToAgentID       map[string]string
	agentPathToAgentID    map[string]string
	agentStartedAt        map[string]int64
	pendingSpawnAgentIDs  []string
	subagentOutputs       map[string]string
	pendingUserShells     []*codexPendingShell
	compactTurnChs        []chan string
	compactDoneChs        []chan struct{}
	lastTokenUsageTotals  codexTokenTotals
	seenWarnings          map[string]struct{}
	failedTurnErrors      map[string]string
	pendingTurnError      map[string]string
	emittedFatalErr       map[string]string
	lastActivity          time.Time
	nextReqID             atomic.Int64
	stopIdleCh            chan struct{}
	stopIdleOnce          sync.Once

	callsMu      sync.Mutex
	pendingCalls map[int64]chan rpcResponseMsg

	apprMu          sync.Mutex
	pendingApproval map[string]*activeApproval
}

func (w *codexAppServerWorker) currentApprovalPolicy() string {
	w.procMu.Lock()
	defer w.procMu.Unlock()
	if strings.TrimSpace(w.activePolicy) != "" {
		return NormalizeApprovalPolicy(w.activePolicy)
	}
	return NormalizeApprovalPolicy(w.cfg.ApprovalPolicy)
}

func (w *codexAppServerWorker) SetApprovalPolicy(policy string) {
	norm := NormalizeApprovalPolicy(policy)
	w.procMu.Lock()
	w.activePolicy = norm
	w.cfg.ApprovalPolicy = norm
	w.cfg.SandboxMode = NormalizeCodexSandboxMode(norm, "")
	cfgCopy := w.cfg
	w.procMu.Unlock()
	if cfgCopy.CodexHome != "" {
		_, _ = WriteCodexConfigTOML(cfgCopy)
	}
}

func (w *codexAppServerWorker) recordTurnHistoryLocked(turnID string) {
	if turnID == "" {
		return
	}
	if len(w.turnHistory) > 0 && w.turnHistory[len(w.turnHistory)-1] == turnID {
		return
	}
	w.turnHistory = append(w.turnHistory, turnID)
}

func (w *codexAppServerWorker) EngineID() string { return EngineCodexAppServer }

func (w *codexAppServerWorker) PID() int {
	w.procMu.Lock()
	defer w.procMu.Unlock()
	if w.cmd != nil && w.cmd.Process != nil {
		return w.cmd.Process.Pid
	}
	return 0
}

func (w *codexAppServerWorker) touch() {
	w.procMu.Lock()
	w.lastActivity = time.Now()
	w.procMu.Unlock()
}

func (w *codexAppServerWorker) ensureStarted(ctx context.Context) error {
	w.procMu.Lock()
	if w.closed {
		w.procMu.Unlock()
		return errors.New("worker is closed")
	}
	if w.running {
		w.procMu.Unlock()
		return nil
	}

	// Refresh config.toml in case provider/session token rotated before wake.
	if _, err := WriteCodexConfigTOML(w.cfg); err != nil {
		w.procMu.Unlock()
		return err
	}

	resolvedBin := ResolveCanonicalBinary(w.cfg.CodexBinary)
	if resolvedBin == "" {
		resolvedBin = w.cfg.CodexBinary
	}
	cmd := exec.Command(resolvedBin, "app-server", "--listen", "stdio://")
	if w.cfg.WorkspacePath != "" {
		cmd.Dir = w.cfg.WorkspacePath
	}
	envCfg := w.cfg
	envCfg.CodexBinary = resolvedBin
	cmd.Env = BuildSubprocessEnv(envCfg)
	sandbox.ConfigureProcessGroup(cmd)

	stdin, err := cmd.StdinPipe()
	if err != nil {
		w.procMu.Unlock()
		return fmt.Errorf("codex stdin pipe: %w", err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		w.procMu.Unlock()
		return fmt.Errorf("codex stdout pipe: %w", err)
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		w.procMu.Unlock()
		return fmt.Errorf("codex stderr pipe: %w", err)
	}

	if err := cmd.Start(); err != nil {
		w.procMu.Unlock()
		return fmt.Errorf("start codex app-server (%s): %w", resolvedBin, err)
	}

	w.cmd = cmd
	w.stdin = stdin
	w.running = true
	w.initializing = true
	w.lastActivity = time.Now()
	savedThread := w.threadID
	w.procMu.Unlock()

	defer func() {
		w.procMu.Lock()
		w.initializing = false
		w.lastActivity = time.Now()
		w.procMu.Unlock()
	}()

	go w.readStdoutLoop(stdout, cmd)
	go w.drainStderr(stderr)

	// Perform JSON-RPC 2.0 initialize handshake.
	initParams := map[string]any{
		"clientInfo": map[string]any{
			"name":    "mewhub-daemon",
			"version": "2.10.3",
		},
		"capabilities": map[string]any{
			"experimentalApi": true,
		},
	}
	if _, err := w.callWithRetry(ctx, "initialize", initParams); err != nil {
		_ = w.stopProcess()
		return fmt.Errorf("codex initialize: %w", err)
	}
	_ = w.sendNotify("initialized", map[string]any{})

	// Transparent wake: if sleeping worker had a previous threadID, automatically call thread/resume!
	if savedThread != "" {
		w.procMu.Lock()
		w.needsDefaultMode = true
		w.procMu.Unlock()
		pol := w.currentApprovalPolicy()
		resumeParams := map[string]any{
			"threadId":          savedThread,
			"approvalPolicy":    NormalizeCodexApprovalPolicy(pol),
			"approvalsReviewer": "user",
			"sandbox":           NormalizeCodexSandboxMode(pol, w.cfg.SandboxMode),
		}
		if _, err := w.callWithRetry(ctx, "thread/resume", resumeParams); err != nil && isRPCCodeError(err, -32602) {
			_, err = w.callWithRetry(ctx, "thread/resume", map[string]any{"threadId": savedThread})
			if err != nil {
				w.emit(protocol.EventSystemNotice, "", "", map[string]any{
					"severity": "warning",
					"message":  fmt.Sprintf("thread/resume after wake returned error: %v", err),
				})
			}
		} else if err != nil {
			w.emit(protocol.EventSystemNotice, "", "", map[string]any{
				"severity": "warning",
				"message":  fmt.Sprintf("thread/resume after wake returned error: %v", err),
			})
		}
	}
	return nil
}

func (w *codexAppServerWorker) idleMonitorLoop() {
	checkEvery := w.cfg.IdleSleepTimeout / 4
	if checkEvery < 50*time.Millisecond {
		checkEvery = 50 * time.Millisecond
	}
	if checkEvery > 30*time.Second {
		checkEvery = 30 * time.Second
	}
	ticker := time.NewTicker(checkEvery)
	defer ticker.Stop()

	for {
		select {
		case <-w.stopIdleCh:
			return
		case <-ticker.C:
			w.procMu.Lock()
			shouldSleep := w.running && !w.initializing && w.activeTurnID == "" && time.Since(w.lastActivity) >= w.cfg.IdleSleepTimeout
			w.procMu.Unlock()

			if shouldSleep && w.pendingApprovalCount() == 0 {
				_ = w.stopProcess()
			}
		}
	}
}

func (w *codexAppServerWorker) pendingApprovalCount() int {
	w.apprMu.Lock()
	defer w.apprMu.Unlock()
	return len(w.pendingApproval)
}

func (w *codexAppServerWorker) stopProcess() error {
	w.procMu.Lock()
	cmd := w.cmd
	stdin := w.stdin
	w.running = false
	w.cmd = nil
	w.stdin = nil
	w.procMu.Unlock()

	if stdin != nil {
		_ = stdin.Close()
	}
	if cmd != nil && cmd.Process != nil {
		_ = sandbox.KillProcessGroup(cmd.Process.Pid, 1500*time.Millisecond)
		_ = cmd.Wait()
	}

	// Fail any in-flight RPC calls cleanly.
	w.callsMu.Lock()
	for id, ch := range w.pendingCalls {
		ch <- rpcResponseMsg{Err: &rpcErrorObj{Code: -32000, Message: "worker process stopped"}}
		delete(w.pendingCalls, id)
	}
	w.callsMu.Unlock()
	return nil
}

func (w *codexAppServerWorker) stopCompactGraceTimerLocked() {
	if w.compactGraceTimer != nil {
		w.compactGraceTimer.Stop()
		w.compactGraceTimer = nil
	}
}

func (w *codexAppServerWorker) markToolCompletedLocked(callID string) {
	if callID == "" {
		return
	}
	if w.completedTools == nil || len(w.completedTools) > 1024 {
		w.completedTools = make(map[string]bool)
	}
	w.completedTools[callID] = true
}

func (w *codexAppServerWorker) recordActiveTool(callID, turnID, kind, name string) bool {
	if callID == "" {
		return true
	}
	w.procMu.Lock()
	defer w.procMu.Unlock()
	if w.completedTools != nil && w.completedTools[callID] {
		return false
	}
	if w.activeTools == nil {
		w.activeTools = make(map[string]codexActiveTool)
	}
	w.activeTools[callID] = codexActiveTool{
		callID:    callID,
		turnID:    turnID,
		kind:      kind,
		name:      name,
		startedAt: time.Now(),
	}
	return true
}

func (w *codexAppServerWorker) finishActiveTool(callID string) (codexActiveTool, bool) {
	w.procMu.Lock()
	defer w.procMu.Unlock()
	var tool codexActiveTool
	var had bool
	if callID != "" && w.activeTools != nil {
		tool, had = w.activeTools[callID]
		delete(w.activeTools, callID)
	}
	w.markToolCompletedLocked(callID)
	return tool, had
}

func (w *codexAppServerWorker) flushActiveTools(turnID, status string, isErr bool) {
	w.procMu.Lock()
	if len(w.activeTools) == 0 {
		w.procMu.Unlock()
		return
	}
	pending := make([]codexActiveTool, 0, len(w.activeTools))
	for callID, tool := range w.activeTools {
		if turnID != "" && tool.turnID != "" && tool.turnID != turnID {
			continue
		}
		pending = append(pending, tool)
		delete(w.activeTools, callID)
		w.markToolCompletedLocked(callID)
	}
	w.procMu.Unlock()

	sort.Slice(pending, func(i, j int) bool {
		if !pending[i].startedAt.Equal(pending[j].startedAt) {
			return pending[i].startedAt.Before(pending[j].startedAt)
		}
		return pending[i].callID < pending[j].callID
	})
	normStatus := normalizeTerminalToolStatus(status, isErr)
	for _, tool := range pending {
		emitTurnID := turnID
		if emitTurnID == "" {
			emitTurnID = tool.turnID
		}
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
		w.emit(protocol.EventToolCompleted, emitTurnID, tool.callID, payload)
	}
}

func (w *codexAppServerWorker) notifyCompactDone(turnID string) {
	w.procMu.Lock()
	for _, ch := range w.compactDoneChs {
		select {
		case ch <- struct{}{}:
		default:
		}
	}
	w.compactDoneChs = nil
	compactTurn := w.activeCompactTurnID
	if w.closed || compactTurn == "" || (turnID != "" && turnID != compactTurn) {
		w.procMu.Unlock()
		return
	}
	w.stopCompactGraceTimerLocked()
	w.compactGraceTimer = time.AfterFunc(2*time.Second, func() {
		w.procMu.Lock()
		if w.closed || w.activeCompactTurnID != compactTurn {
			w.procMu.Unlock()
			return
		}
		w.activeCompactTurnID = ""
		w.compactGraceTimer = nil
		if w.activeTurnID == compactTurn {
			w.activeTurnID = ""
		}
		w.procMu.Unlock()

		w.flushActiveTools(compactTurn, "completed", false)
		w.emit(protocol.EventTurnCompleted, compactTurn, "", map[string]any{
			"status":        "completed",
			"codex_turn_id": compactTurn,
			"synthetic":     true,
		})
	})
	w.procMu.Unlock()
}

func (w *codexAppServerWorker) Close() error {
	w.stopIdleOnce.Do(func() { close(w.stopIdleCh) })
	w.procMu.Lock()
	w.closed = true
	w.stopCompactGraceTimerLocked()
	w.activeCompactTurnID = ""
	for _, ch := range w.compactDoneChs {
		select {
		case ch <- struct{}{}:
		default:
		}
	}
	w.compactDoneChs = nil
	w.compactTurnChs = nil
	w.procMu.Unlock()

	w.flushActiveTools("", "cancelled", true)
	w.CancelPendingApprovals("", "worker_closed")

	return w.stopProcess()
}

func (w *codexAppServerWorker) StartThread(ctx context.Context) (string, error) {
	if err := w.ensureStarted(ctx); err != nil {
		return "", err
	}
	w.touch()
	pol := w.currentApprovalPolicy()
	params := map[string]any{
		"cwd":               w.cfg.WorkspacePath,
		"approvalPolicy":    NormalizeCodexApprovalPolicy(pol),
		"approvalsReviewer": "user",
		"sandbox":           NormalizeCodexSandboxMode(pol, w.cfg.SandboxMode),
	}
	if w.cfg.ModelID != "" {
		params["model"] = w.cfg.ModelID
	}
	raw, err := w.callWithRetry(ctx, "thread/start", params)
	if err != nil {
		return "", err
	}
	tid := extractIDField(raw, "thread", "threadId", "id")
	if tid == "" {
		tid = "thr_" + uuid.NewString()
	}
	w.procMu.Lock()
	w.threadID = tid
	w.needsDefaultMode = false
	w.turnHistory = nil
	w.lastTokenUsageTotals = codexTokenTotals{}
	w.procMu.Unlock()
	return tid, nil
}

func (w *codexAppServerWorker) ResumeThread(ctx context.Context, threadID string) error {
	w.procMu.Lock()
	if w.threadID != threadID {
		w.lastTokenUsageTotals = codexTokenTotals{}
	}
	w.threadID = threadID
	// A saved thread can carry Plan collaboration state from another worker.
	// The local flag alone cannot tell us which mode the thread will resume in.
	w.needsDefaultMode = true
	running := w.running
	w.procMu.Unlock()

	if !running {
		return w.ensureStarted(ctx)
	}
	w.touch()
	pol := w.currentApprovalPolicy()
	_, err := w.callWithRetry(ctx, "thread/resume", map[string]any{
		"threadId":          threadID,
		"approvalPolicy":    NormalizeCodexApprovalPolicy(pol),
		"approvalsReviewer": "user",
		"sandbox":           NormalizeCodexSandboxMode(pol, w.cfg.SandboxMode),
	})
	if err != nil && isRPCCodeError(err, -32602) {
		_, err = w.callWithRetry(ctx, "thread/resume", map[string]any{"threadId": threadID})
	}
	return err
}

func (w *codexAppServerWorker) ForkThread(ctx context.Context, threadID string) (string, error) {
	if err := w.ensureStarted(ctx); err != nil {
		return "", err
	}
	w.touch()
	if threadID == "" {
		w.procMu.Lock()
		threadID = w.threadID
		w.procMu.Unlock()
	}
	raw, err := w.callWithRetry(ctx, "thread/fork", map[string]any{"threadId": threadID})
	if err != nil {
		return "", err
	}
	newID := extractIDField(raw, "thread", "threadId", "id")
	if newID == "" {
		newID = "thr_" + uuid.NewString()
	}
	return newID, nil
}

// CompactThread invokes Codex 0.180.0's thread/compact/start JSON-RPC method,
// falling back to legacy thread/compact only on -32601 (method not found).
func (w *codexAppServerWorker) CompactThread(ctx context.Context) error {
	_, _, err := w.StartCompact(ctx)
	return err
}

// StartCompact starts native Codex compaction and detects whether it runs asynchronously as a turn.
func (w *codexAppServerWorker) StartCompact(ctx context.Context) (string, bool, error) {
	if err := w.ensureStarted(ctx); err != nil {
		return "", false, err
	}
	if ctx == nil {
		ctx = context.Background()
	}
	w.touch()
	w.procMu.Lock()
	tid := w.threadID
	w.procMu.Unlock()
	if tid == "" {
		return "", false, errors.New("no active thread to compact")
	}

	compactTurnCh := make(chan string, 1)
	compactDoneCh := make(chan struct{}, 1)
	w.procMu.Lock()
	w.compactTurnChs = append(w.compactTurnChs, compactTurnCh)
	w.compactDoneChs = append(w.compactDoneChs, compactDoneCh)
	w.procMu.Unlock()
	removeChs := func() {
		w.procMu.Lock()
		for i, ch := range w.compactTurnChs {
			if ch == compactTurnCh {
				w.compactTurnChs = append(w.compactTurnChs[:i], w.compactTurnChs[i+1:]...)
				break
			}
		}
		for i, ch := range w.compactDoneChs {
			if ch == compactDoneCh {
				w.compactDoneChs = append(w.compactDoneChs[:i], w.compactDoneChs[i+1:]...)
				break
			}
		}
		w.procMu.Unlock()
	}

	raw, err := w.callWithRetry(ctx, "thread/compact/start", map[string]any{
		"threadId": tid,
	})
	if err != nil && isRPCCodeError(err, -32601) {
		raw, err = w.callWithRetry(ctx, "thread/compact", map[string]any{
			"threadId": tid,
		})
	}
	if err != nil {
		removeChs()
		return "", false, err
	}
	if turnID := extractIDField(raw, "turn", "turnId", "id"); turnID != "" {
		removeChs()
		w.procMu.Lock()
		w.activeCompactTurnID = turnID
		if w.activeTurnID == "" {
			w.activeTurnID = turnID
		}
		w.procMu.Unlock()
		return turnID, true, nil
	}
	probe := time.NewTimer(1500 * time.Millisecond)
	defer probe.Stop()
	select {
	case turnID := <-compactTurnCh:
		removeChs()
		if turnID != "" {
			return turnID, true, nil
		}
		return "", false, nil
	case <-compactDoneCh:
		removeChs()
		select {
		case turnID := <-compactTurnCh:
			if turnID != "" {
				return turnID, true, nil
			}
		default:
		}
		return "", false, nil
	case <-ctx.Done():
		removeChs()
		return "", false, ctx.Err()
	case <-probe.C:
		removeChs()
		return "", false, nil
	}
}

// StartReview invokes Codex app-server's native review/start JSON-RPC method in inline delivery mode.
func (w *codexAppServerWorker) StartReview(ctx context.Context, instructions, baseBranch string) (string, error) {
	return w.StartReviewWithTarget(ctx, instructions, baseBranch, "")
}

// StartReviewWithTarget invokes Codex 0.180.0 review/start matching ReviewStartParams
// (threadId, delivery, and target only — no invalid top-level instructions field).
func (w *codexAppServerWorker) StartReviewWithTarget(ctx context.Context, instructions, baseBranch, commitSHA string) (string, error) {
	if err := w.ensureStarted(ctx); err != nil {
		return "", err
	}
	w.touch()
	w.procMu.Lock()
	tid := w.threadID
	w.procMu.Unlock()
	if tid == "" {
		var err error
		tid, err = w.StartThread(ctx)
		if err != nil {
			return "", err
		}
	}
	target := map[string]any{"type": "uncommittedChanges"}
	if sha := strings.TrimSpace(commitSHA); sha != "" {
		target = map[string]any{"type": "commit", "sha": sha}
	} else if br := strings.TrimSpace(baseBranch); br != "" {
		target = map[string]any{"type": "baseBranch", "branch": br}
	} else if inst := strings.TrimSpace(instructions); inst != "" {
		target = map[string]any{"type": "custom", "instructions": inst}
	}
	params := map[string]any{
		"threadId": tid,
		"delivery": "inline",
		"target":   target,
	}
	raw, err := w.callWithRetry(ctx, "review/start", params)
	if err != nil {
		return "", err
	}
	turnID := extractIDField(raw, "turn", "turnId", "id")
	if turnID == "" {
		turnID = extractIDField(raw, "review", "reviewId", "id")
	}
	if turnID == "" {
		turnID = "trn_" + uuid.NewString()
	}
	w.procMu.Lock()
	w.activeTurnID = turnID
	w.recordTurnHistoryLocked(turnID)
	w.procMu.Unlock()
	return turnID, nil
}

// RevertThread reverts the active Codex thread before the specified turn (defaulting to the latest recorded turn).
func (w *codexAppServerWorker) RevertThread(ctx context.Context, beforeTurnID string) error {
	if err := w.ensureStarted(ctx); err != nil {
		return err
	}
	w.touch()
	beforeTurnID = strings.TrimSpace(beforeTurnID)
	w.procMu.Lock()
	tid := w.threadID
	if beforeTurnID == "" && len(w.turnHistory) > 0 {
		beforeTurnID = w.turnHistory[len(w.turnHistory)-1]
	}
	w.procMu.Unlock()
	if tid == "" {
		return errors.New("no active thread to revert")
	}
	if beforeTurnID == "" {
		return errors.New("no turn_id available to revert")
	}
	if _, err := w.callWithRetry(ctx, "thread/revert", map[string]any{
		"threadId":     tid,
		"beforeTurnId": beforeTurnID,
	}); err != nil {
		return err
	}
	w.procMu.Lock()
	for i, id := range w.turnHistory {
		if id == beforeTurnID {
			for _, removed := range w.turnHistory[i:] {
				if w.activeTurnID == removed {
					w.activeTurnID = ""
				}
			}
			w.turnHistory = w.turnHistory[:i]
			break
		}
	}
	if w.activeTurnID == beforeTurnID {
		w.activeTurnID = ""
	}
	w.procMu.Unlock()
	w.emit(protocol.EventSystemNotice, beforeTurnID, "", map[string]any{
		"severity":       "info",
		"code":           "thread_reverted",
		"before_turn_id": beforeTurnID,
		"message":        fmt.Sprintf("Reverted thread before turn %s.", beforeTurnID),
	})
	return nil
}

// RunShellCommand executes a shell command natively inside the Codex app-server thread.
func (w *codexAppServerWorker) RunShellCommand(ctx context.Context, command string, timeoutMs int64) error {
	res, err := w.RunShellCommandDetailed(ctx, command, timeoutMs)
	if err != nil {
		return err
	}
	if res.ExitCode != 0 {
		return fmt.Errorf("exit status %d", res.ExitCode)
	}
	return nil
}

// RunShellCommandDetailed executes a shell command natively inside the Codex app-server thread
// and captures streamed stdout/stderr/exitCode when userShell notifications are emitted.
func (w *codexAppServerWorker) RunShellCommandDetailed(ctx context.Context, command string, timeoutMs int64) (ShellCommandResult, error) {
	if err := w.ensureStarted(ctx); err != nil {
		return ShellCommandResult{}, err
	}
	if ctx == nil {
		ctx = context.Background()
	}
	w.touch()
	command = strings.TrimSpace(command)
	if command == "" {
		return ShellCommandResult{}, errors.New("command is required")
	}
	w.procMu.Lock()
	tid := w.threadID
	w.procMu.Unlock()
	if tid == "" {
		var err error
		tid, err = w.StartThread(ctx)
		if err != nil {
			return ShellCommandResult{}, err
		}
	}

	waiter := &codexPendingShell{
		startedCh: make(chan struct{}),
		doneCh:    make(chan ShellCommandResult, 1),
	}
	w.procMu.Lock()
	w.pendingUserShells = append(w.pendingUserShells, waiter)
	w.procMu.Unlock()
	removeWaiter := func() {
		w.procMu.Lock()
		for i, ps := range w.pendingUserShells {
			if ps == waiter {
				w.pendingUserShells = append(w.pendingUserShells[:i], w.pendingUserShells[i+1:]...)
				break
			}
		}
		w.procMu.Unlock()
	}

	params := map[string]any{
		"threadId": tid,
		"command":  command,
	}
	if timeoutMs > 0 {
		params["timeoutMs"] = timeoutMs
	}
	raw, err := w.callWithRetry(ctx, "thread/shellCommand", params)
	if err != nil {
		removeWaiter()
		return ShellCommandResult{}, err
	}

	waitTimeout := 60 * time.Second
	if timeoutMs > 0 {
		waitTimeout = time.Duration(timeoutMs) * time.Millisecond
	}
	waitForDone := func() (ShellCommandResult, error) {
		timer := time.NewTimer(waitTimeout)
		defer timer.Stop()
		select {
		case res := <-waiter.doneCh:
			return res, nil
		case <-ctx.Done():
			removeWaiter()
			return ShellCommandResult{}, ctx.Err()
		case <-timer.C:
			removeWaiter()
			return ShellCommandResult{}, errors.New("timed out waiting for shell command completion")
		}
	}

	select {
	case res := <-waiter.doneCh:
		return res, nil
	default:
	}

	if extractIDField(raw, "turn", "turnId", "id") != "" {
		return waitForDone()
	}

	probe := time.NewTimer(250 * time.Millisecond)
	defer probe.Stop()
	select {
	case res := <-waiter.doneCh:
		return res, nil
	case <-waiter.startedCh:
		return waitForDone()
	case <-ctx.Done():
		removeWaiter()
		return ShellCommandResult{}, ctx.Err()
	case <-probe.C:
		removeWaiter()
		return ShellCommandResult{ExitCode: 0}, nil
	}
}

// ListMCPStatus queries live MCP server status via mcpServerStatus/list.
func (w *codexAppServerWorker) ListMCPStatus(ctx context.Context) ([]map[string]any, error) {
	if err := w.ensureStarted(ctx); err != nil {
		return nil, err
	}
	w.touch()
	raw, err := w.callWithRetry(ctx, "mcpServerStatus/list", map[string]any{})
	if err != nil {
		return nil, err
	}
	return extractDataSlice(raw), nil
}

// ReloadMCPServers reloads MCP server configurations via config/mcpServer/reload.
func (w *codexAppServerWorker) ReloadMCPServers(ctx context.Context) error {
	if err := w.ensureStarted(ctx); err != nil {
		return err
	}
	w.touch()
	_, err := w.callWithRetry(ctx, "config/mcpServer/reload", map[string]any{})
	return err
}

// ListBackgroundTerminals lists running background terminals for the active thread.
func (w *codexAppServerWorker) ListBackgroundTerminals(ctx context.Context) ([]map[string]any, error) {
	if err := w.ensureStarted(ctx); err != nil {
		return nil, err
	}
	w.touch()
	w.procMu.Lock()
	tid := w.threadID
	w.procMu.Unlock()
	if tid == "" {
		return []map[string]any{}, nil
	}
	raw, err := w.callWithRetry(ctx, "thread/backgroundTerminals/list", map[string]any{
		"threadId": tid,
	})
	if err != nil {
		return nil, err
	}
	return extractDataSlice(raw), nil
}

// TerminateBackgroundTerminal terminates a running background terminal by process ID.
func (w *codexAppServerWorker) TerminateBackgroundTerminal(ctx context.Context, processID string) error {
	if err := w.ensureStarted(ctx); err != nil {
		return err
	}
	w.touch()
	w.procMu.Lock()
	tid := w.threadID
	w.procMu.Unlock()
	if tid == "" {
		return errors.New("no active thread")
	}
	_, err := w.callWithRetry(ctx, "thread/backgroundTerminals/terminate", map[string]any{
		"threadId":  tid,
		"processId": processID,
	})
	return err
}

// CleanBackgroundTerminals cleans up completed background terminals for the active thread.
func (w *codexAppServerWorker) CleanBackgroundTerminals(ctx context.Context) error {
	if err := w.ensureStarted(ctx); err != nil {
		return err
	}
	w.touch()
	w.procMu.Lock()
	tid := w.threadID
	w.procMu.Unlock()
	if tid == "" {
		return nil
	}
	_, err := w.callWithRetry(ctx, "thread/backgroundTerminals/clean", map[string]any{
		"threadId": tid,
	})
	return err
}

func (w *codexAppServerWorker) StartTurn(ctx context.Context, req TurnRequest) (string, error) {
	if err := w.ensureStarted(ctx); err != nil {
		return "", err
	}
	w.touch()

	w.procMu.Lock()
	tid := w.threadID
	w.procMu.Unlock()
	if tid == "" {
		var err error
		tid, err = w.StartThread(ctx)
		if err != nil {
			return "", err
		}
	}

	input := []map[string]any{
		{"type": "text", "text": req.Prompt},
	}
	for _, img := range req.Images {
		img = strings.TrimSpace(img)
		if img == "" {
			continue
		}
		lower := strings.ToLower(img)
		if strings.HasPrefix(lower, "http://") || strings.HasPrefix(lower, "https://") || strings.HasPrefix(lower, "data:") {
			input = append(input, map[string]any{"type": "image", "url": img})
		} else {
			input = append(input, map[string]any{"type": "localImage", "path": img})
		}
	}
	if w.cfg.CodexHome != "" {
		seenSkills := make(map[string]struct{})
		for _, m := range codexSkillRefRe.FindAllStringSubmatch(req.Prompt, -1) {
			if len(m) < 2 {
				continue
			}
			slug := m[1]
			if _, ok := seenSkills[slug]; ok {
				continue
			}
			seenSkills[slug] = struct{}{}
			skillMdPath := filepath.Join(w.cfg.CodexHome, "skills", slug, "SKILL.md")
			if info, err := os.Stat(skillMdPath); err == nil && !info.IsDir() {
				input = append(input, map[string]any{
					"type": "skill",
					"name": slug,
					"path": skillMdPath,
				})
			}
		}
	}

	effectivePolicy := NormalizeApprovalPolicy(firstNonEmpty(req.ApprovalPolicy, w.currentApprovalPolicy()))
	w.SetApprovalPolicy(effectivePolicy)
	w.procMu.Lock()
	sandboxMode := w.cfg.SandboxMode
	w.procMu.Unlock()
	isPlanMode := effectivePolicy == "plan"
	var sandboxPolicy map[string]any
	if sandbox.IsFullBypassPolicy(effectivePolicy) {
		sandboxPolicy = map[string]any{"type": "dangerFullAccess"}
	} else if isPlanMode || NormalizeCodexSandboxMode(effectivePolicy, sandboxMode) == "read-only" {
		sandboxPolicy = map[string]any{"type": "readOnly", "networkAccess": w.cfg.SandboxNetwork}
	} else {
		sandboxPolicy = map[string]any{"type": "workspaceWrite", "networkAccess": w.cfg.SandboxNetwork}
		if w.cfg.WorkspacePath != "" {
			sandboxPolicy["writableRoots"] = []string{w.cfg.WorkspacePath}
		}
	}

	params := map[string]any{
		"threadId":          tid,
		"input":             input,
		"approvalPolicy":    NormalizeCodexApprovalPolicy(effectivePolicy),
		"approvalsReviewer": "user",
		"sandboxPolicy":     sandboxPolicy,
	}
	if req.ModelID != "" {
		params["model"] = req.ModelID
	}
	effRaw := req.ReasoningEffort
	if strings.TrimSpace(effRaw) == "" {
		effRaw = w.cfg.ReasoningEffort
	}
	eff := MapCodexReasoningEffort(effRaw)
	if eff != "" {
		params["effort"] = eff
	}

	effectiveModel := strings.TrimSpace(req.ModelID)
	if effectiveModel == "" {
		effectiveModel = strings.TrimSpace(w.cfg.ModelID)
	}
	if effectiveModel == "" {
		effectiveModel = "gpt-5.3-codex"
	}
	settings := map[string]any{
		"model":                  effectiveModel,
		"developer_instructions": nil,
	}
	if eff != "" {
		settings["reasoning_effort"] = eff
	}
	w.procMu.Lock()
	needsDefaultMode := w.needsDefaultMode
	w.procMu.Unlock()
	if isPlanMode {
		params["collaborationMode"] = map[string]any{
			"mode":     "plan",
			"settings": settings,
		}
	} else if needsDefaultMode {
		params["collaborationMode"] = map[string]any{
			"mode":     "default",
			"settings": settings,
		}
	}

	meta := &pendingTurnMeta{
		prompt:          req.Prompt,
		images:          append([]string(nil), req.Images...),
		clientMsgID:     req.ClientMsgID,
		syntheticTurnID: req.TurnID,
	}
	w.procMu.Lock()
	if w.pendingTurns == nil {
		w.pendingTurns = make(map[string]*pendingTurnMeta)
	}
	if req.TurnID != "" {
		w.pendingTurns[req.TurnID] = meta
	}
	w.lastPendingTurn = meta
	w.procMu.Unlock()

	raw, err := w.callWithRetry(ctx, "turn/start", params)
	if err != nil {
		w.procMu.Lock()
		if req.TurnID != "" && w.pendingTurns[req.TurnID] == meta {
			delete(w.pendingTurns, req.TurnID)
		}
		if w.lastPendingTurn == meta {
			w.lastPendingTurn = nil
		}
		w.procMu.Unlock()
		return "", err
	}
	turnID := extractIDField(raw, "turn", "turnId", "id")
	if turnID == "" {
		if req.TurnID != "" {
			turnID = req.TurnID
		} else {
			turnID = "trn_" + uuid.NewString()
		}
	}
	w.procMu.Lock()
	w.activeTurnID = turnID
	w.needsDefaultMode = isPlanMode
	w.recordTurnHistoryLocked(turnID)
	if req.TurnID != "" && req.TurnID != turnID {
		if w.turnIDToSynthetic == nil {
			w.turnIDToSynthetic = make(map[string]string)
		}
		w.turnIDToSynthetic[turnID] = req.TurnID
	}
	if !meta.consumed {
		w.pendingTurns[turnID] = meta
		if req.TurnID != "" && req.TurnID != turnID && w.pendingTurns[req.TurnID] == meta {
			delete(w.pendingTurns, req.TurnID)
		}
	}
	w.procMu.Unlock()
	return turnID, nil
}

func (w *codexAppServerWorker) SteerTurn(ctx context.Context, turnID, text string) error {
	if err := w.ensureStarted(ctx); err != nil {
		return err
	}
	w.touch()
	w.procMu.Lock()
	tid := w.threadID
	if turnID == "" {
		turnID = w.activeTurnID
	}
	w.procMu.Unlock()

	input := []map[string]any{{"type": "text", "text": WorkPrompt(w.EngineID(), w.currentApprovalPolicy(), text)}}
	_, err := w.callWithRetry(ctx, "turn/steer", map[string]any{
		"threadId":       tid,
		"expectedTurnId": turnID,
		"input":          input,
	})
	if err != nil && isRPCCodeError(err, -32602) {
		_, err = w.callWithRetry(ctx, "turn/steer", map[string]any{
			"threadId": tid,
			"turnId":   turnID,
			"input":    input,
		})
	}
	if err == nil {
		w.emit(protocol.EventTurnSteered, turnID, "", map[string]any{"text": text})
	}
	return err
}

func (w *codexAppServerWorker) InterruptTurn(ctx context.Context, turnID string) error {
	w.procMu.Lock()
	running := w.running
	tid := w.threadID
	if turnID == "" {
		turnID = w.activeTurnID
	}
	w.activeTurnID = ""
	if turnID == "" || w.activeCompactTurnID == turnID {
		w.stopCompactGraceTimerLocked()
		w.activeCompactTurnID = ""
	}
	w.procMu.Unlock()

	w.CancelPendingApprovals(turnID, "turn_interrupted")
	if !running {
		w.flushActiveTools(turnID, "cancelled", true)
		return nil
	}
	w.touch()
	_, err := w.callWithRetry(ctx, "turn/interrupt", map[string]any{
		"threadId": tid,
		"turnId":   turnID,
	})
	if err == nil {
		w.flushActiveTools(turnID, "cancelled", true)
		w.emit(protocol.EventTurnInterrupted, turnID, "", map[string]any{"reason": "user_interrupt"})
	}
	return err
}

func (w *codexAppServerWorker) CancelPendingApprovals(turnID, reason string) {
	if strings.TrimSpace(reason) == "" {
		reason = "cancelled"
	}
	var cancelled []*activeApproval
	w.apprMu.Lock()
	for id, appr := range w.pendingApproval {
		if turnID != "" && appr.turnID != "" && appr.turnID != turnID {
			continue
		}
		if appr.resolved {
			delete(w.pendingApproval, id)
			continue
		}
		appr.resolved = true
		if appr.timer != nil {
			appr.timer.Stop()
		}
		delete(w.pendingApproval, id)
		cancelled = append(cancelled, appr)
	}
	w.apprMu.Unlock()

	for _, appr := range cancelled {
		_ = w.sendJSONRPCResponse(appr.rpcID, buildServerRequestResponse(appr.method, appr.rawParams, "cancel", nil))
		if w.cb.OnApprovalResolved != nil {
			w.cb.OnApprovalResolved(appr.approvalID, "cancel", reason)
		}
		w.emit(protocol.EventApprovalResolved, appr.turnID, "", map[string]any{
			"approval_id": appr.approvalID,
			"decision":    "cancel",
			"resolved_by": reason,
		})
	}
}

func (w *codexAppServerWorker) ResolveApproval(ctx context.Context, approvalID, decision, steerText string) error {
	return w.ResolveApprovalWithAnswers(ctx, approvalID, decision, steerText, nil)
}

func (w *codexAppServerWorker) ResolveApprovalWithAnswers(ctx context.Context, approvalID, decision, steerText string, answers map[string][]string) error {
	return w.ResolveApprovalWithAnswersBy(ctx, approvalID, decision, steerText, answers, "user")
}

func (w *codexAppServerWorker) ResolveApprovalWithAnswersBy(ctx context.Context, approvalID, decision, steerText string, answers map[string][]string, resolvedBy string) error {
	resolvedBy = strings.TrimSpace(resolvedBy)
	if resolvedBy == "" {
		resolvedBy = "user"
	}
	w.apprMu.Lock()
	appr, ok := w.pendingApproval[approvalID]
	if !ok || appr.resolved {
		w.apprMu.Unlock()
		return fmt.Errorf("approval %s not pending", approvalID)
	}
	appr.resolved = true
	if appr.timer != nil {
		appr.timer.Stop()
	}
	delete(w.pendingApproval, approvalID)
	w.apprMu.Unlock()

	result := buildServerRequestResponse(appr.method, appr.rawParams, decision, answers)
	if err := w.sendJSONRPCResponse(appr.rpcID, result); err != nil {
		return err
	}
	if w.cb.OnApprovalResolved != nil {
		w.cb.OnApprovalResolved(approvalID, decision, resolvedBy)
	}
	w.emit(protocol.EventApprovalResolved, appr.turnID, "", map[string]any{
		"approval_id": approvalID,
		"decision":    decision,
		"resolved_by": resolvedBy,
	})
	if decision == "deny_and_steer" && strings.TrimSpace(steerText) != "" {
		_ = w.SteerTurn(ctx, appr.turnID, steerText)
	}
	return nil
}

func buildServerRequestResponse(method string, rawParams map[string]any, decision string, answers map[string][]string) map[string]any {
	decLower := strings.ToLower(strings.TrimSpace(decision))
	switch method {
	case "item/tool/requestUserInput":
		ansMap := map[string]any{}
		if decLower != "deny" && decLower != "decline" && decLower != "cancel" && decLower != "deny_and_steer" {
			for qid, vals := range answers {
				if vals == nil {
					vals = []string{}
				}
				ansMap[qid] = map[string]any{"answers": vals}
			}
		}
		return map[string]any{"answers": ansMap}

	case "item/permissions/requestApproval":
		codexDec := mapDecisionToCodex(decision)
		if codexDec == "accept" || codexDec == "acceptForSession" {
			var perms any = map[string]any{}
			if rawParams != nil && rawParams["permissions"] != nil {
				perms = rawParams["permissions"]
			}
			scope := "turn"
			if codexDec == "acceptForSession" {
				scope = "session"
			}
			return map[string]any{
				"permissions": perms,
				"scope":       scope,
			}
		}
		return map[string]any{
			"permissions": map[string]any{},
			"scope":       "turn",
		}

	case "mcpServer/elicitation/request":
		action := "decline"
		switch decLower {
		case "allow_once", "accept", "approve", "allow_session", "acceptforsession", "allow_rule":
			action = "accept"
		case "cancel":
			action = "cancel"
		}
		var content any
		if action == "accept" {
			schema := extractRequestedSchema(rawParams)
			if len(answers) > 0 {
				content = coerceElicitationAnswers(answers, schema)
			} else if schema != nil {
				content = map[string]any{}
			}
		}
		return map[string]any{
			"action":  action,
			"content": content,
			"_meta":   nil,
		}

	case "execCommandApproval", "applyPatchApproval":
		dec := "denied"
		switch decLower {
		case "allow_once", "accept", "approve", "approved":
			dec = "approved"
		case "allow_session", "acceptforsession", "allow_rule", "approved_for_session":
			dec = "approved_for_session"
		case "cancel", "abort":
			dec = "abort"
		}
		return map[string]any{"decision": dec}

	default:
		return map[string]any{"decision": mapDecisionToCodex(decision)}
	}
}

func mapDecisionToCodex(decision string) string {
	switch strings.ToLower(strings.TrimSpace(decision)) {
	case "allow_once", "accept", "approve":
		return "accept"
	case "allow_session", "acceptforsession", "allow_rule":
		return "acceptForSession"
	case "cancel":
		return "cancel"
	default:
		return "decline"
	}
}

func (w *codexAppServerWorker) callWithRetry(ctx context.Context, method string, params any) (json.RawMessage, error) {
	backoff := 100 * time.Millisecond
	for attempt := 0; attempt < 4; attempt++ {
		res, rpcErr, err := w.callOnce(ctx, method, params)
		if err != nil {
			return nil, err
		}
		if rpcErr == nil {
			return res, nil
		}
		// -32001 Server overloaded: exponential backoff retry per Codex app-server protocol.
		if rpcErr.Code == -32001 && attempt < 3 {
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-time.After(backoff):
				backoff *= 2
				continue
			}
		}
		return nil, &rpcCallError{
			Method:  method,
			Code:    rpcErr.Code,
			Message: rpcErr.Message,
		}
	}
	return nil, fmt.Errorf("codex rpc %s exhausted retries", method)
}

func (w *codexAppServerWorker) callOnce(ctx context.Context, method string, params any) (json.RawMessage, *rpcErrorObj, error) {
	id := w.nextReqID.Add(1)
	ch := make(chan rpcResponseMsg, 1)

	w.callsMu.Lock()
	w.pendingCalls[id] = ch
	w.callsMu.Unlock()

	defer func() {
		w.callsMu.Lock()
		delete(w.pendingCalls, id)
		w.callsMu.Unlock()
	}()

	req := map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"method":  method,
		"params":  params,
	}
	if err := w.writeJSONLine(req); err != nil {
		return nil, nil, err
	}

	select {
	case <-ctx.Done():
		return nil, nil, ctx.Err()
	case resp := <-ch:
		return resp.Result, resp.Err, nil
	}
}

func (w *codexAppServerWorker) sendNotify(method string, params any) error {
	return w.writeJSONLine(map[string]any{
		"jsonrpc": "2.0",
		"method":  method,
		"params":  params,
	})
}

func (w *codexAppServerWorker) sendJSONRPCResponse(rawID json.RawMessage, result any) error {
	return w.writeJSONLine(map[string]any{
		"jsonrpc": "2.0",
		"id":      rawID,
		"result":  result,
	})
}

func (w *codexAppServerWorker) writeJSONLine(v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	data = append(data, '\n')

	w.procMu.Lock()
	stdin := w.stdin
	w.procMu.Unlock()
	if stdin == nil {
		return errors.New("codex stdin unavailable")
	}

	w.writeMu.Lock()
	defer w.writeMu.Unlock()
	_, err = stdin.Write(data)
	return err
}

func (w *codexAppServerWorker) drainStderr(r io.Reader) {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	for sc.Scan() {
		// Suppress raw stderr noise unless critical.
	}
}

type incomingJSONRPC struct {
	ID     json.RawMessage `json:"id,omitempty"`
	Method string          `json:"method,omitempty"`
	Params json.RawMessage `json:"params,omitempty"`
	Result json.RawMessage `json:"result,omitempty"`
	Error  *rpcErrorObj    `json:"error,omitempty"`
}

func (w *codexAppServerWorker) readStdoutLoop(r io.Reader, ownerCmd *exec.Cmd) {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 0, 64*1024), 8*1024*1024)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" {
			continue
		}
		var msg incomingJSONRPC
		if err := json.Unmarshal([]byte(line), &msg); err != nil {
			continue
		}
		w.touch()

		// 1. Response to our outgoing JSON-RPC call (Method == "" && ID != nil).
		if msg.Method == "" && len(msg.ID) > 0 {
			var numID int64
			if err := json.Unmarshal(msg.ID, &numID); err == nil {
				w.callsMu.Lock()
				ch, ok := w.pendingCalls[numID]
				if ok {
					delete(w.pendingCalls, numID)
				}
				w.callsMu.Unlock()
				if ok {
					ch <- rpcResponseMsg{Result: msg.Result, Err: msg.Error}
				}
			}
			continue
		}

		// 2. Server-initiated request requiring response (Method != "" && ID != nil) -> Approval Bridge!
		if msg.Method != "" && len(msg.ID) > 0 {
			w.handleServerRequest(msg)
			continue
		}

		// 3. Server notification (Method != "" && ID == nil) -> Map to MewHub Event Stream!
		if msg.Method != "" {
			w.handleNotification(msg.Method, msg.Params)
		}
	}

	// Process exited; mark not running if this was still the active process.
	var flushedErrs []struct{ turnID, msg string }
	var shouldFlushTools, wasClosed bool
	w.procMu.Lock()
	if w.cmd == ownerCmd {
		for tid, emsg := range w.pendingTurnError {
			if emsg != "" {
				flushedErrs = append(flushedErrs, struct{ turnID, msg string }{tid, emsg})
			}
		}
		w.pendingTurnError = nil
		w.running = false
		w.cmd = nil
		w.stdin = nil
		w.activeTurnID = ""
		w.stopCompactGraceTimerLocked()
		w.activeCompactTurnID = ""
		w.pendingTurns = make(map[string]*pendingTurnMeta)
		w.lastPendingTurn = nil
		w.pendingFileChanges = make(map[string]map[string]any)
		w.pendingSpawnAgentIDs = nil
		w.turnIDToSynthetic = make(map[string]string)
		shouldFlushTools = true
		wasClosed = w.closed
	}
	w.procMu.Unlock()
	if shouldFlushTools {
		if wasClosed {
			w.flushActiveTools("", "cancelled", true)
		} else {
			w.flushActiveTools("", "failed", true)
		}
	}
	for _, fe := range flushedErrs {
		w.emit(protocol.EventSystemNotice, fe.turnID, "", map[string]any{
			"severity": "error",
			"code":     "codex_error",
			"message":  fe.msg,
		})
	}
}

func (w *codexAppServerWorker) handleServerRequest(msg incomingJSONRPC) {
	var params map[string]any
	_ = json.Unmarshal(msg.Params, &params)
	if params == nil {
		params = map[string]any{}
	}

	// Dynamic client tools are unsupported — reply immediately so Codex never hangs.
	if msg.Method == "item/tool/call" {
		_ = w.sendJSONRPCResponse(msg.ID, map[string]any{
			"errorMessage": "client dynamic tools are not supported",
			"success":      false,
		})
		return
	}

	kind := "command"
	title := ""
	cmdStr := firstString(params, "command", "cmd", "parsedCmd")
	diffPreview := firstString(params, "diff", "patch")
	var questions []map[string]any
	var requestedSchema map[string]any
	turnID := extractTurnID(params)
	if turnID == "" {
		w.procMu.Lock()
		turnID = w.activeTurnID
		w.procMu.Unlock()
	}

	switch {
	case msg.Method == "item/tool/requestUserInput":
		kind = "user_input"
		questions = extractQuestions(params["questions"])
		if len(questions) > 0 {
			hdr := firstString(questions[0], "header")
			qtxt := firstString(questions[0], "question")
			switch {
			case hdr != "" && qtxt != "":
				title = hdr + ": " + qtxt
			case qtxt != "":
				title = qtxt
			case hdr != "":
				title = hdr
			}
		}
		if title == "" {
			title = firstString(params, "title", "message", "prompt")
		}
		if title == "" {
			title = "Agent requested user input"
		}
		cmdStr = title

	case strings.Contains(msg.Method, "fileChange") || msg.Method == "applyPatchApproval":
		kind = "file_change"
		reqItemID := firstString(params, "itemId", "item_id")
		var cachedItem map[string]any
		if reqItemID != "" {
			w.procMu.Lock()
			cachedItem = w.pendingFileChanges[reqItemID]
			w.procMu.Unlock()
		}
		paths, summarizedDiff, reason := summarizeFileChange(params, cachedItem)
		grantRoot := firstString(params, "grantRoot", "grant_root")
		if grantRoot == "" && cachedItem != nil {
			grantRoot = firstString(cachedItem, "grantRoot", "grant_root")
		}
		if diffPreview == "" {
			diffPreview = summarizedDiff
		}
		if cmdStr == "" {
			if len(paths) > 0 {
				cmdStr = strings.Join(paths, ", ")
			} else if grantRoot != "" {
				cmdStr = grantRoot
			} else if p := firstString(params, "path"); p != "" {
				cmdStr = p
			} else if cachedItem != nil {
				cmdStr = firstString(cachedItem, "path")
			}
		}
		switch {
		case reason != "" && len(paths) > 0 && !strings.Contains(reason, paths[0]):
			title = reason + " (" + strings.Join(paths, ", ") + ")"
		case reason != "":
			title = reason
		case len(paths) == 1:
			title = "Edit " + paths[0]
		case len(paths) > 1:
			title = fmt.Sprintf("Edit %d files: %s", len(paths), strings.Join(paths, ", "))
		case grantRoot != "":
			title = "File changes under " + grantRoot
		case cmdStr != "":
			title = cmdStr
		default:
			title = "Workspace file change"
		}

	case msg.Method == "mcpServer/elicitation/request" || strings.Contains(msg.Method, "mcp") || strings.Contains(msg.Method, "elicitation"):
		kind = "mcp_tool"
		srvName := firstString(params, "serverName", "server_name", "server")
		msgText := firstString(params, "message", "prompt", "description", "title")
		switch {
		case srvName != "" && msgText != "":
			title = srvName + ": " + msgText
		case msgText != "":
			title = msgText
		case srvName != "":
			title = srvName
		default:
			title = "MCP server request"
		}
		if cmdStr == "" {
			cmdStr = title
		}
		if msg.Method == "mcpServer/elicitation/request" {
			requestedSchema = extractRequestedSchema(params)
			if requestedSchema != nil {
				if _, hasSnake := params["requested_schema"]; !hasSnake {
					params["requested_schema"] = requestedSchema
				}
				questions = extractQuestionsFromSchema(requestedSchema)
			}
		}

	case msg.Method == "item/permissions/requestApproval" || strings.Contains(msg.Method, "permission"):
		kind = "permission_escalation"
		reason := firstString(params, "reason", "title", "message")
		cwd := firstString(params, "cwd")
		permSummary := summarizePermissions(params["permissions"])
		var parts []string
		if reason != "" {
			parts = append(parts, reason)
		}
		if permSummary != "" {
			parts = append(parts, permSummary)
		}
		if cwd != "" {
			parts = append(parts, "cwd="+cwd)
		}
		title = strings.Join(parts, " | ")
		if title == "" {
			title = "Permission escalation request"
		}
		if cmdStr == "" {
			cmdStr = title
		}

	default:
		title = firstString(params, "title", "reason")
		if title == "" {
			title = cmdStr
		}
	}

	var risk sandbox.RiskAssessment
	switch kind {
	case "command":
		risk = sandbox.ClassifyCommand(cmdStr, w.cfg.WorkspacePath)
	case "file_change":
		risk = sandbox.RiskAssessment{Level: sandbox.RiskL1, Reasons: []string{"workspace file edit"}}
	case "user_input":
		risk = sandbox.RiskAssessment{Level: sandbox.RiskL1, Reasons: []string{"agent requested user input"}}
	default:
		risk = sandbox.RiskAssessment{Level: sandbox.RiskL2, Reasons: []string{"external tool or permission request"}}
	}

	// Enforce approval policy (user_input NEVER auto-approves, and mcpServer/elicitation/request
	// only skips auto-approval when it has schema-derived questions or URL mode).
	curPolicy := w.currentApprovalPolicy()
	mode := strings.ToLower(strings.TrimSpace(firstString(params, "mode")))
	elicitationInteractive := msg.Method == "mcpServer/elicitation/request" && (len(questions) > 0 || mode == "url")
	if kind != "user_input" && !elicitationInteractive {
		if curPolicy == "plan" && risk.Level != sandbox.RiskL0 {
			_ = w.sendJSONRPCResponse(msg.ID, buildServerRequestResponse(msg.Method, params, "deny", nil))
			w.emit(protocol.EventApprovalResolved, turnID, "", map[string]any{
				"approval_id": "plan_" + uuid.NewString(),
				"kind":        kind,
				"method":      msg.Method,
				"risk_level":  string(risk.Level),
				"decision":    "deny",
				"resolved_by": "policy_plan",
			})
			return
		}
		if sandbox.ShouldAutoApprove(curPolicy, risk.Level) {
			autoDec := "allow_once"
			if sandbox.IsFullBypassPolicy(curPolicy) {
				autoDec = "allow_session"
			}
			_ = w.sendJSONRPCResponse(msg.ID, buildServerRequestResponse(msg.Method, params, autoDec, nil))
			w.emit(protocol.EventApprovalResolved, turnID, "", map[string]any{
				"approval_id": "auto_" + uuid.NewString(),
				"kind":        kind,
				"method":      msg.Method,
				"risk_level":  string(risk.Level),
				"decision":    autoDec,
				"resolved_by": "policy_auto",
			})
			return
		}
	}

	approvalTimeout := w.cfg.ApprovalTimeout
	if approvalTimeout <= 0 {
		approvalTimeout = DefaultApprovalTimeout
	}
	approvalID := "apr_" + uuid.NewString()
	expiresAt := time.Now().Add(approvalTimeout).UnixMilli()

	appr := &activeApproval{
		approvalID: approvalID,
		rpcID:      msg.ID,
		turnID:     turnID,
		method:     msg.Method,
		rawParams:  params,
	}
	// Anti-zombie 30-minute timeout automatically replies with schema-appropriate decline if unanswered.
	w.apprMu.Lock()
	w.pendingApproval[approvalID] = appr
	appr.timer = time.AfterFunc(approvalTimeout, func() {
		w.apprMu.Lock()
		if appr.resolved {
			w.apprMu.Unlock()
			return
		}
		appr.resolved = true
		delete(w.pendingApproval, approvalID)
		w.apprMu.Unlock()

		_ = w.sendJSONRPCResponse(appr.rpcID, buildServerRequestResponse(appr.method, appr.rawParams, "deny", nil))
		if w.cb.OnApprovalResolved != nil {
			w.cb.OnApprovalResolved(approvalID, "deny", "timeout")
		}
		w.emit(protocol.EventApprovalResolved, turnID, "", map[string]any{
			"approval_id": approvalID,
			"decision":    "deny",
			"resolved_by": "timeout",
		})
	})
	w.apprMu.Unlock()

	if w.cb.OnApprovalRequest != nil {
		w.cb.OnApprovalRequest(ApprovalNotice{
			ApprovalID:  approvalID,
			SessionID:   w.cfg.SessionID,
			TurnID:      turnID,
			RPCID:       string(msg.ID),
			Kind:        kind,
			Method:      msg.Method,
			Title:       title,
			Command:     cmdStr,
			DiffPreview: diffPreview,
			RiskLevel:   string(risk.Level),
			RiskReasons: risk.Reasons,
			Questions:   questions,
			RawParams:   params,
			ExpiresAt:   expiresAt,
		})
	}

	// Do not emit EventApprovalRequested if OnApprovalRequest synchronously auto-resolved it.
	w.apprMu.Lock()
	curAppr, stillPending := w.pendingApproval[approvalID]
	alreadyResolved := !stillPending || curAppr.resolved
	w.apprMu.Unlock()
	if alreadyResolved {
		return
	}

	evPayload := map[string]any{
		"approval_id":  approvalID,
		"kind":         kind,
		"method":       msg.Method,
		"title":        title,
		"risk_level":   string(risk.Level),
		"risk_reasons": risk.Reasons,
		"command":      cmdStr,
		"diff_preview": diffPreview,
		"expires_at":   expiresAt,
	}
	if len(questions) > 0 {
		evPayload["questions"] = questions
	}
	if requestedSchema != nil {
		evPayload["requested_schema"] = requestedSchema
	}
	w.emit(protocol.EventApprovalRequested, turnID, "", evPayload)
}

func (w *codexAppServerWorker) subagentIDForThread(threadID string) string {
	w.procMu.Lock()
	defer w.procMu.Unlock()
	if id := w.threadToAgentID[threadID]; id != "" {
		return id
	}
	// If spawn call(s) started without receiverThreadIds yet, FIFO-bind the
	// next child thread notification so we never split into collab:* + sub_*.
	if len(w.pendingSpawnAgentIDs) > 0 {
		id := w.pendingSpawnAgentIDs[0]
		w.pendingSpawnAgentIDs = w.pendingSpawnAgentIDs[1:]
		if w.threadToAgentID == nil {
			w.threadToAgentID = make(map[string]string)
		}
		w.threadToAgentID[threadID] = id
		return id
	}
	return "sub_" + threadID
}

func (w *codexAppServerWorker) markCollabCompleted(canonicalID string) bool {
	if canonicalID == "" {
		return true
	}
	w.procMu.Lock()
	defer w.procMu.Unlock()
	if w.completedCollabAgents == nil {
		w.completedCollabAgents = make(map[string]bool)
	}
	if w.completedCollabAgents[canonicalID] {
		return false
	}
	w.completedCollabAgents[canonicalID] = true
	return true
}

func (w *codexAppServerWorker) matchPendingUserShellLocked(iid string, item map[string]any) *codexPendingShell {
	if len(w.pendingUserShells) == 0 {
		return nil
	}
	if iid != "" {
		for _, ps := range w.pendingUserShells {
			if ps.itemID == iid {
				return ps
			}
		}
	}
	src := firstString(item, "source")
	if src == "userShell" || src == "" {
		for _, ps := range w.pendingUserShells {
			if ps.itemID == "" {
				if iid != "" {
					ps.itemID = iid
				}
				return ps
			}
		}
	}
	return nil
}

func (w *codexAppServerWorker) finishPendingUserShell(iid string, item map[string]any) {
	w.procMu.Lock()
	matched := w.matchPendingUserShellLocked(iid, item)
	if matched == nil {
		w.procMu.Unlock()
		return
	}
	for i, ps := range w.pendingUserShells {
		if ps == matched {
			w.pendingUserShells = append(w.pendingUserShells[:i], w.pendingUserShells[i+1:]...)
			break
		}
	}
	stdoutStr := matched.stdoutBuf.String()
	stderrStr := matched.stderrBuf.String()
	w.procMu.Unlock()

	exitCode, hasExit := int64FromMapAny(item, "exitCode", "exit_code")
	if !hasExit {
		st := strings.ToLower(strings.TrimSpace(firstString(item, "status")))
		if st == "failed" || st == "error" {
			exitCode = 1
		}
	}
	agg := firstString(item, "aggregatedOutput", "output")
	out := agg
	if out == "" {
		out = stdoutStr + stderrStr
	}
	if stdoutStr == "" && stderrStr == "" && agg != "" {
		stdoutStr = agg
	}
	res := ShellCommandResult{
		ExitCode: int(exitCode),
		Stdout:   stdoutStr,
		Stderr:   stderrStr,
		Output:   out,
	}
	matched.startedOnce.Do(func() { close(matched.startedCh) })
	matched.doneOnce.Do(func() { matched.doneCh <- res })
}

func (w *codexAppServerWorker) resolveCollabCanonicalID(itemID string, item map[string]any) (string, bool) {
	recv := extractReceiverThreadIDs(item)
	agentPath := strings.TrimLeft(strings.TrimSpace(firstString(item, "agentPath", "agent_path")), "/")
	pathKey := ""
	if agentPath != "" {
		pathKey = "collab:" + agentPath
	}
	fallbackName := firstString(item, "name", "agentName", "agent_name", "agentPath", "agent_path", "role", "title")
	fallbackID := CanonicalCollabAgentID(itemID, item, fallbackName)

	w.procMu.Lock()
	defer w.procMu.Unlock()
	if len(recv) == 1 && recv[0] != "" {
		if existing := w.threadToAgentID[recv[0]]; existing != "" {
			return existing, true
		}
	}
	if pathKey != "" {
		if existing := w.agentPathToAgentID[pathKey]; existing != "" {
			return existing, true
		}
	}
	if _, ok := w.seenCollabAgents[fallbackID]; ok {
		return fallbackID, true
	}
	return fallbackID, false
}

func (w *codexAppServerWorker) recordCollabMapping(item map[string]any, canonicalID string) {
	if canonicalID == "" {
		return
	}
	recv := extractReceiverThreadIDs(item)
	agentPath := strings.TrimLeft(strings.TrimSpace(firstString(item, "agentPath", "agent_path")), "/")
	pathKey := ""
	if agentPath != "" {
		pathKey = "collab:" + agentPath
	}
	if len(recv) == 0 && pathKey == "" {
		return
	}
	w.procMu.Lock()
	if pathKey != "" {
		if w.agentPathToAgentID == nil {
			w.agentPathToAgentID = make(map[string]string)
		}
		w.agentPathToAgentID[pathKey] = canonicalID
	}
	if len(recv) > 0 {
		if w.threadToAgentID == nil {
			w.threadToAgentID = make(map[string]string)
		}
		for _, tid := range recv {
			w.threadToAgentID[tid] = canonicalID
		}
		if len(w.pendingSpawnAgentIDs) > 0 {
			filtered := w.pendingSpawnAgentIDs[:0]
			for _, pid := range w.pendingSpawnAgentIDs {
				if pid != canonicalID {
					filtered = append(filtered, pid)
				}
			}
			w.pendingSpawnAgentIDs = filtered
		}
	}
	w.procMu.Unlock()
}

func (w *codexAppServerWorker) enqueuePendingSpawn(canonicalID string) {
	if canonicalID == "" {
		return
	}
	w.procMu.Lock()
	defer w.procMu.Unlock()
	for _, id := range w.pendingSpawnAgentIDs {
		if id == canonicalID {
			return
		}
	}
	w.pendingSpawnAgentIDs = append(w.pendingSpawnAgentIDs, canonicalID)
}

func (w *codexAppServerWorker) ensureAgentStartedAt(agentID string, now int64) int64 {
	if agentID == "" {
		return now
	}
	w.procMu.Lock()
	defer w.procMu.Unlock()
	if w.agentStartedAt == nil {
		w.agentStartedAt = make(map[string]int64)
	}
	if ts, ok := w.agentStartedAt[agentID]; ok && ts > 0 {
		return ts
	}
	w.agentStartedAt[agentID] = now
	return now
}

func (w *codexAppServerWorker) markCollabSeen(canonicalID string) bool {
	if canonicalID == "" {
		return true
	}
	w.procMu.Lock()
	defer w.procMu.Unlock()
	if w.seenCollabAgents == nil {
		w.seenCollabAgents = make(map[string]struct{})
	}
	if _, ok := w.seenCollabAgents[canonicalID]; ok {
		return false
	}
	w.seenCollabAgents[canonicalID] = struct{}{}
	return true
}

func (w *codexAppServerWorker) markWarningSeen(msg string) bool {
	key := strings.TrimSpace(msg)
	if key == "" {
		return false
	}
	w.procMu.Lock()
	defer w.procMu.Unlock()
	if w.seenWarnings == nil {
		w.seenWarnings = make(map[string]struct{})
	}
	if _, ok := w.seenWarnings[key]; ok {
		return false
	}
	w.seenWarnings[key] = struct{}{}
	return true
}

func (w *codexAppServerWorker) appendSubagentOutput(agentID, delta string) string {
	w.procMu.Lock()
	defer w.procMu.Unlock()
	if w.subagentOutputs == nil {
		w.subagentOutputs = make(map[string]string)
	}
	combined := w.subagentOutputs[agentID] + delta
	if runes := []rune(combined); len(runes) > 8000 {
		combined = string(runes[:8000]) + "…"
	}
	w.subagentOutputs[agentID] = combined
	return combined
}

func (w *codexAppServerWorker) setSubagentOutput(agentID, text string) string {
	if runes := []rune(text); len(runes) > 8000 {
		text = string(runes[:8000]) + "…"
	}
	w.procMu.Lock()
	if w.subagentOutputs == nil {
		w.subagentOutputs = make(map[string]string)
	}
	w.subagentOutputs[agentID] = text
	w.procMu.Unlock()
	return text
}

func (w *codexAppServerWorker) getSubagentOutput(agentID string) string {
	w.procMu.Lock()
	defer w.procMu.Unlock()
	return w.subagentOutputs[agentID]
}

func extractNotifThreadID(p map[string]any) string {
	if id := firstString(p, "threadId", "thread_id"); id != "" {
		return id
	}
	if thObj, ok := p["thread"].(map[string]any); ok {
		return firstString(thObj, "id", "threadId", "thread_id")
	}
	return ""
}

func normalizeErrKey(msg string) string {
	return strings.Join(strings.Fields(strings.ToLower(strings.TrimSpace(msg))), " ")
}

func (w *codexAppServerWorker) handleChildThreadNotification(method, childThreadID, turnID string, p map[string]any) {
	agentID := w.subagentIDForThread(childThreadID)
	now := time.Now().UnixMilli()
	startedAt := w.ensureAgentStartedAt(agentID, now)
	switch method {
	case "item/agentMessage/delta", "item/plan/delta":
		delta := firstString(p, "delta", "text")
		if delta == "" {
			return
		}
		preview := w.appendSubagentOutput(agentID, delta)
		w.emit(protocol.EventAgentOutput, turnID, agentID, map[string]any{
			"agent_id":       agentID,
			"thread_id":      childThreadID,
			"delta":          delta,
			"output_preview": preview,
			"started_at":     startedAt,
			"updated_at":     now,
		})
	case "item/completed":
		item, _ := p["item"].(map[string]any)
		if item == nil {
			item = p
		}
		it := strings.ToLower(firstString(item, "type"))
		if it == "agentmessage" || it == "agent_message" {
			text := extractNestedText(item, "text", "content", "message", "summary")
			if text == "" {
				return
			}
			preview := w.setSubagentOutput(agentID, text)
			w.emit(protocol.EventAgentOutput, turnID, agentID, map[string]any{
				"agent_id":       agentID,
				"thread_id":      childThreadID,
				"text":           text,
				"output_preview": preview,
				"started_at":     startedAt,
				"updated_at":     now,
			})
		}
	case "turn/completed":
		status := strings.ToLower(strings.TrimSpace(firstString(p, "status")))
		if status == "" {
			if turnObj, ok := p["turn"].(map[string]any); ok {
				status = strings.ToLower(strings.TrimSpace(firstString(turnObj, "status")))
			}
		}
		completedAt := now
		if completedAt < startedAt {
			completedAt = startedAt
		}
		cachedOut := w.getSubagentOutput(agentID)
		errMsg := extractCodexErrorMessage(p)
		if status == "failed" || errMsg != "" {
			payload := map[string]any{
				"agent_id":     agentID,
				"thread_id":    childThreadID,
				"status":       "failed",
				"started_at":   startedAt,
				"updated_at":   completedAt,
				"completed_at": completedAt,
			}
			if errMsg != "" {
				payload["error"] = errMsg
				payload["output_preview"] = errMsg
				payload["current_action"] = errMsg
			} else if cachedOut != "" {
				payload["output_preview"] = cachedOut
			}
			w.emit(protocol.EventAgentFailed, turnID, agentID, payload)
		} else if status == "interrupted" || status == "cancelled" {
			payload := map[string]any{
				"agent_id":     agentID,
				"thread_id":    childThreadID,
				"status":       "cancelled",
				"started_at":   startedAt,
				"updated_at":   completedAt,
				"completed_at": completedAt,
			}
			if cachedOut != "" {
				payload["output_preview"] = cachedOut
			}
			w.emit(protocol.EventAgentFailed, turnID, agentID, payload)
		} else {
			payload := map[string]any{
				"agent_id":     agentID,
				"thread_id":    childThreadID,
				"status":       "completed",
				"started_at":   startedAt,
				"updated_at":   completedAt,
				"completed_at": completedAt,
			}
			if cachedOut != "" {
				payload["output_preview"] = cachedOut
			}
			evType := protocol.EventAgentCompleted
			if !w.markCollabCompleted(agentID) {
				evType = protocol.EventAgentUpdated
			}
			w.emit(evType, turnID, agentID, payload)
		}
	default:
		// Ignore child-thread warnings, deprecations, errors, tools, and turn lifecycle events.
		return
	}
}

func (w *codexAppServerWorker) handleNotification(method string, rawParams json.RawMessage) {
	var p map[string]any
	_ = json.Unmarshal(rawParams, &p)
	if p == nil {
		p = map[string]any{}
	}
	turnID := extractTurnID(p)
	notifThreadID := extractNotifThreadID(p)
	w.procMu.Lock()
	mainThreadID := w.threadID
	if turnID == "" && (notifThreadID == "" || mainThreadID == "" || notifThreadID == mainThreadID) {
		turnID = w.activeTurnID
	}
	w.procMu.Unlock()

	if notifThreadID != "" && mainThreadID != "" && notifThreadID != mainThreadID {
		w.handleChildThreadNotification(method, notifThreadID, turnID, p)
		return
	}
	itemID := firstString(p, "itemId", "item_id", "callId", "call_id")

	switch method {
	case "turn/started":
		payload := make(map[string]any, len(p)+6)
		for k, v := range p {
			payload[k] = v
		}
		if turnID != "" {
			payload["codex_turn_id"] = turnID
		}
		var meta *pendingTurnMeta
		var syntheticID string
		w.procMu.Lock()
		if turnID != "" && len(w.compactTurnChs) > 0 {
			w.activeCompactTurnID = turnID
			if w.activeTurnID == "" {
				w.activeTurnID = turnID
			}
			for _, ch := range w.compactTurnChs {
				select {
				case ch <- turnID:
				default:
				}
			}
			w.compactTurnChs = nil
			w.compactDoneChs = nil
		}
		if turnID != "" {
			if m, ok := w.pendingTurns[turnID]; ok {
				meta = m
				delete(w.pendingTurns, turnID)
			}
		}
		if meta == nil && w.lastPendingTurn != nil {
			meta = w.lastPendingTurn
			w.lastPendingTurn = nil
		}
		if meta != nil && !meta.consumed {
			meta.consumed = true
			if w.lastPendingTurn == meta {
				w.lastPendingTurn = nil
			}
			for k, m := range w.pendingTurns {
				if m == meta {
					delete(w.pendingTurns, k)
				}
			}
			if meta.syntheticTurnID != "" && meta.syntheticTurnID != turnID {
				syntheticID = meta.syntheticTurnID
				if w.turnIDToSynthetic == nil {
					w.turnIDToSynthetic = make(map[string]string)
				}
				w.turnIDToSynthetic[turnID] = syntheticID
			}
		} else {
			meta = nil
			if turnID != "" {
				syntheticID = w.turnIDToSynthetic[turnID]
			}
		}
		w.procMu.Unlock()
		if syntheticID != "" {
			payload["synthetic_turn_id"] = syntheticID
		}
		if meta != nil {
			if meta.prompt != "" {
				payload["prompt"] = meta.prompt
				payload["text"] = meta.prompt
			}
			if len(meta.images) > 0 {
				payload["attachments"] = meta.images
			}
			if meta.clientMsgID != "" {
				payload["client_msg_id"] = meta.clientMsgID
			}
		}
		w.emit(protocol.EventTurnStarted, turnID, "", payload)

	case "turn/completed", "turn/failed", "turn/interrupted":
		w.procMu.Lock()
		if w.activeTurnID == turnID || (turnID != "" && w.activeCompactTurnID == turnID) {
			w.activeTurnID = ""
		}
		if turnID == "" || w.activeCompactTurnID == turnID {
			w.stopCompactGraceTimerLocked()
			w.activeCompactTurnID = ""
		}
		pendingErr := ""
		if w.pendingTurnError != nil {
			pendingErr = w.pendingTurnError[turnID]
			delete(w.pendingTurnError, turnID)
		}
		syntheticID := ""
		if w.turnIDToSynthetic != nil && turnID != "" {
			syntheticID = w.turnIDToSynthetic[turnID]
			delete(w.turnIDToSynthetic, turnID)
		}
		w.procMu.Unlock()
		status := strings.ToLower(strings.TrimSpace(firstString(p, "status")))
		if status == "" {
			if turnObj, ok := p["turn"].(map[string]any); ok {
				status = strings.ToLower(strings.TrimSpace(firstString(turnObj, "status")))
			}
		}
		if method == "turn/failed" && status == "" {
			status = "failed"
		} else if method == "turn/interrupted" && status == "" {
			status = "interrupted"
		}
		errMsg := extractCodexErrorMessage(p)
		payload := make(map[string]any, len(p)+5)
		for k, v := range p {
			payload[k] = v
		}
		if turnID != "" {
			payload["codex_turn_id"] = turnID
		}
		if syntheticID != "" {
			payload["synthetic_turn_id"] = syntheticID
		}
		if status == "failed" || errMsg != "" {
			if errMsg == "" {
				errMsg = pendingErr
			}
			w.procMu.Lock()
			if w.failedTurnErrors == nil {
				w.failedTurnErrors = make(map[string]string)
			}
			if norm := normalizeErrKey(errMsg); norm != "" && turnID != "" {
				w.failedTurnErrors[turnID] = norm
			}
			w.procMu.Unlock()
			payload["error"] = errMsg
			payload["message"] = errMsg
			payload["status"] = "failed"
			w.flushActiveTools(turnID, "failed", true)
			w.emit(protocol.EventTurnFailed, turnID, "", payload)
		} else if status == "interrupted" || status == "cancelled" || status == "canceled" {
			w.flushActiveTools(turnID, "cancelled", true)
			w.emit(protocol.EventTurnInterrupted, turnID, "", payload)
		} else {
			if pendingErr != "" {
				w.emit(protocol.EventSystemNotice, turnID, "", map[string]any{
					"severity": "error",
					"code":     "codex_error",
					"message":  pendingErr,
				})
			}
			w.flushActiveTools(turnID, "completed", false)
			w.emit(protocol.EventTurnCompleted, turnID, "", payload)
		}

	case "item/agentMessage/delta", "item/plan/delta":
		delta := firstString(p, "delta", "text")
		if itemID == "" {
			if item, ok := p["item"].(map[string]any); ok {
				itemID = firstString(item, "id")
			}
		}
		if delta == "" {
			return
		}
		payload := map[string]any{
			"delta": delta,
		}
		if itemID != "" {
			payload["item_id"] = itemID
		}
		w.emit(protocol.EventMessageDelta, turnID, itemID, payload)

	case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
		w.emit(protocol.EventReasoningDelta, turnID, itemID, map[string]any{
			"delta": firstString(p, "delta", "text"),
		})

	case "item/commandExecution/outputDelta":
		delta := firstString(p, "delta", "chunk", "output")
		stream := firstString(p, "stream")
		if stream == "" {
			stream = "stdout"
		}
		w.procMu.Lock()
		if ps := w.matchPendingUserShellLocked(itemID, p); ps != nil {
			ps.startedOnce.Do(func() { close(ps.startedCh) })
			if strings.EqualFold(stream, "stderr") {
				ps.stderrBuf.WriteString(delta)
			} else {
				ps.stdoutBuf.WriteString(delta)
			}
		}
		w.procMu.Unlock()
		w.emit(protocol.EventToolOutputDelta, turnID, itemID, map[string]any{
			"delta":  delta,
			"stream": stream,
		})
		w.emit(protocol.EventTerminalChunk, turnID, itemID, map[string]any{
			"data":   delta,
			"stream": stream,
		})

	case "item/commandExecution/terminalInteraction":
		w.emit(protocol.EventTerminalChunk, turnID, itemID, map[string]any{
			"data": firstString(p, "stdin", "output", "text"),
		})

	case "item/fileChange/outputDelta", "item/mcpToolCall/progress":
		w.emit(protocol.EventToolOutputDelta, turnID, itemID, map[string]any{
			"delta": firstString(p, "delta", "message", "chunk", "output"),
		})

	case "thread/name/updated", "thread/updated":
		name := strings.TrimSpace(firstString(p, "threadName", "name", "thread_name"))
		if name == "" {
			if thObj, ok := p["thread"].(map[string]any); ok {
				name = strings.TrimSpace(firstString(thObj, "name", "threadName", "thread_name"))
			}
		}
		if name != "" && !IsGenericEngineTitle(name) && w.cb.OnTitleUpdated != nil {
			w.cb.OnTitleUpdated(name)
		}

	case "thread/compacted":
		w.emit(protocol.EventSystemNotice, turnID, itemID, map[string]any{
			"severity": "info",
			"code":     "context_compacted",
			"message":  "Context compacted.",
		})
		w.notifyCompactDone(turnID)

	case "model/rerouted":
		fromModel := firstString(p, "fromModel", "from_model")
		toModel := firstString(p, "toModel", "to_model")
		reason := firstString(p, "reason")
		msg := fmt.Sprintf("Model rerouted: %s -> %s", fromModel, toModel)
		if fromModel == "" && toModel != "" {
			msg = fmt.Sprintf("Model rerouted to %s", toModel)
		}
		if reason != "" {
			msg += " (" + reason + ")"
		}
		w.emit(protocol.EventSystemNotice, turnID, itemID, map[string]any{
			"severity":   "info",
			"code":       "model_rerouted",
			"message":    msg,
			"from_model": fromModel,
			"to_model":   toModel,
			"reason":     reason,
		})

	case "deprecationNotice":
		return

	case "warning", "configWarning":
		msg := strings.TrimSpace(firstString(p, "message", "summary", "text"))
		if msg == "" {
			return
		}
		lowerMsg := strings.ToLower(msg)
		if method == "configWarning" && strings.Contains(lowerMsg, "multi_agent") &&
			(strings.Contains(lowerMsg, "deprecat") || strings.Contains(lowerMsg, "multi_agent_v2") || strings.Contains(lowerMsg, "features")) {
			return
		}
		if method == "configWarning" && !w.markWarningSeen(msg) {
			return
		}
		w.emit(protocol.EventSystemNotice, turnID, itemID, map[string]any{
			"severity": "warning",
			"code":     strings.ToLower(method),
			"message":  msg,
		})

	case "turn/plan/updated":
		w.emit(protocol.EventPlanUpdated, turnID, "", p)

	case "turn/diff/updated":
		hasFiles := hasNonEmptySteps(p["files"])
		rawDiff := firstString(p, "diff", "patch")
		if !hasFiles && strings.TrimSpace(rawDiff) == "" {
			return
		}
		payload := make(map[string]any, len(p)+5)
		for k, v := range p {
			payload[k] = v
		}
		if !hasFiles && strings.TrimSpace(rawDiff) != "" {
			payload["raw_diff"] = rawDiff
			if files, totalAdd, totalDel := parseTurnUnifiedDiff(rawDiff); len(files) > 0 {
				payload["files"] = files
				payload["files_changed"] = len(files)
				payload["total_additions"] = totalAdd
				payload["total_deletions"] = totalDel
			}
		}
		w.emit(protocol.EventFileDiffUpdated, turnID, "", payload)

	case "thread/tokenUsage/updated":
		w.procMu.Lock()
		payload, nextTotal, ok := normalizeCodexTokenUsage(p, w.lastTokenUsageTotals)
		if nextTotal.seen {
			w.lastTokenUsageTotals = nextTotal
		}
		w.procMu.Unlock()
		if !ok {
			return
		}
		w.emit(protocol.EventUsageMetrics, turnID, "", payload)

	case "item/started":
		item, _ := p["item"].(map[string]any)
		if item == nil {
			return
		}
		iid := firstString(item, "id", "callId", "call_id", "toolCallId")
		if iid == "" {
			iid = itemID
		}
		itemType := firstString(item, "type")
		if IsCollabItemType(itemType) {
			tool := strings.ToLower(strings.TrimSpace(firstString(item, "tool", "action")))
			canonicalID, isKnown := w.resolveCollabCanonicalID(iid, item)
			if strings.HasPrefix(iid, "subagent-completed-") {
				w.recordCollabMapping(item, canonicalID)
				return
			}
			now := time.Now().UnixMilli()
			if isCollabControlTool(tool) {
				if !isKnown {
					return
				}
				w.recordCollabMapping(item, canonicalID)
				startedAt := w.ensureAgentStartedAt(canonicalID, now)
				payload := map[string]any{
					"agent_id":       canonicalID,
					"session_id":     w.cfg.SessionID,
					"turn_id":        turnID,
					"status":         "running",
					"current_action": tool,
					"started_at":     startedAt,
					"updated_at":     now,
				}
				if explicitName := CleanCollabAgentName(firstString(item, "name", "agentName", "agent_name", "agentPath", "agent_path")); explicitName != "" {
					payload["name"] = explicitName
				}
				w.emit(protocol.EventAgentUpdated, turnID, iid, payload)
				return
			}
			payload := BuildCollabAgentPayload(w.cfg.SessionID, turnID, iid, item, "running")
			payload["agent_id"] = canonicalID
			w.recordCollabMapping(item, canonicalID)
			startedAt := w.ensureAgentStartedAt(canonicalID, now)
			payload["started_at"] = startedAt
			payload["updated_at"] = now
			evType := protocol.EventAgentSpawned
			if !w.markCollabSeen(canonicalID) || isKnown {
				evType = protocol.EventAgentUpdated
			} else if len(extractReceiverThreadIDs(item)) == 0 && !isCollabControlTool(tool) && !strings.HasPrefix(iid, "subagent-completed-") {
				w.enqueuePendingSpawn(canonicalID)
			}
			w.emit(evType, turnID, iid, payload)
			return
		}
		switch strings.ToLower(itemType) {
		case "filechange", "file_change":
			kind := mapCodexItemKind(itemType)
			name := firstString(item, "tool", "name", "type")
			if !w.recordActiveTool(iid, turnID, kind, name) {
				return
			}
			if iid != "" {
				w.procMu.Lock()
				if w.pendingFileChanges == nil {
					w.pendingFileChanges = make(map[string]map[string]any)
				}
				w.pendingFileChanges[iid] = item
				w.procMu.Unlock()
			}
			w.emit(protocol.EventToolStarted, turnID, iid, map[string]any{
				"call_id":      iid,
				"kind":         kind,
				"title":        firstString(item, "command", "tool", "title", "query", "path", "review", "type"),
				"args_preview": firstString(item, "command", "query", "path", "review"),
				"item":         item,
			})
		case "commandexecution", "command_execution",
			"mcptoolcall", "mcp_tool_call",
			"websearch", "web_search",
			"dynamictoolcall", "dynamic_tool_call",
			"imageview", "image_view",
			"imagegeneration", "image_generation",
			"sleep",
			"enteredreviewmode", "entered_review_mode",
			"exitedreviewmode", "exited_review_mode":
			kind := mapCodexItemKind(itemType)
			name := firstString(item, "tool", "name", "type")
			if !w.recordActiveTool(iid, turnID, kind, name) {
				return
			}
			if strings.EqualFold(itemType, "commandexecution") || strings.EqualFold(itemType, "command_execution") {
				w.procMu.Lock()
				if ps := w.matchPendingUserShellLocked(iid, item); ps != nil {
					ps.startedOnce.Do(func() { close(ps.startedCh) })
				}
				w.procMu.Unlock()
			}
			w.emit(protocol.EventToolStarted, turnID, iid, map[string]any{
				"call_id":      iid,
				"kind":         kind,
				"title":        firstString(item, "command", "tool", "title", "query", "path", "review", "type"),
				"args_preview": firstString(item, "command", "query", "path", "review"),
				"item":         item,
			})
		}

	case "item/completed":
		// Authoritative terminal truth: always emit final completed item to supersede any delta drift.
		item, _ := p["item"].(map[string]any)
		if item == nil {
			item = p
		}
		iid := firstString(item, "id", "callId", "call_id", "toolCallId")
		if iid == "" {
			iid = itemID
		}
		itemType := firstString(item, "type")
		if IsCollabItemType(itemType) {
			tool := strings.ToLower(strings.TrimSpace(firstString(item, "tool", "action")))
			st := strings.ToLower(firstString(item, "status"))
			terminalStatus := "completed"
			evType := protocol.EventAgentCompleted
			if st == "failed" || st == "error" || st == "cancelled" || st == "canceled" {
				terminalStatus = normalizeTerminalToolStatus(st, true)
				evType = protocol.EventAgentFailed
			}
			canonicalID, isKnown := w.resolveCollabCanonicalID(iid, item)
			now := time.Now().UnixMilli()
			if isCollabControlTool(tool) {
				if !isKnown {
					return
				}
				w.recordCollabMapping(item, canonicalID)
				startedAt := w.ensureAgentStartedAt(canonicalID, now)
				if tool == "close_agent" || tool == "close" {
					completedAt := now
					if completedAt < startedAt {
						completedAt = startedAt
					}
					payload := map[string]any{
						"agent_id":       canonicalID,
						"session_id":     w.cfg.SessionID,
						"turn_id":        turnID,
						"status":         terminalStatus,
						"current_action": tool,
						"started_at":     startedAt,
						"updated_at":     completedAt,
						"completed_at":   completedAt,
					}
					if out := firstString(item, "output", "result", "text", "aggregatedOutput"); out != "" {
						payload["output_preview"] = out
					} else if cachedOut := w.getSubagentOutput(canonicalID); cachedOut != "" {
						payload["output_preview"] = cachedOut
					}
					if evType == protocol.EventAgentCompleted && !w.markCollabCompleted(canonicalID) {
						evType = protocol.EventAgentUpdated
					}
					w.emit(evType, turnID, iid, payload)
					return
				}
				payload := map[string]any{
					"agent_id":       canonicalID,
					"session_id":     w.cfg.SessionID,
					"turn_id":        turnID,
					"status":         "running",
					"current_action": tool,
					"started_at":     startedAt,
					"updated_at":     now,
				}
				if explicitName := CleanCollabAgentName(firstString(item, "name", "agentName", "agent_name", "agentPath", "agent_path")); explicitName != "" {
					payload["name"] = explicitName
				}
				if out := firstString(item, "output", "result", "text", "aggregatedOutput"); out != "" {
					payload["output_preview"] = out
				}
				w.emit(protocol.EventAgentUpdated, turnID, iid, payload)
				return
			}
			payload := BuildCollabAgentPayload(w.cfg.SessionID, turnID, iid, item, terminalStatus)
			payload["agent_id"] = canonicalID
			w.recordCollabMapping(item, canonicalID)
			w.markCollabSeen(canonicalID)
			startedAt := w.ensureAgentStartedAt(canonicalID, now)
			payload["started_at"] = startedAt
			payload["updated_at"] = now
			if out, _ := payload["output_preview"].(string); out == "" {
				if cachedOut := w.getSubagentOutput(canonicalID); cachedOut != "" {
					payload["output_preview"] = cachedOut
				}
			}
			// spawn_agent (and multi_agent_v2 bare call_* async spawn) completes as soon as the child thread starts;
			// keep it running until child turn/completed or subagent-completed-*.
			isAsyncSpawn := tool == "spawn_agent" || tool == "spawn" || (tool == "" && strings.HasPrefix(iid, "call_") && !strings.HasPrefix(iid, "subagent-completed-"))
			if isAsyncSpawn && evType == protocol.EventAgentCompleted {
				payload["status"] = "running"
				delete(payload, "completed_at")
				w.emit(protocol.EventAgentUpdated, turnID, iid, payload)
				return
			}
			if _, hasComp := payload["completed_at"]; hasComp {
				completedAt := now
				if ts, ok := int64FromMapAny(item, "completedAt", "completed_at"); ok && ts > 0 {
					completedAt = ts
				}
				if completedAt < startedAt {
					completedAt = startedAt
				}
				payload["completed_at"] = completedAt
				if now >= completedAt {
					payload["updated_at"] = now
				} else {
					payload["updated_at"] = completedAt
				}
			}
			if evType == protocol.EventAgentCompleted && !w.markCollabCompleted(canonicalID) {
				evType = protocol.EventAgentUpdated
			}
			w.emit(evType, turnID, iid, payload)
			return
		}
		switch strings.ToLower(itemType) {
		case "usermessage", "user_message", "functioncalloutput", "function_call_output", "hookprompt", "hook_prompt":
			return
		case "agentmessage", "agent_message":
			text := extractNestedText(item, "text", "content", "message", "summary")
			if text == "" {
				return
			}
			payload := map[string]any{
				"text": text,
				"item": item,
			}
			if iid != "" {
				payload["item_id"] = iid
			}
			w.emit(protocol.EventMessageCompleted, turnID, iid, payload)
		case "reasoning":
			w.emit(protocol.EventReasoningCompleted, turnID, iid, map[string]any{
				"text": extractNestedText(item, "summary", "text", "content"),
				"item": item,
			})
		case "plan":
			planText := extractNestedText(item, "text", "content")
			planPayload := make(map[string]any, len(item)+1)
			for k, v := range item {
				planPayload[k] = v
			}
			if !hasNonEmptySteps(planPayload["steps"]) && strings.TrimSpace(planText) != "" {
				if steps := parsePlanStepsFromText(planText); len(steps) > 0 {
					planPayload["steps"] = steps
				}
			}
			w.emit(protocol.EventPlanUpdated, turnID, iid, planPayload)
			if strings.TrimSpace(planText) != "" {
				w.emit(protocol.EventMessageCompleted, turnID, iid, map[string]any{
					"text": planText,
					"item": item,
				})
			}
		case "contextcompaction", "context_compaction":
			w.emit(protocol.EventSystemNotice, turnID, iid, map[string]any{
				"severity": "info",
				"code":     "context_compacted",
				"message":  "Context compacted.",
			})
			w.notifyCompactDone(turnID)
		case "enteredreviewmode", "entered_review_mode":
			msg := strings.TrimSpace(firstString(item, "review", "text", "summary"))
			if msg == "" {
				msg = "Entered review mode."
			}
			w.emit(protocol.EventSystemNotice, turnID, iid, map[string]any{
				"severity": "info",
				"code":     "review_mode",
				"message":  msg,
			})
			if tool, hadActive := w.finishActiveTool(iid); hadActive {
				rawStatus := firstString(item, "status")
				isErr := isToolFailureStatus(rawStatus)
				completedPayload := map[string]any{
					"call_id":  iid,
					"kind":     "review",
					"status":   normalizeTerminalToolStatus(rawStatus, isErr),
					"is_error": isErr,
					"item":     item,
				}
				if !tool.startedAt.IsZero() {
					completedPayload["duration_ms"] = time.Since(tool.startedAt).Milliseconds()
				}
				w.emit(protocol.EventToolCompleted, turnID, iid, completedPayload)
			}
		case "exitedreviewmode", "exited_review_mode":
			msg := strings.TrimSpace(firstString(item, "review", "text", "summary"))
			if msg == "" {
				msg = "Exited review mode."
			}
			w.emit(protocol.EventSystemNotice, turnID, iid, map[string]any{
				"severity": "info",
				"code":     "review_mode",
				"message":  msg,
			})
			if tool, hadActive := w.finishActiveTool(iid); hadActive {
				rawStatus := firstString(item, "status")
				isErr := isToolFailureStatus(rawStatus)
				completedPayload := map[string]any{
					"call_id":  iid,
					"kind":     "review",
					"status":   normalizeTerminalToolStatus(rawStatus, isErr),
					"is_error": isErr,
					"item":     item,
				}
				if !tool.startedAt.IsZero() {
					completedPayload["duration_ms"] = time.Since(tool.startedAt).Milliseconds()
				}
				w.emit(protocol.EventToolCompleted, turnID, iid, completedPayload)
			}
		case "filechange", "file_change":
			if iid != "" {
				w.procMu.Lock()
				delete(w.pendingFileChanges, iid)
				w.procMu.Unlock()
			}
			tool, hadActive := w.finishActiveTool(iid)
			diffPayload := make(map[string]any, len(item)+1)
			for k, v := range item {
				diffPayload[k] = v
			}
			if files := extractFileChangeEntries(item); len(files) > 0 {
				diffPayload["files"] = files
			}
			w.emit(protocol.EventFileDiffUpdated, turnID, iid, diffPayload)
			rawStatus := firstString(item, "status")
			exitCode, hasExitCode := int64FromMapAny(item, "exitCode", "exit_code")
			isErr := isToolFailureStatus(rawStatus) || (hasExitCode && exitCode != 0)
			completedPayload := map[string]any{
				"call_id":  iid,
				"kind":     "file_edit",
				"status":   normalizeTerminalToolStatus(rawStatus, isErr),
				"is_error": isErr,
				"item":     item,
			}
			if hasExitCode {
				completedPayload["exit_code"] = exitCode
			}
			if hadActive && !tool.startedAt.IsZero() {
				completedPayload["duration_ms"] = time.Since(tool.startedAt).Milliseconds()
			}
			w.emit(protocol.EventToolCompleted, turnID, iid, completedPayload)
		default:
			if strings.EqualFold(itemType, "commandexecution") || strings.EqualFold(itemType, "command_execution") {
				w.finishPendingUserShell(iid, item)
			}
			tool, hadActive := w.finishActiveTool(iid)
			rawStatus := firstString(item, "status")
			exitCode, hasExitCode := int64FromMapAny(item, "exitCode", "exit_code")
			isErr := isToolFailureStatus(rawStatus) || (hasExitCode && exitCode != 0)
			completedPayload := map[string]any{
				"call_id":  iid,
				"kind":     mapCodexItemKind(itemType),
				"status":   normalizeTerminalToolStatus(rawStatus, isErr),
				"is_error": isErr,
				"output":   firstString(item, "aggregatedOutput", "output"),
				"item":     item,
			}
			if hasExitCode {
				completedPayload["exit_code"] = exitCode
			} else if item["exitCode"] != nil {
				completedPayload["exit_code"] = item["exitCode"]
			}
			if hadActive && !tool.startedAt.IsZero() {
				completedPayload["duration_ms"] = time.Since(tool.startedAt).Milliseconds()
			}
			w.emit(protocol.EventToolCompleted, turnID, iid, completedPayload)
		}

	case "error":
		msg := strings.TrimSpace(extractCodexErrorMessage(p))
		if msg == "" {
			return
		}
		willRetry, _ := p["willRetry"].(bool)
		if willRetry {
			w.emit(protocol.EventSystemNotice, turnID, itemID, map[string]any{
				"severity":   "warning",
				"code":       "codex_retrying",
				"will_retry": true,
				"message":    msg,
			})
			return
		}
		norm := normalizeErrKey(msg)
		w.procMu.Lock()
		if turnID != "" && w.failedTurnErrors != nil && w.failedTurnErrors[turnID] == norm {
			w.procMu.Unlock()
			return
		}
		if turnID != "" && w.activeTurnID == turnID {
			if w.pendingTurnError == nil {
				w.pendingTurnError = make(map[string]string)
			}
			w.pendingTurnError[turnID] = msg
			w.procMu.Unlock()
			return
		}
		if turnID != "" && w.emittedFatalErr != nil && w.emittedFatalErr[turnID] == norm {
			w.procMu.Unlock()
			return
		}
		if turnID != "" {
			if w.emittedFatalErr == nil {
				w.emittedFatalErr = make(map[string]string)
			}
			w.emittedFatalErr[turnID] = norm
		}
		w.procMu.Unlock()
		w.emit(protocol.EventSystemNotice, turnID, itemID, map[string]any{
			"severity": "error",
			"code":     "codex_error",
			"message":  msg,
		})
	}
}

func (w *codexAppServerWorker) emit(evType, turnID, itemID string, payload map[string]any) {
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

func mapCodexItemKind(itemType string) string {
	switch strings.ToLower(itemType) {
	case "commandexecution", "command_execution":
		return "shell"
	case "filechange", "file_change":
		return "file_edit"
	case "mcptoolcall", "mcp_tool_call":
		return "mcp"
	case "websearch", "web_search":
		return "web_search"
	case "imageview", "image_view":
		return "image_view"
	case "imagegeneration", "image_generation":
		return "image_gen"
	case "dynamictoolcall", "dynamic_tool_call":
		return "dynamic_tool"
	case "sleep":
		return "sleep"
	case "enteredreviewmode", "entered_review_mode", "exitedreviewmode", "exited_review_mode":
		return "review"
	default:
		return "tool"
	}
}

func extractQuestions(v any) []map[string]any {
	raw, ok := v.([]any)
	if !ok || len(raw) == 0 {
		return nil
	}
	out := make([]map[string]any, 0, len(raw))
	for _, el := range raw {
		if m, ok := el.(map[string]any); ok {
			out = append(out, m)
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func summarizePermissions(v any) string {
	m, ok := v.(map[string]any)
	if !ok || len(m) == 0 {
		return ""
	}
	var keys []string
	for k, val := range m {
		if val == nil {
			continue
		}
		if b, ok := val.(bool); ok && !b {
			continue
		}
		if sub, ok := val.(map[string]any); ok && len(sub) == 0 {
			continue
		}
		if arr, ok := val.([]any); ok && len(arr) == 0 {
			continue
		}
		keys = append(keys, k)
	}
	if len(keys) == 0 {
		return ""
	}
	// Stable ordering without importing sort.
	for i := 0; i < len(keys); i++ {
		for j := i + 1; j < len(keys); j++ {
			if keys[j] < keys[i] {
				keys[i], keys[j] = keys[j], keys[i]
			}
		}
	}
	return "permissions: " + strings.Join(keys, ", ")
}

func extractDataSlice(raw json.RawMessage) []map[string]any {
	var m struct {
		Data []map[string]any `json:"data"`
	}
	if err := json.Unmarshal(raw, &m); err == nil && m.Data != nil {
		return m.Data
	}
	return []map[string]any{}
}

func hasNonEmptySteps(v any) bool {
	switch s := v.(type) {
	case []any:
		return len(s) > 0
	case []map[string]any:
		return len(s) > 0
	default:
		return false
	}
}

var (
	planCheckboxRe = regexp.MustCompile(`^[-*•]\s*\[([ xX])\]\s+(.+)$`)
	planNumberedRe = regexp.MustCompile(`^\d+[.)]\s+(.+)$`)
	planBulletRe   = regexp.MustCompile(`^[-*•]\s+(.+)$`)
)

func parsePlanStepsFromText(text string) []map[string]any {
	var steps []map[string]any
	for _, rawLine := range strings.Split(text, "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" {
			continue
		}
		var title, status string
		if m := planCheckboxRe.FindStringSubmatch(line); len(m) == 3 {
			title = strings.TrimSpace(m[2])
			if strings.EqualFold(m[1], "x") {
				status = "completed"
			} else {
				status = "pending"
			}
		} else if m := planNumberedRe.FindStringSubmatch(line); len(m) == 2 {
			title = strings.TrimSpace(m[1])
			status = "pending"
		} else if m := planBulletRe.FindStringSubmatch(line); len(m) == 2 {
			title = strings.TrimSpace(m[1])
			status = "pending"
		}
		if title != "" {
			steps = append(steps, map[string]any{
				"id":     fmt.Sprintf("%d", len(steps)+1),
				"title":  title,
				"status": status,
			})
		}
	}
	return steps
}

func extractTurnID(p map[string]any) string {
	if id := firstString(p, "turnId", "turn_id"); id != "" {
		return id
	}
	if turnObj, ok := p["turn"].(map[string]any); ok {
		return firstString(turnObj, "id", "turnId", "turn_id")
	}
	return ""
}

func extractErrorObjectMessage(v any) string {
	switch e := v.(type) {
	case string:
		return strings.TrimSpace(e)
	case map[string]any:
		msg := strings.TrimSpace(firstString(e, "message", "error"))
		details := strings.TrimSpace(firstString(e, "additionalDetails", "additional_details", "details"))
		if msg != "" && details != "" && !strings.Contains(msg, details) {
			return msg + " (" + details + ")"
		}
		if msg != "" {
			return msg
		}
		return details
	default:
		return ""
	}
}

func extractCodexErrorMessage(p map[string]any) string {
	if p == nil {
		return ""
	}
	if msg := strings.TrimSpace(firstString(p, "message")); msg != "" {
		return msg
	}
	if msg := extractErrorObjectMessage(p["error"]); msg != "" {
		return msg
	}
	if turnObj, ok := p["turn"].(map[string]any); ok {
		if msg := extractErrorObjectMessage(turnObj["error"]); msg != "" {
			return msg
		}
		if msg := strings.TrimSpace(firstString(turnObj, "message")); msg != "" {
			return msg
		}
	}
	return ""
}

func extractNestedText(item map[string]any, keys ...string) string {
	for _, k := range keys {
		v, ok := item[k]
		if !ok || v == nil {
			continue
		}
		switch t := v.(type) {
		case string:
			if strings.TrimSpace(t) != "" {
				return t
			}
		case []string:
			var parts []string
			for _, s := range t {
				if s != "" {
					parts = append(parts, s)
				}
			}
			if len(parts) > 0 {
				return strings.Join(parts, "\n")
			}
		case []any:
			var parts []string
			for _, el := range t {
				switch elem := el.(type) {
				case string:
					if elem != "" {
						parts = append(parts, elem)
					}
				case map[string]any:
					if txt, ok := elem["text"].(string); ok && txt != "" {
						parts = append(parts, txt)
					}
				}
			}
			if len(parts) > 0 {
				return strings.Join(parts, "\n")
			}
		}
	}
	return ""
}

func extractFileChangeEntries(item map[string]any) []map[string]any {
	var raw []any
	if v, ok := item["files"].([]any); ok && len(v) > 0 {
		raw = v
	} else if v, ok := item["changes"].([]any); ok && len(v) > 0 {
		raw = v
	}
	if len(raw) == 0 {
		return nil
	}
	out := make([]map[string]any, 0, len(raw))
	for _, el := range raw {
		m, ok := el.(map[string]any)
		if !ok {
			continue
		}
		entry := make(map[string]any, len(m)+1)
		for k, v := range m {
			entry[k] = v
		}
		if _, hasStatus := entry["status"]; !hasStatus {
			switch kind := m["kind"].(type) {
			case string:
				if kind != "" {
					entry["status"] = kind
				}
			case map[string]any:
				if kt := firstString(kind, "type"); kt != "" {
					entry["status"] = kt
				}
			}
		}
		out = append(out, entry)
	}
	return out
}

func extractIDField(raw json.RawMessage, nestedObj string, keys ...string) string {
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil {
		return ""
	}
	if sub, ok := m[nestedObj].(map[string]any); ok {
		for _, k := range keys {
			if s, ok := sub[k].(string); ok && s != "" {
				return s
			}
		}
	}
	for _, k := range keys {
		if s, ok := m[k].(string); ok && s != "" {
			return s
		}
	}
	return ""
}

func firstString(m map[string]any, keys ...string) string {
	for _, k := range keys {
		if v, ok := m[k]; ok {
			switch s := v.(type) {
			case string:
				if s != "" {
					return s
				}
			case []any:
				var parts []string
				for _, el := range s {
					if str, ok := el.(string); ok {
						parts = append(parts, str)
					}
				}
				if len(parts) > 0 {
					return strings.Join(parts, " ")
				}
			}
		}
	}
	return ""
}

func extractRequestedSchema(params map[string]any) map[string]any {
	if params == nil {
		return nil
	}
	for _, key := range []string{"requestedSchema", "requested_schema"} {
		if m, ok := params[key].(map[string]any); ok {
			return m
		}
	}
	return nil
}

func firstJSONSchemaType(prop map[string]any) string {
	if prop == nil {
		return ""
	}
	switch t := prop["type"].(type) {
	case string:
		return strings.ToLower(strings.TrimSpace(t))
	case []any:
		for _, el := range t {
			if s, ok := el.(string); ok {
				s = strings.ToLower(strings.TrimSpace(s))
				if s != "" && s != "null" {
					return s
				}
			}
		}
	}
	return ""
}

func isSecretSchemaField(name string, prop map[string]any) bool {
	if prop != nil {
		if strings.EqualFold(firstString(prop, "format"), "password") {
			return true
		}
		if wo, ok := prop["writeOnly"].(bool); ok && wo {
			return true
		}
	}
	lower := strings.ToLower(strings.TrimSpace(name))
	for _, marker := range []string{
		"password", "passwd", "secret", "api_key", "apikey",
		"access_token", "auth_token", "bearer_token", "private_key",
	} {
		if strings.Contains(lower, marker) {
			return true
		}
	}
	return false
}

func extractSchemaOptions(prop map[string]any) []map[string]any {
	if prop == nil {
		return nil
	}
	if rawEnum, ok := prop["enum"].([]any); ok && len(rawEnum) > 0 {
		opts := make([]map[string]any, 0, len(rawEnum))
		for _, v := range rawEnum {
			if v == nil {
				continue
			}
			opts = append(opts, map[string]any{"label": fmt.Sprint(v)})
		}
		if len(opts) > 0 {
			return opts
		}
	}
	if rawOneOf, ok := prop["oneOf"].([]any); ok && len(rawOneOf) > 0 {
		opts := make([]map[string]any, 0, len(rawOneOf))
		for _, el := range rawOneOf {
			m, ok := el.(map[string]any)
			if !ok {
				continue
			}
			if c, hasConst := m["const"]; hasConst && c != nil {
				opt := map[string]any{"label": fmt.Sprint(c)}
				if title := strings.TrimSpace(firstString(m, "title", "description")); title != "" && title != opt["label"] {
					opt["description"] = title
				}
				opts = append(opts, opt)
			}
		}
		if len(opts) > 0 {
			return opts
		}
	}
	return nil
}

func extractQuestionsFromSchema(schema map[string]any) []map[string]any {
	props, ok := schema["properties"].(map[string]any)
	if !ok || len(props) == 0 {
		return nil
	}
	requiredSet := make(map[string]bool)
	switch req := schema["required"].(type) {
	case []any:
		for _, el := range req {
			if s, ok := el.(string); ok && strings.TrimSpace(s) != "" {
				requiredSet[strings.TrimSpace(s)] = true
			}
		}
	case []string:
		for _, s := range req {
			if strings.TrimSpace(s) != "" {
				requiredSet[strings.TrimSpace(s)] = true
			}
		}
	}

	keys := make([]string, 0, len(props))
	for k := range props {
		keys = append(keys, k)
	}
	sort.Slice(keys, func(i, j int) bool {
		ri, rj := requiredSet[keys[i]], requiredSet[keys[j]]
		if ri != rj {
			return ri
		}
		return keys[i] < keys[j]
	})

	out := make([]map[string]any, 0, len(keys))
	for _, k := range keys {
		prop, _ := props[k].(map[string]any)
		propType := firstJSONSchemaType(prop)
		header := strings.TrimSpace(firstString(prop, "title"))
		if header == "" {
			header = k
		}
		desc := strings.TrimSpace(firstString(prop, "description"))
		questionText := desc
		if questionText == "" {
			questionText = header
		}
		q := map[string]any{
			"id":       k,
			"header":   header,
			"question": questionText,
			"required": requiredSet[k],
			"isSecret": isSecretSchemaField(k, prop),
		}
		if propType != "" {
			q["schema_type"] = propType
		}
		if def, hasDef := prop["default"]; hasDef && def != nil {
			q["default"] = def
		}

		opts := extractSchemaOptions(prop)
		switch {
		case len(opts) > 0:
			q["options"] = opts
			q["isOther"] = false
		case propType == "boolean":
			q["options"] = []map[string]any{
				{"label": "true"},
				{"label": "false"},
			}
			q["isOther"] = false
		case propType == "array":
			itemsMap, _ := prop["items"].(map[string]any)
			if itemOpts := extractSchemaOptions(itemsMap); len(itemOpts) > 0 {
				q["options"] = itemOpts
				q["multiSelect"] = true
				q["isOther"] = false
			} else {
				q["isOther"] = true
			}
		default:
			q["isOther"] = true
		}
		out = append(out, q)
	}
	return out
}

func coerceElicitationAnswers(answers map[string][]string, schema map[string]any) map[string]any {
	props, _ := schema["properties"].(map[string]any)
	out := make(map[string]any, len(answers))
	for k, vals := range answers {
		var prop map[string]any
		if props != nil {
			prop, _ = props[k].(map[string]any)
		}
		propType := firstJSONSchemaType(prop)
		if propType == "array" {
			if vals == nil {
				out[k] = []string{}
			} else {
				out[k] = vals
			}
			continue
		}
		if len(vals) == 0 {
			if schema == nil {
				out[k] = vals
			}
			continue
		}
		if len(vals) > 1 {
			out[k] = vals
			continue
		}
		v := vals[0]
		switch propType {
		case "boolean":
			switch strings.ToLower(strings.TrimSpace(v)) {
			case "true", "1", "yes", "on":
				out[k] = true
			case "false", "0", "no", "off":
				out[k] = false
			default:
				out[k] = v
			}
		case "integer":
			if n, err := strconv.ParseInt(strings.TrimSpace(v), 10, 64); err == nil {
				out[k] = n
			} else {
				out[k] = v
			}
		case "number":
			if f, err := strconv.ParseFloat(strings.TrimSpace(v), 64); err == nil {
				out[k] = f
			} else {
				out[k] = v
			}
		default:
			out[k] = v
		}
	}
	return out
}

func summarizeFileChange(params, cachedItem map[string]any) ([]string, string, string) {
	reason := strings.TrimSpace(firstString(params, "title", "reason"))
	if reason == "" && cachedItem != nil {
		reason = strings.TrimSpace(firstString(cachedItem, "title", "reason"))
	}

	entries := extractFileChangeEntries(params)
	if len(entries) == 0 && cachedItem != nil {
		entries = extractFileChangeEntries(cachedItem)
	}

	seenPaths := make(map[string]struct{}, len(entries))
	var paths []string
	var diffParts []string
	for _, e := range entries {
		p := strings.TrimSpace(firstString(e, "path", "file_path", "filePath"))
		if p != "" {
			if _, ok := seenPaths[p]; !ok {
				seenPaths[p] = struct{}{}
				paths = append(paths, p)
			}
		}
		d := firstString(e, "diff", "patch", "raw_patch", "unified_diff")
		if strings.TrimSpace(d) != "" {
			if p != "" && !strings.HasPrefix(d, "diff --git ") && !strings.HasPrefix(d, "--- ") {
				cleanP := strings.TrimLeft(p, "/")
				d = "--- a/" + cleanP + "\n+++ b/" + cleanP + "\n" + d
			}
			diffParts = append(diffParts, strings.TrimRight(d, "\n"))
		}
	}

	diffPreview := strings.Join(diffParts, "\n")
	if diffPreview == "" {
		diffPreview = firstString(params, "diff", "patch")
	}
	if diffPreview == "" && cachedItem != nil {
		diffPreview = firstString(cachedItem, "diff", "patch")
	}
	if runes := []rune(diffPreview); len(runes) > 16000 {
		diffPreview = string(runes[:16000]) + "…"
	}
	return paths, diffPreview, reason
}

func cleanUnifiedDiffPath(raw string) string {
	s := raw
	if idx := strings.IndexByte(s, '\t'); idx >= 0 {
		s = s[:idx]
	}
	s = strings.TrimSpace(s)
	if s == "/dev/null" {
		return s
	}
	s = strings.TrimPrefix(s, "a/")
	s = strings.TrimPrefix(s, "b/")
	return s
}

func synthesizeGitDiffHeaders(raw string) string {
	lines := strings.Split(raw, "\n")
	var b strings.Builder
	for i := 0; i < len(lines); i++ {
		line := lines[i]
		if strings.HasPrefix(line, "--- ") && i+1 < len(lines) && strings.HasPrefix(lines[i+1], "+++ ") {
			oldRaw := cleanUnifiedDiffPath(strings.TrimPrefix(line, "--- "))
			newRaw := cleanUnifiedDiffPath(strings.TrimPrefix(lines[i+1], "+++ "))
			displayPath := newRaw
			if displayPath == "" || displayPath == "/dev/null" {
				displayPath = oldRaw
			}
			if displayPath != "" && displayPath != "/dev/null" {
				cleanDisplay := strings.TrimLeft(displayPath, "/")
				fmt.Fprintf(&b, "diff --git a/%s b/%s\n", cleanDisplay, cleanDisplay)
				if oldRaw == "/dev/null" {
					b.WriteString("new file mode 100644\n")
					b.WriteString("--- /dev/null\n")
				} else {
					fmt.Fprintf(&b, "--- a/%s\n", strings.TrimLeft(oldRaw, "/"))
				}
				if newRaw == "/dev/null" {
					b.WriteString("deleted file mode 100644\n")
					b.WriteString("+++ /dev/null\n")
				} else {
					fmt.Fprintf(&b, "+++ b/%s\n", strings.TrimLeft(newRaw, "/"))
				}
				i++
				continue
			}
		}
		b.WriteString(line)
		if i+1 < len(lines) {
			b.WriteByte('\n')
		}
	}
	return b.String()
}

func parseTurnUnifiedDiff(raw string) ([]map[string]any, int, int) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil, 0, 0
	}
	parsed := workspace.ParseUnifiedDiff(trimmed)
	if len(parsed) == 0 {
		if normalized := synthesizeGitDiffHeaders(trimmed); normalized != "" {
			parsed = workspace.ParseUnifiedDiff(normalized)
		}
	}
	if len(parsed) == 0 {
		return nil, 0, 0
	}
	files := make([]map[string]any, 0, len(parsed))
	totalAdd, totalDel := 0, 0
	for _, df := range parsed {
		p := df.Path
		if p == "" {
			p = df.OldPath
		}
		if p == "" {
			continue
		}
		totalAdd += df.Additions
		totalDel += df.Deletions
		entry := map[string]any{
			"path":      p,
			"status":    df.Status,
			"additions": df.Additions,
			"deletions": df.Deletions,
			"binary":    df.Binary,
			"hunks":     df.Hunks,
			"raw_patch": df.RawPatch,
			"diff":      df.RawPatch,
		}
		if df.OldPath != "" {
			entry["old_path"] = df.OldPath
		}
		files = append(files, entry)
	}
	return files, totalAdd, totalDel
}

func int64FromMapAny(m map[string]any, keys ...string) (int64, bool) {
	if m == nil {
		return 0, false
	}
	for _, k := range keys {
		v, ok := m[k]
		if !ok || v == nil {
			continue
		}
		switch n := v.(type) {
		case int64:
			return n, true
		case int:
			return int64(n), true
		case float64:
			return int64(n), true
		case json.Number:
			if i, err := n.Int64(); err == nil {
				return i, true
			}
			if f, err := n.Float64(); err == nil {
				return int64(f), true
			}
		case string:
			if i, err := strconv.ParseInt(strings.TrimSpace(n), 10, 64); err == nil {
				return i, true
			}
		}
	}
	return 0, false
}

func extractCodexUsageStruct(m map[string]any) (codexTokenTotals, bool) {
	if m == nil {
		return codexTokenTotals{}, false
	}
	inTok, hasIn := int64FromMapAny(m, "inputTokens", "input_tokens", "input", "promptTokens", "prompt_tokens")
	outTok, hasOut := int64FromMapAny(m, "outputTokens", "output_tokens", "output", "completionTokens", "completion_tokens")
	cachedTok, hasCached := int64FromMapAny(m, "cachedInputTokens", "cached_input_tokens", "cachedTokens", "cached_tokens")
	reasTok, hasReas := int64FromMapAny(m, "reasoningOutputTokens", "reasoning_output_tokens", "reasoningTokens", "reasoning_tokens")
	if !hasIn && !hasOut && !hasCached && !hasReas {
		return codexTokenTotals{}, false
	}
	return codexTokenTotals{
		inputTokens:     inTok,
		outputTokens:    outTok,
		cachedTokens:    cachedTok,
		reasoningTokens: reasTok,
		seen:            true,
	}, true
}

func normalizeCodexTokenUsage(p map[string]any, prev codexTokenTotals) (map[string]any, codexTokenTotals, bool) {
	if p == nil {
		return nil, prev, false
	}
	var tu map[string]any
	if m, ok := p["tokenUsage"].(map[string]any); ok {
		tu = m
	} else if m, ok := p["token_usage"].(map[string]any); ok {
		tu = m
	}

	var (
		lastUsage, totalUsage codexTokenTotals
		hasLast, hasTotal     bool
	)
	if tu != nil {
		if lm, ok := tu["last"].(map[string]any); ok {
			lastUsage, hasLast = extractCodexUsageStruct(lm)
		}
		if tm, ok := tu["total"].(map[string]any); ok {
			totalUsage, hasTotal = extractCodexUsageStruct(tm)
		}
	}

	nextTotal := prev
	var eff codexTokenTotals
	var hasEff bool
	if hasTotal {
		delta := totalUsage
		if prev.seen && totalUsage.inputTokens >= prev.inputTokens && totalUsage.outputTokens >= prev.outputTokens {
			delta.inputTokens = totalUsage.inputTokens - prev.inputTokens
			delta.outputTokens = totalUsage.outputTokens - prev.outputTokens
			delta.cachedTokens = totalUsage.cachedTokens - prev.cachedTokens
			if delta.cachedTokens < 0 {
				delta.cachedTokens = 0
			}
			delta.reasoningTokens = totalUsage.reasoningTokens - prev.reasoningTokens
			if delta.reasoningTokens < 0 {
				delta.reasoningTokens = 0
			}
		}
		nextTotal = totalUsage
		nextTotal.seen = true
		if !hasLast {
			eff = delta
			hasEff = true
		}
	}
	if hasLast {
		eff = lastUsage
		hasEff = true
	}
	if !hasEff {
		eff, hasEff = extractCodexUsageStruct(p)
	}
	if !hasEff {
		return nil, nextTotal, false
	}

	payload := make(map[string]any, len(p)+5)
	for k, v := range p {
		payload[k] = v
	}
	payload["source"] = "codex_appserver"
	payload["input_tokens"] = eff.inputTokens
	payload["output_tokens"] = eff.outputTokens
	payload["cached_tokens"] = eff.cachedTokens
	payload["reasoning_tokens"] = eff.reasoningTokens
	return payload, nextTotal, true
}
