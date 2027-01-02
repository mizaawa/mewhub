package engine

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net"
	"net/http"
	"net/url"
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
)

const (
	mewhubClaudeMDHeader   = "<!-- Managed by MewHub Work Daemon -->"
	defaultMewHubClaudeMD  = mewhubClaudeMDHeader + "\n# Engineering Workflow\n\n- Read, inspect, and edit workspace files directly when asked to make changes.\n- Run the repository's relevant build, vet, and test commands to verify edits.\n- Use the `mewhub_web` MCP tools (`web_search`, `web_fetch`, `academic_search`) for web and academic lookup when needed.\n- Keep changes minimal, idiomatic, and grounded in existing repository conventions.\n"
	claudeMaxScanLineBytes = 16 * 1024 * 1024
	claudeMaxToolOutRunes  = 16000
	claudeMaxSkillBytes    = 1024 * 1024
	claudeMaxStderrBytes   = 64 * 1024
)

// Compile-time interface assertions.
var (
	_ AgentEngineAdapter        = (*ClaudeCodeAdapter)(nil)
	_ Worker                    = (*claudeCodeWorker)(nil)
	_ CompactableWorker         = (*claudeCodeWorker)(nil)
	_ AsyncCompactableWorker    = (*claudeCodeWorker)(nil)
	_ ReviewableWorker          = (*claudeCodeWorker)(nil)
	_ ReviewTargetWorker        = (*claudeCodeWorker)(nil)
	_ ShellWorker               = (*claudeCodeWorker)(nil)
	_ MCPInspectableWorker      = (*claudeCodeWorker)(nil)
	_ InteractiveApprovalWorker = (*claudeCodeWorker)(nil)
)

// ClaudeCodeAdapter drives the Anthropic Claude Code CLI via stream-json NDJSON
// routed exclusively through MewHub's local zero-leak Vault Bridge.
type ClaudeCodeAdapter struct {
	BinaryPath string
	MewHubHome string
}

func (a *ClaudeCodeAdapter) ID() string { return EngineClaudeCode }

func (a *ClaudeCodeAdapter) resolveBinary() string {
	return ResolveClaudeBinary(a.BinaryPath, a.MewHubHome)
}

func (a *ClaudeCodeAdapter) Capabilities() EngineCapabilities {
	resolvedBin := a.resolveBinary()
	return EngineCapabilities{
		ID:               EngineClaudeCode,
		Name:             "Claude Code",
		MidTurnSteer:     false,
		ThreadFork:       true,
		StructuredDiff:   true,
		GranularApproval: true,
		MCPNative:        true,
		ImageInput:       true,
		CostTelemetry:    true,
		ProtocolVersion:  "stream-json-v1",
		Available:        resolvedBin != "",
	}
}

func (a *ClaudeCodeAdapter) StartWorker(_ context.Context, cfg LaunchConfig, cb Callbacks) (Worker, error) {
	if cfg.ApprovalTimeout <= 0 {
		cfg.ApprovalTimeout = DefaultApprovalTimeout
	}

	var configDir string
	var ownedTempDir bool
	if strings.TrimSpace(cfg.CodexHome) != "" {
		configDir = filepath.Join(cfg.CodexHome, "claude_home")
	} else {
		tmp, err := os.MkdirTemp("", "mewhub-claude-*")
		if err != nil {
			return nil, fmt.Errorf("create claude temp config dir: %w", err)
		}
		configDir = tmp
		ownedTempDir = true
	}

	mcpPath, err := writeClaudeRuntimeFiles(cfg, configDir, cfg.ApprovalPolicy)
	if err != nil {
		if ownedTempDir {
			_ = os.RemoveAll(configDir)
		}
		return nil, err
	}

	resolvedBin := a.resolveBinary()
	return &claudeCodeWorker{
		adapter:             a,
		cfg:                 cfg,
		cb:                  cb,
		claudeBin:           resolvedBin,
		configDir:           configDir,
		mcpPath:             mcpPath,
		ownedTempDir:        ownedTempDir,
		pendingApprovals:    make(map[string]*claudePendingApproval),
		sessionAllowedTools: make(map[string]sandbox.RiskLevel),
	}, nil
}

type claudeCodeWorker struct {
	adapter      *ClaudeCodeAdapter
	cfg          LaunchConfig
	cb           Callbacks
	claudeBin    string
	configDir    string
	mcpPath      string
	ownedTempDir bool

	fileMu sync.Mutex

	mu                sync.Mutex
	threadPlaceholder string
	claudeSessionID   string
	pendingForkFrom   string
	activeTurn        *claudeActiveTurn
	mcpStatuses       []map[string]any
	lastTotalCostUSD  float64
	closed            bool

	apprMu              sync.Mutex
	pendingApprovals    map[string]*claudePendingApproval
	sessionAllowedTools map[string]sandbox.RiskLevel
}

func (w *claudeCodeWorker) SetApprovalPolicy(policy string) {
	norm := NormalizeApprovalPolicy(policy)
	w.mu.Lock()
	w.cfg.ApprovalPolicy = norm
	ultraCode := isClaudeUltraCodeMode(w.cfg.ExecutionTier, w.cfg.ReasoningEffort)
	turn := w.activeTurn
	w.mu.Unlock()
	if turn != nil {
		turn.setPolicy(norm)
	}
	w.fileMu.Lock()
	_ = writeClaudeSettingsJSON(w.configDir, norm)
	_ = writeDefaultClaudeMD(w.configDir, norm, ultraCode)
	w.fileMu.Unlock()
}

type claudeActiveTurn struct {
	turnID                 string
	policyMu               sync.RWMutex
	effectivePolicy        string
	cmd                    *exec.Cmd
	cancel                 context.CancelFunc
	stdinMu                sync.Mutex
	stdin                  io.WriteCloser
	done                   chan struct{}
	doneOnce               sync.Once
	finished               chan struct{}
	interrupted            bool
	interruptEmitted       bool
	exitErr                error
	gotResult              bool
	isErrorResult          bool
	resultErrMsg           string
	pendingFallbackText    string
	pendingTerminalType    string
	pendingTerminalPayload map[string]any
}

func (t *claudeActiveTurn) getPolicy() string {
	t.policyMu.RLock()
	defer t.policyMu.RUnlock()
	return NormalizeApprovalPolicy(t.effectivePolicy)
}

func (t *claudeActiveTurn) setPolicy(policy string) {
	norm := NormalizeApprovalPolicy(policy)
	t.policyMu.Lock()
	t.effectivePolicy = norm
	t.policyMu.Unlock()
}

func (t *claudeActiveTurn) closeDone() {
	t.doneOnce.Do(func() {
		close(t.done)
	})
}

func (t *claudeActiveTurn) writeJSONLine(v any) error {
	raw, err := json.Marshal(v)
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	t.stdinMu.Lock()
	defer t.stdinMu.Unlock()
	if t.stdin == nil {
		return errors.New("claude subprocess stdin is closed")
	}
	_, err = t.stdin.Write(raw)
	return err
}

func (t *claudeActiveTurn) closeStdin() {
	t.stdinMu.Lock()
	stdin := t.stdin
	t.stdin = nil
	t.stdinMu.Unlock()
	if stdin != nil {
		_ = stdin.Close()
	}
}

type claudeApprovalOutcome struct {
	decision   string
	steerText  string
	answers    map[string][]string
	cancelled  bool
	resolvedBy string
}

type claudePendingApproval struct {
	approvalID string
	requestID  string
	turnID     string
	toolName   string
	kind       string
	ch         chan claudeApprovalOutcome
	once       sync.Once
	notifyOnce sync.Once
	resolved   atomic.Bool
}

func (a *claudePendingApproval) deliver(out claudeApprovalOutcome) bool {
	delivered := false
	a.once.Do(func() {
		a.resolved.Store(true)
		a.ch <- out
		delivered = true
	})
	return delivered
}

type claudeToolMeta struct {
	name          string
	kind          string
	msgID         string
	isSubagent    bool
	isPlanTool    bool
	parentAgentID string
	diffEntry     map[string]any
	startedAt     time.Time
	agentName     string
	agentRole     string
	prompt        string
	summary       string
	model         string
}

type claudeStreamState struct {
	msgSeq                int
	blockKinds            map[int]string
	blockItemIDs          map[int]string
	streamedTextIDs       []string
	streamedThinkIDs      []string
	streamedTextThisMsg   bool
	streamedThinkMsg      bool
	sawAnyAssistantText   bool
	sawCompactBoundary    bool
	suppressCompactNotice bool
	activeTools           map[string]claudeToolMeta
	completedTools        map[string]bool
}

func newClaudeStreamState() *claudeStreamState {
	return &claudeStreamState{
		blockKinds:     make(map[int]string),
		blockItemIDs:   make(map[int]string),
		activeTools:    make(map[string]claudeToolMeta),
		completedTools: make(map[string]bool),
	}
}

func (s *claudeStreamState) resetMessage() {
	s.msgSeq++
	s.blockKinds = make(map[int]string)
	s.blockItemIDs = make(map[int]string)
	s.streamedTextIDs = nil
	s.streamedThinkIDs = nil
	s.streamedTextThisMsg = false
	s.streamedThinkMsg = false
}

func (w *claudeCodeWorker) EngineID() string { return EngineClaudeCode }

func isClaudePlaceholderID(id string) bool {
	id = strings.TrimSpace(id)
	return id == "" || strings.HasPrefix(id, "claude_") || strings.HasPrefix(id, "thr_")
}

func (w *claudeCodeWorker) StartThread(_ context.Context) (string, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.claudeSessionID != "" {
		return w.claudeSessionID, nil
	}
	if w.threadPlaceholder == "" {
		w.threadPlaceholder = "claude_" + uuid.NewString()
	}
	return w.threadPlaceholder, nil
}

func (w *claudeCodeWorker) ResumeThread(_ context.Context, threadID string) error {
	tid := strings.TrimSpace(threadID)
	w.mu.Lock()
	defer w.mu.Unlock()
	if isClaudePlaceholderID(tid) {
		if tid != "" && tid != w.threadPlaceholder {
			w.threadPlaceholder = tid
			w.pendingForkFrom = ""
		}
		return nil
	}
	w.pendingForkFrom = ""
	w.claudeSessionID = tid
	w.threadPlaceholder = tid
	return nil
}

func (w *claudeCodeWorker) ForkThread(_ context.Context, threadID string) (string, error) {
	tid := strings.TrimSpace(threadID)
	w.mu.Lock()
	defer w.mu.Unlock()
	src := ""
	if !isClaudePlaceholderID(tid) {
		src = tid
	} else if w.claudeSessionID != "" {
		src = w.claudeSessionID
	}
	if src == "" {
		return "", errors.New("no Claude Code session available to fork yet")
	}
	w.pendingForkFrom = src
	forkPlaceholder := "claude_fork_" + uuid.NewString()
	w.threadPlaceholder = forkPlaceholder
	return forkPlaceholder, nil
}

type claudeTurnOptions struct {
	ephemeralPolicy       bool
	suppressCompactNotice bool
	isCompact             bool
	timeout               time.Duration
}

func isClaudeUltraCodeMode(executionTier, reasoningEffort string) bool {
	return NormalizeExecutionTier(executionTier) == "ultra" || IsUltraEffort(reasoningEffort)
}

func mapClaudeEffortFlag(effort string) string {
	switch NormalizeReasoningEffort(effort) {
	case "":
		return ""
	case "minimal", "low":
		return "low"
	case "medium":
		return "medium"
	case "high":
		return "high"
	case "xhigh":
		return "xhigh"
	case "max", "persistent", "ultra":
		return "max"
	default:
		return ""
	}
}

func ultraCodeAgentsJSON() string {
	agents := map[string]map[string]string{
		"architect": {
			"description": "Analyzes codebase structure, constraints, and risks to design minimal implementation plans.",
			"prompt":      "Inspect the relevant files and produce a concise, concrete implementation plan noting invariants, edge cases, and verification steps. Do not modify files.",
		},
		"implementer": {
			"description": "Implements scoped code changes cleanly following existing repository conventions.",
			"prompt":      "Apply minimal, idiomatic edits for the assigned subtask, preserving unrelated comments and behavior. Report exact files and symbols changed.",
		},
		"verifier": {
			"description": "Independently verifies changes with tests, static checks, and careful diff review.",
			"prompt":      "Inspect the changes for bugs, regressions, and missing edge cases, and run the relevant build, vet, and test commands. Report concise pass/fail findings.",
		},
	}
	raw, _ := json.Marshal(agents)
	return string(raw)
}

func (w *claudeCodeWorker) restoreEphemeralPolicyFiles() {
	w.mu.Lock()
	curPolicy := NormalizeApprovalPolicy(w.cfg.ApprovalPolicy)
	ultraCode := isClaudeUltraCodeMode(w.cfg.ExecutionTier, w.cfg.ReasoningEffort)
	w.mu.Unlock()
	w.fileMu.Lock()
	_ = writeClaudeSettingsJSON(w.configDir, curPolicy)
	_ = writeDefaultClaudeMD(w.configDir, curPolicy, ultraCode)
	w.fileMu.Unlock()
}

func (w *claudeCodeWorker) StartTurn(ctx context.Context, req TurnRequest) (string, error) {
	turn, err := w.startTurnInternal(ctx, req, claudeTurnOptions{})
	if err != nil {
		return "", err
	}
	return turn.turnID, nil
}

func (w *claudeCodeWorker) startTurnInternal(_ context.Context, req TurnRequest, opts claudeTurnOptions) (*claudeActiveTurn, error) {
	w.mu.Lock()
	if w.closed {
		w.mu.Unlock()
		return nil, errors.New("claude-code worker is closed")
	}
	if w.activeTurn != nil {
		w.mu.Unlock()
		return nil, errors.New("a Claude Code turn is already running")
	}
	resumeID := w.claudeSessionID
	forkFrom := w.pendingForkFrom
	claudeBin := w.claudeBin
	w.mu.Unlock()

	if claudeBin == "" {
		claudeBin = w.adapter.resolveBinary()
		if claudeBin == "" {
			return nil, errors.New("claude binary not found")
		}
		w.mu.Lock()
		w.claudeBin = claudeBin
		w.mu.Unlock()
	}

	turnID := strings.TrimSpace(req.TurnID)
	if turnID == "" {
		turnID = "trn_" + uuid.NewString()
	}
	w.mu.Lock()
	curCfgPolicy := w.cfg.ApprovalPolicy
	curCfgTier := w.cfg.ExecutionTier
	curCfgEffort := w.cfg.ReasoningEffort
	w.mu.Unlock()
	effectivePolicy := NormalizeApprovalPolicy(firstNonEmpty(req.ApprovalPolicy, curCfgPolicy))
	if !opts.ephemeralPolicy {
		w.mu.Lock()
		w.cfg.ApprovalPolicy = effectivePolicy
		w.mu.Unlock()
	}

	effectiveModel := strings.TrimSpace(req.ModelID)
	if effectiveModel == "" {
		effectiveModel = w.cfg.ModelID
	}
	effectiveEffort := strings.TrimSpace(req.ReasoningEffort)
	if effectiveEffort == "" {
		effectiveEffort = curCfgEffort
	}
	effectiveTier := NormalizeExecutionTier(firstNonEmpty(req.ExecutionTier, curCfgTier))
	ultraCodeMode := !opts.ephemeralPolicy && isClaudeUltraCodeMode(effectiveTier, effectiveEffort)

	restoreIfEphemeral := func() {
		if opts.ephemeralPolicy {
			w.restoreEphemeralPolicyFiles()
		}
	}

	w.fileMu.Lock()
	if err := writeClaudeSettingsJSON(w.configDir, effectivePolicy); err != nil {
		w.fileMu.Unlock()
		restoreIfEphemeral()
		return nil, err
	}
	if err := writeDefaultClaudeMD(w.configDir, effectivePolicy, ultraCodeMode); err != nil {
		w.fileMu.Unlock()
		restoreIfEphemeral()
		return nil, err
	}
	w.fileMu.Unlock()

	permMode := NormalizeClaudePermissionMode(effectivePolicy)
	useInteractiveAsk := permMode == "default" || permMode == "acceptEdits" || (permMode == "plan" && !opts.ephemeralPolicy)
	useStdinJSON := useInteractiveAsk || len(req.Images) > 0
	cliPermMode := permMode
	if permMode == "plan" && useInteractiveAsk {
		cliPermMode = "default"
	}

	args := buildClaudeTurnArgs(claudeTurnArgOptions{
		mcpPath:           w.mcpPath,
		modelID:           effectiveModel,
		effort:            effectiveEffort,
		permMode:          cliPermMode,
		resumeID:          resumeID,
		forkFrom:          forkFrom,
		useInteractiveAsk: useInteractiveAsk,
		useStdinJSON:      useStdinJSON,
		ultraCodeMode:     ultraCodeMode,
		prompt:            req.Prompt,
	})

	var runCtx context.Context
	var cancel context.CancelFunc
	if opts.timeout > 0 {
		runCtx, cancel = context.WithTimeout(context.Background(), opts.timeout)
	} else {
		runCtx, cancel = context.WithCancel(context.Background())
	}
	turn := &claudeActiveTurn{
		turnID:          turnID,
		effectivePolicy: effectivePolicy,
		cancel:          cancel,
		done:            make(chan struct{}),
		finished:        make(chan struct{}),
	}

	env := BuildClaudeSubprocessEnv(w.cfg, w.configDir, effectiveModel, effectiveEffort, effectivePolicy)

	cmd, stdinPipe, stdoutPipe, stderrPipe, err := spawnClaudeCmd(runCtx, claudeBin, w.cfg.WorkspacePath, args, env, useStdinJSON)
	if err != nil {
		cancel()
		restoreIfEphemeral()
		return nil, fmt.Errorf("start claude: %w", err)
	}
	turn.cmd = cmd
	turn.stdin = stdinPipe

	w.mu.Lock()
	if w.closed {
		w.mu.Unlock()
		turn.closeStdin()
		cancel()
		if cmd.Process != nil {
			_ = sandbox.KillProcessGroup(cmd.Process.Pid, 500*time.Millisecond)
		}
		_ = cmd.Wait()
		restoreIfEphemeral()
		return nil, errors.New("claude-code worker is closed")
	}
	w.activeTurn = turn
	w.mu.Unlock()

	if useStdinJSON {
		userPayload := map[string]any{
			"type": "user",
			"message": map[string]any{
				"role":    "user",
				"content": buildClaudeUserContent(req.Prompt, req.Images),
			},
		}
		if err := turn.writeJSONLine(userPayload); err != nil {
			w.clearActiveTurn(turn)
			turn.closeStdin()
			cancel()
			if cmd.Process != nil {
				_ = sandbox.KillProcessGroup(cmd.Process.Pid, 500*time.Millisecond)
			}
			_ = cmd.Wait()
			restoreIfEphemeral()
			return nil, fmt.Errorf("write claude user message: %w", err)
		}
		if !useInteractiveAsk {
			turn.closeStdin()
		}
	}

	startedPayload := map[string]any{"prompt": req.Prompt}
	if req.ClientMsgID != "" {
		startedPayload["client_msg_id"] = req.ClientMsgID
	}
	if len(req.Images) > 0 {
		startedPayload["attachments"] = req.Images
	}
	w.emit(protocol.EventTurnStarted, turnID, "", startedPayload)

	go w.runTurnLoop(runCtx, turn, req, opts, claudeBin, env, effectiveModel, effectiveEffort, ultraCodeMode, cliPermMode, resumeID, forkFrom, useInteractiveAsk, stdoutPipe, stderrPipe)
	return turn, nil
}

type claudeTurnArgOptions struct {
	mcpPath           string
	modelID           string
	effort            string
	permMode          string
	resumeID          string
	forkFrom          string
	useInteractiveAsk bool
	useStdinJSON      bool
	ultraCodeMode     bool
	prompt            string
}

func buildClaudeTurnArgs(opts claudeTurnArgOptions) []string {
	args := []string{
		"-p",
		"--output-format", "stream-json",
		"--verbose",
		"--include-partial-messages",
	}
	if strings.TrimSpace(opts.mcpPath) != "" {
		args = append(args, "--mcp-config", opts.mcpPath)
	}
	if strings.TrimSpace(opts.modelID) != "" {
		args = append(args, "--model", opts.modelID)
	}
	if mappedEffort := mapClaudeEffortFlag(opts.effort); mappedEffort != "" {
		args = append(args, "--effort", mappedEffort)
	}
	if opts.ultraCodeMode {
		args = append(args, "--forward-subagent-text", "--agents", ultraCodeAgentsJSON())
	}
	if strings.TrimSpace(opts.forkFrom) != "" {
		args = append(args, "--resume", opts.forkFrom, "--fork-session")
	} else if strings.TrimSpace(opts.resumeID) != "" {
		args = append(args, "--resume", opts.resumeID)
	}

	if opts.useInteractiveAsk {
		mode := strings.TrimSpace(opts.permMode)
		if mode == "" {
			mode = "default"
		}
		args = append(args, "--input-format", "stream-json", "--permission-prompt-tool", "stdio", "--permission-mode", mode)
		return args
	}

	switch opts.permMode {
	case "plan":
		args = append(args, "--permission-mode", "plan")
	case "acceptEdits":
		args = append(args, "--permission-mode", "acceptEdits")
	case "bypassPermissions":
		args = append(args, "--permission-mode", "bypassPermissions", "--dangerously-skip-permissions")
	default:
		args = append(args, "--permission-mode", opts.permMode)
	}
	if opts.useStdinJSON {
		args = append(args, "--input-format", "stream-json")
	} else {
		args = append(args, "--", opts.prompt)
	}
	return args
}

func spawnClaudeCmd(ctx context.Context, claudeBin, workDir string, args, env []string, needStdin bool) (*exec.Cmd, io.WriteCloser, io.ReadCloser, io.ReadCloser, error) {
	cmd := exec.CommandContext(ctx, claudeBin, args...)
	if strings.TrimSpace(workDir) != "" {
		cmd.Dir = workDir
	}
	cmd.Env = env
	sandbox.ConfigureProcessGroup(cmd)
	cmd.Cancel = func() error {
		if cmd.Process != nil {
			return sandbox.KillProcessGroup(cmd.Process.Pid, 500*time.Millisecond)
		}
		return nil
	}
	cmd.WaitDelay = 1 * time.Second

	var stdinPipe io.WriteCloser
	var err error
	if needStdin {
		stdinPipe, err = cmd.StdinPipe()
		if err != nil {
			return nil, nil, nil, nil, err
		}
	}
	stdoutPipe, err := cmd.StdoutPipe()
	if err != nil {
		if stdinPipe != nil {
			_ = stdinPipe.Close()
		}
		return nil, nil, nil, nil, err
	}
	stderrPipe, err := cmd.StderrPipe()
	if err != nil {
		if stdinPipe != nil {
			_ = stdinPipe.Close()
		}
		_ = stdoutPipe.Close()
		return nil, nil, nil, nil, err
	}
	if err := cmd.Start(); err != nil {
		if stdinPipe != nil {
			_ = stdinPipe.Close()
		}
		_ = stdoutPipe.Close()
		_ = stderrPipe.Close()
		return nil, nil, nil, nil, err
	}
	return cmd, stdinPipe, stdoutPipe, stderrPipe, nil
}

type boundedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
	max int
}

func (b *boundedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.max <= 0 {
		return len(p), nil
	}
	if len(p) >= b.max {
		b.buf.Reset()
		b.buf.Write(p[len(p)-b.max:])
		return len(p), nil
	}
	if b.buf.Len()+len(p) > b.max {
		drop := b.buf.Len() + len(p) - b.max
		data := b.buf.Bytes()[drop:]
		kept := append([]byte(nil), data...)
		b.buf.Reset()
		b.buf.Write(kept)
	}
	b.buf.Write(p)
	return len(p), nil
}

func (b *boundedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

func (w *claudeCodeWorker) runTurnLoop(
	runCtx context.Context,
	turn *claudeActiveTurn,
	req TurnRequest,
	opts claudeTurnOptions,
	claudeBin string,
	env []string,
	effectiveModel string,
	effectiveEffort string,
	ultraCodeMode bool,
	initialPermMode string,
	resumeID string,
	forkFrom string,
	useInteractiveAsk bool,
	stdout io.ReadCloser,
	stderr io.ReadCloser,
) {
	defer close(turn.finished)
	defer turn.closeDone()
	defer turn.cancel()
	defer turn.closeStdin()

	var restoreOnce sync.Once
	restoreEphemeral := func() {
		if opts.ephemeralPolicy {
			restoreOnce.Do(w.restoreEphemeralPolicyFiles)
		}
	}
	defer restoreEphemeral()

	state := newClaudeStreamState()
	state.suppressCompactNotice = opts.suppressCompactNotice
	attemptInteractive := useInteractiveAsk
	attemptPermMode := initialPermMode
	curStdout := stdout
	curStderr := stderr

	for attempt := 0; attempt < 2; attempt++ {
		attemptDone := make(chan struct{})
		stderrBuf := &boundedBuffer{max: claudeMaxStderrBytes}
		var stderrWG sync.WaitGroup
		stderrWG.Add(1)
		go func(r io.ReadCloser) {
			defer stderrWG.Done()
			_, _ = io.Copy(stderrBuf, r)
		}(curStderr)

		var apprWG sync.WaitGroup
		sawInit, sawResult := w.consumeClaudeStream(turn, attemptDone, state, effectiveModel, curStdout, &apprWG)

		close(attemptDone)
		turn.closeStdin()
		apprWG.Wait()
		stderrWG.Wait()

		w.mu.Lock()
		cmd := turn.cmd
		w.mu.Unlock()
		var waitErr error
		if cmd != nil {
			waitErr = cmd.Wait()
		}

		stderrText := strings.TrimSpace(stderrBuf.String())
		w.mu.Lock()
		interrupted := turn.interrupted
		workerClosed := w.closed
		w.mu.Unlock()

		// Root-VPS / strict-CLI resilience: if bypassPermissions / --dangerously-skip-permissions
		// is rejected before init, retry interactively with acceptEdits while keeping turn.getPolicy()
		// as full_bypass so handleControlRequest auto-approves 100% of L0-L3 tool calls.
		if attempt == 0 && attemptPermMode == "bypassPermissions" && !sawInit && !sawResult && !interrupted && !workerClosed && waitErr != nil && isBypassPermissionsRejectedErr(stderrText) {
			w.emit(protocol.EventSystemNotice, turn.turnID, "", map[string]any{
				"severity": "warning",
				"code":     "claude_bypass_fallback",
				"message":  "Claude Code CLI rejected --dangerously-skip-permissions; retrying turn with interactive acceptEdits while honoring Full Bypass policy.",
			})
			fbArgs := buildClaudeTurnArgs(claudeTurnArgOptions{
				mcpPath:           w.mcpPath,
				modelID:           effectiveModel,
				effort:            effectiveEffort,
				permMode:          "acceptEdits",
				resumeID:          resumeID,
				forkFrom:          forkFrom,
				useInteractiveAsk: true,
				useStdinJSON:      true,
				ultraCodeMode:     ultraCodeMode,
				prompt:            req.Prompt,
			})
			fbCmd, fbStdin, fbStdout, fbStderr, fbErr := spawnClaudeCmd(runCtx, claudeBin, w.cfg.WorkspacePath, fbArgs, env, true)
			if fbErr == nil {
				w.mu.Lock()
				if turn.interrupted || w.closed {
					interrupted = turn.interrupted
					w.mu.Unlock()
					if fbStdin != nil {
						_ = fbStdin.Close()
					}
					if fbCmd.Process != nil {
						_ = sandbox.KillProcessGroup(fbCmd.Process.Pid, 500*time.Millisecond)
					}
					_ = fbCmd.Wait()
					waitErr = errors.New("claude-code turn interrupted")
				} else {
					turn.cmd = fbCmd
					w.mu.Unlock()
					turn.stdinMu.Lock()
					turn.stdin = fbStdin
					turn.stdinMu.Unlock()
					userPayload := map[string]any{
						"type": "user",
						"message": map[string]any{
							"role":    "user",
							"content": buildClaudeUserContent(req.Prompt, req.Images),
						},
					}
					if wErr := turn.writeJSONLine(userPayload); wErr != nil {
						turn.closeStdin()
						if fbCmd.Process != nil {
							_ = sandbox.KillProcessGroup(fbCmd.Process.Pid, 500*time.Millisecond)
						}
						_ = fbCmd.Wait()
						waitErr = fmt.Errorf("write claude bypass fallback user message: %w", wErr)
					} else {
						attemptInteractive = true
						attemptPermMode = "acceptEdits"
						state = newClaudeStreamState()
						state.suppressCompactNotice = opts.suppressCompactNotice
						curStdout = fbStdout
						curStderr = fbStderr
						continue
					}
				}
			} else {
				waitErr = fbErr
			}
		}

		// Graceful fallback for older Claude Code CLIs rejecting --permission-prompt-tool / --input-format.
		if attempt == 0 && attemptInteractive && !sawInit && !sawResult && !interrupted && !workerClosed && waitErr != nil && isUnsupportedPermissionPromptToolErr(stderrText) {
			w.emit(protocol.EventSystemNotice, turn.turnID, "", map[string]any{
				"severity": "warning",
				"code":     "claude_ask_fallback",
				"message":  "Claude Code CLI does not support --permission-prompt-tool stdio; retrying turn with acceptEdits mode.",
			})

			fbArgs := buildClaudeTurnArgs(claudeTurnArgOptions{
				mcpPath:           w.mcpPath,
				modelID:           effectiveModel,
				effort:            effectiveEffort,
				permMode:          "acceptEdits",
				resumeID:          resumeID,
				forkFrom:          forkFrom,
				useInteractiveAsk: false,
				useStdinJSON:      false,
				ultraCodeMode:     ultraCodeMode,
				prompt:            req.Prompt,
			})
			fbCmd, _, fbStdout, fbStderr, fbErr := spawnClaudeCmd(runCtx, claudeBin, w.cfg.WorkspacePath, fbArgs, env, false)
			if fbErr == nil {
				w.mu.Lock()
				if turn.interrupted || w.closed {
					interrupted = turn.interrupted
					w.mu.Unlock()
					if fbCmd.Process != nil {
						_ = sandbox.KillProcessGroup(fbCmd.Process.Pid, 500*time.Millisecond)
					}
					_ = fbCmd.Wait()
					waitErr = errors.New("claude-code turn interrupted")
				} else {
					turn.cmd = fbCmd
					w.mu.Unlock()
					turn.stdinMu.Lock()
					turn.stdin = nil
					turn.stdinMu.Unlock()
					attemptInteractive = false
					attemptPermMode = "acceptEdits"
					state = newClaudeStreamState()
					state.suppressCompactNotice = opts.suppressCompactNotice
					curStdout = fbStdout
					curStderr = fbStderr
					continue
				}
			} else {
				waitErr = fbErr
			}
		}

		w.mu.Lock()
		turn.exitErr = waitErr
		turn.gotResult = sawResult
		interrupted = turn.interrupted
		alreadyEmittedInterrupt := turn.interruptEmitted
		if interrupted && !alreadyEmittedInterrupt {
			turn.interruptEmitted = true
		}
		fallbackText := turn.pendingFallbackText
		termType := turn.pendingTerminalType
		termPayload := turn.pendingTerminalPayload
		if w.activeTurn == turn {
			w.activeTurn = nil
		}
		w.mu.Unlock()

		restoreEphemeral()

		if interrupted {
			w.flushActiveTools(turn.turnID, state, "cancelled", true)
			if !alreadyEmittedInterrupt {
				w.emit(protocol.EventTurnInterrupted, turn.turnID, "", map[string]any{"reason": "user_interrupt"})
			}
			return
		}
		if fallbackText != "" {
			w.emit(protocol.EventMessageCompleted, turn.turnID, "msg_"+turn.turnID+"_result", map[string]any{
				"text": fallbackText,
			})
		}
		if sawResult && termType != "" {
			switch termType {
			case protocol.EventTurnFailed:
				w.flushActiveTools(turn.turnID, state, "failed", true)
			case protocol.EventTurnInterrupted:
				w.flushActiveTools(turn.turnID, state, "cancelled", true)
			default:
				w.flushActiveTools(turn.turnID, state, "completed", false)
				if opts.isCompact && !state.sawCompactBoundary {
					state.sawCompactBoundary = true
					w.emit(protocol.EventSystemNotice, turn.turnID, "", map[string]any{
						"severity": "info",
						"code":     "context_compacted",
						"message":  "Context compacted.",
					})
				}
			}
			w.emit(termType, turn.turnID, "", termPayload)
			return
		}
		if waitErr != nil {
			errMsg := waitErr.Error()
			if stderrText != "" {
				errMsg = errMsg + ": " + tailText(stderrText, 800)
			}
			w.mu.Lock()
			turn.isErrorResult = true
			turn.resultErrMsg = errMsg
			w.mu.Unlock()
			w.flushActiveTools(turn.turnID, state, "failed", true)
			w.emit(protocol.EventTurnFailed, turn.turnID, "", map[string]any{
				"error":   errMsg,
				"message": errMsg,
				"status":  "failed",
			})
		} else {
			w.flushActiveTools(turn.turnID, state, "completed", false)
			if opts.isCompact && !state.sawCompactBoundary {
				state.sawCompactBoundary = true
				w.emit(protocol.EventSystemNotice, turn.turnID, "", map[string]any{
					"severity": "info",
					"code":     "context_compacted",
					"message":  "Context compacted.",
				})
			}
			w.emit(protocol.EventTurnCompleted, turn.turnID, "", map[string]any{"status": "completed"})
		}
		return
	}
}

func isBypassPermissionsRejectedErr(stderrText string) bool {
	lower := strings.ToLower(stderrText)
	if !strings.Contains(lower, "dangerously-skip-permissions") && !strings.Contains(lower, "bypasspermissions") && !strings.Contains(lower, "bypass permissions") {
		return false
	}
	return strings.Contains(lower, "root") ||
		strings.Contains(lower, "sudo") ||
		strings.Contains(lower, "cannot be used") ||
		strings.Contains(lower, "not allowed") ||
		strings.Contains(lower, "refused") ||
		strings.Contains(lower, "unrecognized") ||
		strings.Contains(lower, "unknown option") ||
		strings.Contains(lower, "unknown flag") ||
		strings.Contains(lower, "invalid") ||
		strings.Contains(lower, "privileges") ||
		strings.Contains(lower, "security")
}

func isUnsupportedPermissionPromptToolErr(stderrText string) bool {
	lower := strings.ToLower(stderrText)
	if !strings.Contains(lower, "permission-prompt-tool") && !strings.Contains(lower, "input-format") {
		return false
	}
	return strings.Contains(lower, "unknown option") ||
		strings.Contains(lower, "unrecognized") ||
		strings.Contains(lower, "invalid option") ||
		strings.Contains(lower, "unexpected argument") ||
		strings.Contains(lower, "not supported") ||
		strings.Contains(lower, "unknown flag")
}

func (w *claudeCodeWorker) consumeClaudeStream(
	turn *claudeActiveTurn,
	attemptDone <-chan struct{},
	state *claudeStreamState,
	effectiveModel string,
	stdout io.Reader,
	apprWG *sync.WaitGroup,
) (sawInit bool, sawResult bool) {
	sc := bufio.NewScanner(stdout)
	sc.Buffer(make([]byte, 0, 64*1024), claudeMaxScanLineBytes)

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
		case "system":
			if w.handleSystemEvent(turn.turnID, state, raw) {
				sawInit = true
			}
		case "stream_event":
			w.handleStreamEvent(turn.turnID, state, raw)
		case "assistant":
			w.handleAssistantEvent(turn.turnID, state, raw)
		case "user":
			w.handleUserEvent(turn.turnID, state, raw)
		case "control_request":
			apprWG.Add(1)
			go func(msg map[string]any) {
				defer apprWG.Done()
				w.handleControlRequest(turn, attemptDone, msg)
			}(raw)
		case "control_cancel_request":
			w.handleControlCancelRequest(raw)
		case "result":
			sawResult = true
			w.handleResultEvent(turn, state, effectiveModel, raw)
			turn.closeStdin()
		}
	}
	return sawInit, sawResult
}

func (w *claudeCodeWorker) recordSessionID(sid string) {
	sid = strings.TrimSpace(sid)
	if isClaudePlaceholderID(sid) {
		return
	}
	w.mu.Lock()
	changed := w.claudeSessionID != sid
	w.claudeSessionID = sid
	w.threadPlaceholder = sid
	w.pendingForkFrom = ""
	w.mu.Unlock()
	if changed {
		w.emit("session.thread_updated", "", "", map[string]any{
			"thread_id": sid,
		})
	}
}

func (w *claudeCodeWorker) handleSystemEvent(turnID string, state *claudeStreamState, raw map[string]any) bool {
	subtype := strings.ToLower(firstString(raw, "subtype"))
	switch subtype {
	case "init":
		if sid := firstString(raw, "session_id"); sid != "" {
			w.recordSessionID(sid)
		}
		if servers, ok := raw["mcp_servers"].([]any); ok {
			var parsed []map[string]any
			for _, item := range servers {
				if m, ok := item.(map[string]any); ok {
					cp := make(map[string]any, len(m))
					for k, v := range m {
						cp[k] = v
					}
					parsed = append(parsed, cp)
				}
			}
			w.mu.Lock()
			w.mcpStatuses = parsed
			w.mu.Unlock()
		}
		return true
	case "compact_boundary":
		state.sawCompactBoundary = true
		if !state.suppressCompactNotice {
			w.emit(protocol.EventSystemNotice, turnID, "", map[string]any{
				"severity": "info",
				"code":     "context_compacted",
				"message":  "Context compacted.",
			})
		}
	}
	return false
}

func (w *claudeCodeWorker) handleStreamEvent(turnID string, state *claudeStreamState, raw map[string]any) {
	// Forwarded subagent stream deltas must not reset or duplicate the main assistant bubble.
	if strings.TrimSpace(firstString(raw, "parent_tool_use_id")) != "" {
		return
	}
	ev, ok := raw["event"].(map[string]any)
	if !ok || ev == nil {
		return
	}
	sub := firstString(ev, "type")
	switch sub {
	case "message_start":
		state.resetMessage()
	case "content_block_start":
		if state.msgSeq == 0 {
			state.resetMessage()
		}
		idx := intFromAny(ev["index"])
		cb, _ := ev["content_block"].(map[string]any)
		bt := firstString(cb, "type")
		if bt == "text" || bt == "thinking" {
			state.blockKinds[idx] = bt
			itemID := fmt.Sprintf("msg_%s_%d_%d", turnID, state.msgSeq, idx)
			if bt == "thinking" {
				itemID = fmt.Sprintf("rsn_%s_%d_%d", turnID, state.msgSeq, idx)
			}
			state.blockItemIDs[idx] = itemID
		}
	case "content_block_delta":
		if state.msgSeq == 0 {
			state.resetMessage()
		}
		idx := intFromAny(ev["index"])
		delta, _ := ev["delta"].(map[string]any)
		dt := firstString(delta, "type")
		switch dt {
		case "text_delta":
			txt := firstString(delta, "text")
			if txt == "" {
				return
			}
			itemID := state.blockItemIDs[idx]
			if itemID == "" {
				itemID = fmt.Sprintf("msg_%s_%d_%d", turnID, state.msgSeq, idx)
				state.blockKinds[idx] = "text"
				state.blockItemIDs[idx] = itemID
			}
			if !containsString(state.streamedTextIDs, itemID) {
				state.streamedTextIDs = append(state.streamedTextIDs, itemID)
			}
			state.streamedTextThisMsg = true
			state.sawAnyAssistantText = true
			w.emit(protocol.EventMessageDelta, turnID, itemID, map[string]any{
				"delta": txt,
				"text":  txt,
			})
		case "thinking_delta":
			txt := firstString(delta, "thinking", "text")
			if txt == "" {
				return
			}
			itemID := state.blockItemIDs[idx]
			if itemID == "" {
				itemID = fmt.Sprintf("rsn_%s_%d_%d", turnID, state.msgSeq, idx)
				state.blockKinds[idx] = "thinking"
				state.blockItemIDs[idx] = itemID
			}
			if !containsString(state.streamedThinkIDs, itemID) {
				state.streamedThinkIDs = append(state.streamedThinkIDs, itemID)
			}
			state.streamedThinkMsg = true
			w.emit(protocol.EventReasoningDelta, turnID, itemID, map[string]any{
				"delta": txt,
				"text":  txt,
			})
		}
	}
}

func (w *claudeCodeWorker) markClaudeToolCompleted(state *claudeStreamState, callID string) {
	if callID == "" {
		return
	}
	if state.completedTools == nil || len(state.completedTools) > 1024 {
		state.completedTools = make(map[string]bool)
	}
	state.completedTools[callID] = true
}

func (w *claudeCodeWorker) emitClaudeToolDone(turnID, callID string, meta claudeToolMeta, status string, isErr bool) {
	if meta.isPlanTool {
		return
	}
	normStatus := normalizeTerminalToolStatus(status, isErr)
	var durationMs int64
	if !meta.startedAt.IsZero() {
		durationMs = time.Since(meta.startedAt).Milliseconds()
	}
	if meta.isSubagent {
		now := time.Now().UnixMilli()
		evType := protocol.EventAgentCompleted
		if isErr || normStatus != "completed" {
			evType = protocol.EventAgentFailed
		}
		resolvedParent := meta.parentAgentID
		if resolvedParent == "" {
			resolvedParent = "agent_main"
		}
		payload := map[string]any{
			"agent_id":        callID,
			"session_id":      w.cfg.SessionID,
			"turn_id":         turnID,
			"parent_agent_id": resolvedParent,
			"name":            meta.agentName,
			"role":            meta.agentRole,
			"status":          normStatus,
			"task_summary":    meta.summary,
			"prompt":          meta.prompt,
			"current_action":  normStatus,
			"updated_at":      now,
			"completed_at":    now,
		}
		if meta.model != "" {
			payload["model_ref"] = meta.model
			payload["model"] = meta.model
		}
		w.emit(evType, turnID, callID, payload)
		return
	}
	kind := meta.kind
	if kind == "" {
		kind = "tool"
	}
	payload := map[string]any{
		"call_id":     callID,
		"kind":        kind,
		"status":      normStatus,
		"is_error":    isErr,
		"duration_ms": durationMs,
	}
	if meta.parentAgentID != "" {
		payload["parent_agent_id"] = meta.parentAgentID
	}
	if meta.name != "" {
		payload["name"] = meta.name
	}
	w.emit(protocol.EventToolCompleted, turnID, callID, payload)
}

func (w *claudeCodeWorker) flushClaudeChildTools(turnID string, state *claudeStreamState, parentCallID, status string, isErr bool) {
	if parentCallID == "" || len(state.activeTools) == 0 {
		return
	}
	type entry struct {
		id   string
		meta claudeToolMeta
	}
	var children []entry
	for id, meta := range state.activeTools {
		if meta.parentAgentID == parentCallID {
			children = append(children, entry{id: id, meta: meta})
			delete(state.activeTools, id)
			w.markClaudeToolCompleted(state, id)
		}
	}
	sort.Slice(children, func(i, j int) bool {
		if !children[i].meta.startedAt.Equal(children[j].meta.startedAt) {
			return children[i].meta.startedAt.Before(children[j].meta.startedAt)
		}
		return children[i].id < children[j].id
	})
	for _, ch := range children {
		if ch.meta.isSubagent {
			w.flushClaudeChildTools(turnID, state, ch.id, status, isErr)
		}
		w.emitClaudeToolDone(turnID, ch.id, ch.meta, status, isErr)
	}
}

func (w *claudeCodeWorker) flushActiveTools(turnID string, state *claudeStreamState, terminalStatus string, isErr bool) {
	if state == nil || len(state.activeTools) == 0 {
		return
	}
	type entry struct {
		id   string
		meta claudeToolMeta
	}
	var tools, agents []entry
	for id, meta := range state.activeTools {
		delete(state.activeTools, id)
		w.markClaudeToolCompleted(state, id)
		if meta.isPlanTool {
			continue
		}
		if meta.isSubagent {
			agents = append(agents, entry{id: id, meta: meta})
		} else {
			tools = append(tools, entry{id: id, meta: meta})
		}
	}
	sortEntries := func(items []entry) {
		sort.Slice(items, func(i, j int) bool {
			if !items[i].meta.startedAt.Equal(items[j].meta.startedAt) {
				return items[i].meta.startedAt.Before(items[j].meta.startedAt)
			}
			return items[i].id < items[j].id
		})
	}
	sortEntries(tools)
	sortEntries(agents)
	for _, item := range tools {
		w.emitClaudeToolDone(turnID, item.id, item.meta, terminalStatus, isErr)
	}
	for _, item := range agents {
		w.emitClaudeToolDone(turnID, item.id, item.meta, terminalStatus, isErr)
	}
}

func (w *claudeCodeWorker) handleAssistantEvent(turnID string, state *claudeStreamState, raw map[string]any) {
	msg, ok := raw["message"].(map[string]any)
	if !ok || msg == nil {
		return
	}
	content, ok := msg["content"].([]any)
	if !ok {
		return
	}
	msgID := firstString(msg, "id")
	if parentID := strings.TrimSpace(firstString(raw, "parent_tool_use_id")); parentID != "" {
		now := time.Now().UnixMilli()
		for _, rawBlock := range content {
			block, ok := rawBlock.(map[string]any)
			if !ok {
				continue
			}
			switch firstString(block, "type") {
			case "text":
				txt := strings.TrimSpace(firstString(block, "text"))
				if txt == "" {
					continue
				}
				preview, _ := truncateRunes(txt, claudeMaxToolOutRunes)
				w.emit(protocol.EventAgentOutput, turnID, parentID, map[string]any{
					"agent_id":       parentID,
					"session_id":     w.cfg.SessionID,
					"turn_id":        turnID,
					"status":         "running",
					"current_action": "responding",
					"output_preview": preview,
					"updated_at":     now,
				})
			case "thinking":
				if strings.TrimSpace(firstString(block, "thinking", "text")) == "" {
					continue
				}
				w.emit(protocol.EventAgentUpdated, turnID, parentID, map[string]any{
					"agent_id":       parentID,
					"session_id":     w.cfg.SessionID,
					"turn_id":        turnID,
					"status":         "running",
					"current_action": "thinking",
					"updated_at":     now,
				})
			case "tool_use", "server_tool_use", "mcp_tool_use":
				w.handleToolUseBlockWithParentAndMsg(turnID, state, block, parentID, msgID)
			}
		}
		return
	}
	if msgID != "" && len(state.activeTools) > 0 {
		type entry struct {
			id   string
			meta claudeToolMeta
		}
		var stale []entry
		for id, meta := range state.activeTools {
			if !meta.isSubagent && !meta.isPlanTool && meta.parentAgentID == "" && meta.msgID != "" && meta.msgID != msgID {
				stale = append(stale, entry{id: id, meta: meta})
				delete(state.activeTools, id)
				w.markClaudeToolCompleted(state, id)
			}
		}
		sort.Slice(stale, func(i, j int) bool {
			if !stale[i].meta.startedAt.Equal(stale[j].meta.startedAt) {
				return stale[i].meta.startedAt.Before(stale[j].meta.startedAt)
			}
			return stale[i].id < stale[j].id
		})
		for _, item := range stale {
			w.emitClaudeToolDone(turnID, item.id, item.meta, "completed", false)
		}
	}
	if state.msgSeq == 0 {
		state.msgSeq = 1
	}
	modelID := firstString(msg, "model")

	textOrd := 0
	thinkOrd := 0
	for i, rawBlock := range content {
		block, ok := rawBlock.(map[string]any)
		if !ok {
			continue
		}
		bt := firstString(block, "type")
		switch bt {
		case "text":
			txt := firstString(block, "text")
			if txt == "" {
				continue
			}
			state.sawAnyAssistantText = true
			var itemID string
			if textOrd < len(state.streamedTextIDs) {
				// Re-use the exact itemID emitted by stream_event deltas so the UI updates
				// the bubble to completed without duplicating text.
				itemID = state.streamedTextIDs[textOrd]
			} else {
				itemID = fmt.Sprintf("msg_%s_%d_%d", turnID, state.msgSeq, i)
				if containsString(state.streamedTextIDs, itemID) {
					itemID = fmt.Sprintf("msg_%s_%d_%d_extra_%d", turnID, state.msgSeq, i, textOrd)
				}
			}
			textOrd++
			payload := map[string]any{"text": txt}
			if modelID != "" {
				payload["model_id"] = modelID
			}
			w.emit(protocol.EventMessageCompleted, turnID, itemID, payload)

		case "thinking":
			txt := firstString(block, "thinking", "text")
			if txt == "" {
				continue
			}
			var itemID string
			if thinkOrd < len(state.streamedThinkIDs) {
				itemID = state.streamedThinkIDs[thinkOrd]
			} else {
				itemID = fmt.Sprintf("rsn_%s_%d_%d", turnID, state.msgSeq, i)
				if containsString(state.streamedThinkIDs, itemID) {
					itemID = fmt.Sprintf("rsn_%s_%d_%d_extra_%d", turnID, state.msgSeq, i, thinkOrd)
				}
			}
			thinkOrd++
			w.emit(protocol.EventReasoningCompleted, turnID, itemID, map[string]any{"text": txt})

		case "tool_use", "server_tool_use", "mcp_tool_use":
			w.handleToolUseBlockWithParentAndMsg(turnID, state, block, "", msgID)
		}
	}

	// Reset streaming flags for any subsequent assistant message in the same turn.
	state.streamedTextIDs = nil
	state.streamedThinkIDs = nil
	state.streamedTextThisMsg = false
	state.streamedThinkMsg = false
	state.blockKinds = make(map[int]string)
	state.blockItemIDs = make(map[int]string)
	state.msgSeq++
}

func (w *claudeCodeWorker) handleToolUseBlock(turnID string, state *claudeStreamState, block map[string]any) {
	w.handleToolUseBlockWithParentAndMsg(turnID, state, block, "", "")
}

func (w *claudeCodeWorker) handleToolUseBlockWithParent(turnID string, state *claudeStreamState, block map[string]any, parentToolUseID string) {
	w.handleToolUseBlockWithParentAndMsg(turnID, state, block, parentToolUseID, "")
}

func (w *claudeCodeWorker) handleToolUseBlockWithParentAndMsg(turnID string, state *claudeStreamState, block map[string]any, parentToolUseID, msgID string) {
	callID := firstString(block, "id")
	if callID == "" {
		// Without a stable tool_use id a synthetic UUID could never match tool_result.
		return
	}
	if state.completedTools != nil && state.completedTools[callID] {
		return
	}
	if state.activeTools == nil {
		state.activeTools = make(map[string]claudeToolMeta)
	}
	toolName := firstString(block, "name")
	input, _ := block["input"].(map[string]any)
	parentAgentID := "agent_main"
	if parentToolUseID != "" {
		parentAgentID = parentToolUseID
	}

	if toolName == "Task" || toolName == "Agent" {
		now := time.Now().UnixMilli()
		name := firstString(input, "name", "subagent_type", "description")
		if name == "" {
			name = "Sub-Agent"
		}
		role := firstString(input, "subagent_type", "role")
		if role == "" {
			role = "helper"
		}
		prompt := firstString(input, "prompt", "task", "description")
		summary := firstString(input, "description", "task", "prompt")
		model := firstString(input, "model")
		state.activeTools[callID] = claudeToolMeta{
			name:          toolName,
			kind:          "agent",
			msgID:         msgID,
			isSubagent:    true,
			parentAgentID: parentAgentID,
			startedAt:     time.Now(),
			agentName:     name,
			agentRole:     role,
			prompt:        prompt,
			summary:       summary,
			model:         model,
		}
		payload := map[string]any{
			"agent_id":        callID,
			"session_id":      w.cfg.SessionID,
			"turn_id":         turnID,
			"parent_agent_id": parentAgentID,
			"name":            name,
			"role":            role,
			"status":          "running",
			"task_summary":    summary,
			"prompt":          prompt,
			"current_action":  "running",
			"started_at":      now,
			"updated_at":      now,
		}
		if model != "" {
			payload["model_ref"] = model
			payload["model"] = model
		}
		w.emit(protocol.EventAgentSpawned, turnID, callID, payload)
		return
	}

	if toolName == "TodoWrite" {
		if parentToolUseID == "" {
			if rawTodos, hasTodos := input["todos"].([]any); hasTodos {
				steps := normalizeClaudeTodoSteps(rawTodos)
				state.activeTools[callID] = claudeToolMeta{
					name:       toolName,
					kind:       "plan",
					msgID:      msgID,
					isPlanTool: true,
					startedAt:  time.Now(),
				}
				w.emit(protocol.EventPlanUpdated, turnID, callID, map[string]any{
					"steps": steps,
				})
				return
			}
		} else {
			state.activeTools[callID] = claudeToolMeta{
				name:          toolName,
				kind:          "plan",
				msgID:         msgID,
				isPlanTool:    true,
				parentAgentID: parentToolUseID,
				startedAt:     time.Now(),
			}
			return
		}
	}

	kind, title, argsPreview, riskLevel := classifyClaudeToolUse(toolName, input)
	var diffEntry map[string]any
	if kind == "file_edit" {
		diffEntry = buildClaudeDiffFileEntry(toolName, input, w.cfg.WorkspacePath)
	}
	state.activeTools[callID] = claudeToolMeta{
		name:          toolName,
		kind:          kind,
		msgID:         msgID,
		parentAgentID: parentToolUseID,
		diffEntry:     diffEntry,
		startedAt:     time.Now(),
	}

	startedPayload := map[string]any{
		"call_id":      callID,
		"kind":         kind,
		"name":         toolName,
		"title":        title,
		"args_preview": argsPreview,
		"risk_level":   riskLevel,
	}
	if parentToolUseID != "" {
		startedPayload["parent_agent_id"] = parentToolUseID
	}
	if input != nil {
		startedPayload["args"] = input
	}
	w.emit(protocol.EventToolStarted, turnID, callID, startedPayload)
}

func isMewHubWebMCPTool(toolName string) bool {
	return strings.HasPrefix(toolName, "mcp__mewhub_web__")
}

func classifyClaudeToolUse(toolName string, input map[string]any) (kind, title, argsPreview, riskLevel string) {
	switch toolName {
	case "Bash":
		cmd := firstString(input, "command")
		desc := firstString(input, "description")
		title = desc
		if title == "" {
			title = cmd
		}
		if title == "" {
			title = "Bash"
		}
		return "shell", title, cmd, string(sandbox.RiskL1)
	case "Edit", "Write", "MultiEdit", "NotebookEdit":
		fp := firstString(input, "file_path", "path", "notebook_path")
		title = toolName
		if fp != "" {
			title = toolName + " " + fp
		}
		return "file_edit", title, fp, string(sandbox.RiskL1)
	case "Read":
		fp := firstString(input, "file_path", "path")
		title = "Read"
		if fp != "" {
			title = "Read " + fp
		}
		return "file_read", title, fp, string(sandbox.RiskL0)
	case "Glob", "LS":
		pat := firstString(input, "pattern", "path")
		title = toolName
		if pat != "" {
			title = toolName + " " + pat
		}
		return "list_files", title, pat, string(sandbox.RiskL0)
	case "Grep":
		pat := firstString(input, "pattern", "query", "path")
		title = "Grep"
		if pat != "" {
			title = "Grep " + pat
		}
		return "search", title, pat, string(sandbox.RiskL0)
	case "WebSearch":
		q := firstString(input, "query")
		return "web_search", "WebSearch " + q, q, string(sandbox.RiskL0)
	case "WebFetch":
		u := firstString(input, "url")
		return "web_fetch", "WebFetch " + u, u, string(sandbox.RiskL0)
	case "TodoWrite":
		return "plan", "TodoWrite", compactJSONPreview(input, 240), string(sandbox.RiskL0)
	default:
		if strings.HasPrefix(toolName, "mcp__") {
			risk := string(sandbox.RiskL1)
			if isMewHubWebMCPTool(toolName) {
				risk = string(sandbox.RiskL0)
			}
			return "mcp", toolName, compactJSONPreview(input, 240), risk
		}
		return "tool", toolName, compactJSONPreview(input, 240), string(sandbox.RiskL1)
	}
}

func (w *claudeCodeWorker) handleUserEvent(turnID string, state *claudeStreamState, raw map[string]any) {
	msg, ok := raw["message"].(map[string]any)
	if !ok || msg == nil {
		return
	}
	content, ok := msg["content"].([]any)
	if !ok {
		return
	}
	evParentID := strings.TrimSpace(firstString(raw, "parent_tool_use_id"))
	for _, rawBlock := range content {
		block, ok := rawBlock.(map[string]any)
		if !ok {
			continue
		}
		bt := firstString(block, "type")
		if bt != "tool_result" && !strings.HasSuffix(bt, "_tool_result") {
			continue
		}
		callID := firstString(block, "tool_use_id", "id")
		if callID == "" {
			continue
		}
		isErr, _ := block["is_error"].(bool)
		rawOutput := extractClaudeToolResultText(block["content"])

		meta, hasMeta := state.activeTools[callID]
		if hasMeta {
			delete(state.activeTools, callID)
		}
		w.markClaudeToolCompleted(state, callID)
		parentID := evParentID
		if hasMeta && meta.parentAgentID != "" {
			parentID = meta.parentAgentID
		}
		var durationMs int64
		if hasMeta && !meta.startedAt.IsZero() {
			durationMs = time.Since(meta.startedAt).Milliseconds()
		}

		if hasMeta && meta.isPlanTool {
			continue
		}

		if hasMeta && meta.isSubagent {
			output, _ := truncateRunes(cleanClaudeAgentOutputPreview(rawOutput), claudeMaxToolOutRunes)
			now := time.Now().UnixMilli()
			status := "completed"
			evType := protocol.EventAgentCompleted
			if isErr {
				status = "failed"
				evType = protocol.EventAgentFailed
			}
			w.flushClaudeChildTools(turnID, state, callID, status, isErr)
			resolvedParent := parentID
			if resolvedParent == "" {
				resolvedParent = "agent_main"
			}
			payload := map[string]any{
				"agent_id":        callID,
				"session_id":      w.cfg.SessionID,
				"turn_id":         turnID,
				"parent_agent_id": resolvedParent,
				"name":            meta.agentName,
				"role":            meta.agentRole,
				"status":          status,
				"task_summary":    meta.summary,
				"prompt":          meta.prompt,
				"current_action":  status,
				"output_preview":  output,
				"updated_at":      now,
				"completed_at":    now,
			}
			if meta.model != "" {
				payload["model_ref"] = meta.model
				payload["model"] = meta.model
			}
			w.emit(evType, turnID, callID, payload)
			continue
		}

		output, truncated := truncateRunes(rawOutput, claudeMaxToolOutRunes)
		if !isErr && hasMeta && meta.diffEntry != nil {
			w.emit(protocol.EventFileDiffUpdated, turnID, callID, map[string]any{
				"files": []map[string]any{meta.diffEntry},
			})
		}

		streamName := "stdout"
		status := "completed"
		if isErr {
			streamName = "stderr"
			status = "failed"
		}
		if output != "" {
			deltaPayload := map[string]any{
				"call_id":   callID,
				"stream":    streamName,
				"delta":     output,
				"truncated": truncated,
			}
			if parentID != "" {
				deltaPayload["parent_agent_id"] = parentID
			}
			w.emit(protocol.EventToolOutputDelta, turnID, callID, deltaPayload)
		}
		kind := "tool"
		toolName := ""
		if hasMeta {
			if meta.kind != "" {
				kind = meta.kind
			}
			toolName = meta.name
		}
		completedPayload := map[string]any{
			"call_id":     callID,
			"kind":        kind,
			"status":      status,
			"is_error":    isErr,
			"duration_ms": durationMs,
			"truncated":   truncated,
		}
		if parentID != "" {
			completedPayload["parent_agent_id"] = parentID
		}
		if toolName != "" {
			completedPayload["name"] = toolName
		}
		// On error, output was already emitted via tool.output_delta(stream="stderr").
		// Omit duplicating identical text in tool.completed.output.
		if !isErr {
			completedPayload["output"] = output
		}
		w.emit(protocol.EventToolCompleted, turnID, callID, completedPayload)
	}
}

func isClaudeFatalResultError(msg string) bool {
	lower := strings.ToLower(strings.TrimSpace(msg))
	if lower == "" {
		return false
	}
	return strings.HasPrefix(lower, "api error") ||
		strings.Contains(lower, "401") ||
		strings.Contains(lower, "unauthorized") ||
		strings.Contains(lower, "invalid api key") ||
		strings.Contains(lower, "session token") ||
		strings.Contains(lower, "credit balance") ||
		strings.Contains(lower, "authentication")
}

func (w *claudeCodeWorker) handleResultEvent(turn *claudeActiveTurn, state *claudeStreamState, effectiveModel string, raw map[string]any) {
	if sid := firstString(raw, "session_id"); sid != "" {
		w.recordSessionID(sid)
	}

	usage, _ := raw["usage"].(map[string]any)
	inTok := int64FromMap(usage, "input_tokens")
	cacheRead := int64FromMap(usage, "cache_read_input_tokens")
	cacheCreate := int64FromMap(usage, "cache_creation_input_tokens")
	outTok := int64FromMap(usage, "output_tokens")
	cachedTok := cacheRead + cacheCreate
	cost := float64FromMap(raw, "total_cost_usd")
	w.mu.Lock()
	turnCost := cost
	if cost > 0 && w.lastTotalCostUSD > 0 {
		if cost >= w.lastTotalCostUSD {
			turnCost = cost - w.lastTotalCostUSD
		}
	}
	if cost > w.lastTotalCostUSD {
		w.lastTotalCostUSD = cost
	}
	w.mu.Unlock()
	if inTok > 0 || outTok > 0 || cachedTok > 0 || turnCost > 0 || cost > 0 {
		w.emit(protocol.EventUsageMetrics, turn.turnID, "", map[string]any{
			"source":         "claude_code",
			"input_tokens":   inTok,
			"output_tokens":  outTok,
			"cached_tokens":  cachedTok,
			"estimated_usd":  turnCost,
			"total_cost_usd": cost,
			"model_id":       effectiveModel,
			"provider_id":    w.cfg.ProviderID,
		})
	}

	subtype := firstString(raw, "subtype")
	isErr, _ := raw["is_error"].(bool)
	resText := strings.TrimSpace(firstString(raw, "result"))
	if strings.EqualFold(subtype, "success") && isErr && (state.sawAnyAssistantText || (resText != "" && !isClaudeFatalResultError(resText))) {
		w.emit(protocol.EventSystemNotice, turn.turnID, "", map[string]any{
			"severity": "warning",
			"code":     "tool_policy_denied",
			"message":  "One or more tool calls were blocked by the active permission policy during this turn.",
		})
		w.mu.Lock()
		if !state.sawAnyAssistantText && resText != "" {
			turn.pendingFallbackText = resText
		}
		turn.pendingTerminalType = protocol.EventTurnCompleted
		turn.pendingTerminalPayload = map[string]any{
			"status":  "completed",
			"subtype": subtype,
		}
		w.mu.Unlock()
		return
	}
	if isErr || strings.HasPrefix(strings.ToLower(subtype), "error") {
		errMsg := strings.TrimSpace(firstString(raw, "result", "error"))
		if errMsg == "" {
			if errs, ok := raw["errors"].([]any); ok {
				var parts []string
				for _, e := range errs {
					if s, ok := e.(string); ok && strings.TrimSpace(s) != "" {
						parts = append(parts, strings.TrimSpace(s))
					}
				}
				errMsg = strings.Join(parts, "; ")
			}
		}
		if errMsg == "" {
			if subtype != "" {
				errMsg = "Claude Code turn failed (" + subtype + ")"
			} else {
				errMsg = "Claude Code turn failed"
			}
		}
		w.mu.Lock()
		turn.isErrorResult = true
		turn.resultErrMsg = errMsg
		turn.pendingTerminalType = protocol.EventTurnFailed
		turn.pendingTerminalPayload = map[string]any{
			"error":   errMsg,
			"message": errMsg,
			"status":  "failed",
			"subtype": subtype,
		}
		w.mu.Unlock()
		return
	}

	w.mu.Lock()
	if !state.sawAnyAssistantText && resText != "" {
		turn.pendingFallbackText = resText
	}
	turn.pendingTerminalType = protocol.EventTurnCompleted
	turn.pendingTerminalPayload = map[string]any{
		"status":  "completed",
		"subtype": subtype,
	}
	w.mu.Unlock()
}

func (w *claudeCodeWorker) handleControlRequest(turn *claudeActiveTurn, attemptDone <-chan struct{}, raw map[string]any) {
	requestID := firstString(raw, "request_id")
	reqObj, _ := raw["request"].(map[string]any)
	if requestID == "" || reqObj == nil {
		return
	}
	subtype := firstString(reqObj, "subtype")
	toolName := firstString(reqObj, "tool_name")
	input, _ := reqObj["input"].(map[string]any)
	if subtype != "" && subtype != "can_use_tool" {
		_ = turn.writeJSONLine(map[string]any{
			"type": "control_response",
			"response": map[string]any{
				"subtype":    "error",
				"request_id": requestID,
				"error":      "unsupported control request subtype: " + subtype,
			},
		})
		return
	}

	isUserInput := strings.EqualFold(toolName, "AskUserQuestion") || strings.EqualFold(toolName, "ask_user_question")
	var (
		kind        string
		title       string
		cmdStr      string
		diffPreview string
		questions   []map[string]any
		risk        sandbox.RiskAssessment
	)

	if isUserInput {
		kind = "user_input"
		questions = normalizeClaudeQuestions(input["questions"])
		if len(questions) > 0 {
			title = firstString(questions[0], "header", "question")
		}
		if title == "" {
			title = "Claude Code requested user input"
		}
		cmdStr = title
		risk = sandbox.RiskAssessment{Level: sandbox.RiskL1, Reasons: []string{"agent requested user input"}}
	} else {
		switch toolName {
		case "Bash":
			kind = "command"
			cmdStr = firstString(input, "command")
			title = firstString(input, "description", "command")
			if title == "" {
				title = "Bash command"
			}
			risk = sandbox.ClassifyCommand(cmdStr, w.cfg.WorkspacePath)
		case "Read", "Glob", "Grep", "LS", "NotebookRead", "TodoRead", "TodoWrite", "ToolSearch", "ListAgents", "ReportFindings", "Skill", "WebFetch", "WebSearch":
			kind = "tool"
			title = toolName
			cmdStr = compactJSONPreview(input, 240)
			risk = sandbox.RiskAssessment{Level: sandbox.RiskL0, Reasons: []string{"read-only tool"}}
		case "Edit", "Write", "MultiEdit", "NotebookEdit":
			kind = "file_change"
			fp := firstString(input, "file_path", "path", "notebook_path")
			title = toolName
			if fp != "" {
				title = toolName + " " + fp
			}
			cmdStr = fp
			if diffEntry := buildClaudeDiffFileEntry(toolName, input, w.cfg.WorkspacePath); diffEntry != nil {
				diffPreview = firstString(diffEntry, "raw_diff", "diff")
			}
			risk = sandbox.RiskAssessment{Level: sandbox.RiskL1, Reasons: []string{"workspace file edit"}}
		default:
			if strings.HasPrefix(toolName, "mcp__") {
				kind = "mcp_tool"
				title = toolName
				cmdStr = compactJSONPreview(input, 240)
				if isMewHubWebMCPTool(toolName) {
					risk = sandbox.RiskAssessment{Level: sandbox.RiskL0, Reasons: []string{"built-in MewHub web tool"}}
				} else {
					risk = sandbox.RiskAssessment{Level: sandbox.RiskL2, Reasons: []string{"external MCP tool call"}}
				}
			} else {
				kind = "permission_escalation"
				title = toolName
				cmdStr = compactJSONPreview(input, 240)
				risk = sandbox.RiskAssessment{Level: sandbox.RiskL2, Reasons: []string{"tool execution request"}}
			}
		}
	}

	if !isUserInput {
		curPolicy := turn.getPolicy()
		switch {
		case sandbox.IsFullBypassPolicy(curPolicy):
			_ = turn.writeJSONLine(buildClaudeControlAllow(requestID, input, nil, false))
			w.emit(protocol.EventApprovalResolved, turn.turnID, "", map[string]any{
				"approval_id": "auto_" + uuid.NewString(),
				"kind":        kind,
				"method":      toolName,
				"risk_level":  string(risk.Level),
				"decision":    "allow_session",
				"resolved_by": "policy_auto",
			})
			return
		case curPolicy == "plan":
			if risk.Level == sandbox.RiskL0 {
				_ = turn.writeJSONLine(buildClaudeControlAllow(requestID, input, nil, false))
				w.emit(protocol.EventApprovalResolved, turn.turnID, "", map[string]any{
					"approval_id": "auto_" + uuid.NewString(),
					"kind":        kind,
					"method":      toolName,
					"risk_level":  string(risk.Level),
					"decision":    "allow_once",
					"resolved_by": "policy_auto",
				})
				return
			}
			_ = turn.writeJSONLine(buildClaudeControlDeny(requestID, "Blocked by MewHub Plan Mode (read-only)."))
			w.emit(protocol.EventApprovalResolved, turn.turnID, "", map[string]any{
				"approval_id": "plan_" + uuid.NewString(),
				"kind":        kind,
				"method":      toolName,
				"risk_level":  string(risk.Level),
				"decision":    "deny",
				"resolved_by": "policy_plan",
			})
			return
		case curPolicy == "sandbox_auto" && sandbox.ShouldAutoApprove(curPolicy, risk.Level):
			_ = turn.writeJSONLine(buildClaudeControlAllow(requestID, input, nil, false))
			w.emit(protocol.EventApprovalResolved, turn.turnID, "", map[string]any{
				"approval_id": "auto_" + uuid.NewString(),
				"kind":        kind,
				"method":      toolName,
				"risk_level":  string(risk.Level),
				"decision":    "allow_once",
				"resolved_by": "policy_auto",
			})
			return
		}
	}

	if !isUserInput && risk.Level != sandbox.RiskL3 {
		w.apprMu.Lock()
		maxAllowed, hasSessionAllow := w.sessionAllowedTools[toolName]
		w.apprMu.Unlock()
		if hasSessionAllow && sandboxRiskRank(risk.Level) <= sandboxRiskRank(maxAllowed) {
			_ = turn.writeJSONLine(buildClaudeControlAllow(requestID, input, nil, false))
			w.emit(protocol.EventApprovalResolved, turn.turnID, "", map[string]any{
				"approval_id": "auto_" + uuid.NewString(),
				"kind":        kind,
				"method":      toolName,
				"risk_level":  string(risk.Level),
				"decision":    "allow_session",
				"resolved_by": "session_allow",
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
	pending := &claudePendingApproval{
		approvalID: approvalID,
		requestID:  requestID,
		turnID:     turn.turnID,
		toolName:   toolName,
		kind:       kind,
		ch:         make(chan claudeApprovalOutcome, 1),
	}

	w.apprMu.Lock()
	w.pendingApprovals[approvalID] = pending
	w.apprMu.Unlock()

	if w.cb.OnApprovalRequest != nil {
		w.cb.OnApprovalRequest(ApprovalNotice{
			ApprovalID:  approvalID,
			SessionID:   w.cfg.SessionID,
			TurnID:      turn.turnID,
			RPCID:       requestID,
			Kind:        kind,
			Method:      toolName,
			Title:       title,
			Command:     cmdStr,
			DiffPreview: diffPreview,
			RiskLevel:   string(risk.Level),
			RiskReasons: risk.Reasons,
			Questions:   questions,
			RawParams:   reqObj,
			ExpiresAt:   expiresAt,
		})
	}

	// Do not emit EventApprovalRequested if OnApprovalRequest synchronously resolved it.
	w.apprMu.Lock()
	curPending, stillPending := w.pendingApprovals[approvalID]
	alreadyResolved := !stillPending || curPending.resolved.Load()
	w.apprMu.Unlock()
	if !alreadyResolved {
		evPayload := map[string]any{
			"approval_id":  approvalID,
			"kind":         kind,
			"method":       toolName,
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
		w.emit(protocol.EventApprovalRequested, turn.turnID, "", evPayload)
	}

	timer := time.NewTimer(approvalTimeout)
	defer timer.Stop()

	var (
		outcome    claudeApprovalOutcome
		resolvedBy = "user"
	)
	notifyCancelled := func(out claudeApprovalOutcome) {
		dec := strings.TrimSpace(out.decision)
		if dec == "" {
			dec = "deny"
		}
		rb := strings.TrimSpace(out.resolvedBy)
		if rb == "" {
			rb = "cancelled"
		}
		w.notifyPendingApprovalResolved(pending, dec, rb)
	}
	select {
	case outcome = <-pending.ch:
		if outcome.cancelled {
			w.deletePendingApproval(approvalID)
			notifyCancelled(outcome)
			return
		}
	case <-timer.C:
		w.deletePendingApproval(approvalID)
		timeoutOutcome := claudeApprovalOutcome{decision: "deny", steerText: "Approval timed out."}
		if !pending.deliver(timeoutOutcome) {
			outcome = <-pending.ch
			if outcome.cancelled {
				notifyCancelled(outcome)
				return
			}
			break
		}
		outcome = <-pending.ch
		resolvedBy = "timeout"
		w.notifyPendingApprovalResolved(pending, "deny", resolvedBy)
	case <-attemptDone:
		w.deletePendingApproval(approvalID)
		if !pending.deliver(claudeApprovalOutcome{cancelled: true}) {
			outcome = <-pending.ch
			if outcome.cancelled {
				notifyCancelled(outcome)
			}
			return
		}
		w.notifyPendingApprovalResolved(pending, "deny", "turn_ended")
		return
	case <-turn.done:
		w.deletePendingApproval(approvalID)
		if !pending.deliver(claudeApprovalOutcome{cancelled: true}) {
			outcome = <-pending.ch
			if outcome.cancelled {
				notifyCancelled(outcome)
			}
			return
		}
		w.mu.Lock()
		interrupted := turn.interrupted
		w.mu.Unlock()
		reason := "turn_ended"
		if interrupted {
			reason = "turn_interrupted"
		}
		w.notifyPendingApprovalResolved(pending, "deny", reason)
		return
	}
	w.deletePendingApproval(approvalID)

	if isClaudeAllowDecision(outcome.decision) {
		if !isUserInput && risk.Level != sandbox.RiskL3 && isClaudeSessionAllowDecision(outcome.decision) && toolName != "" {
			w.apprMu.Lock()
			if w.sessionAllowedTools == nil {
				w.sessionAllowedTools = make(map[string]sandbox.RiskLevel)
			}
			prev, exists := w.sessionAllowedTools[toolName]
			if !exists || sandboxRiskRank(risk.Level) > sandboxRiskRank(prev) {
				w.sessionAllowedTools[toolName] = risk.Level
			}
			w.apprMu.Unlock()
		}
		_ = turn.writeJSONLine(buildClaudeControlAllow(requestID, input, outcome.answers, isUserInput))
		return
	}

	denyMsg := strings.TrimSpace(outcome.steerText)
	if denyMsg == "" {
		if resolvedBy == "timeout" {
			denyMsg = "Approval timed out."
		} else {
			denyMsg = "User denied tool execution."
		}
	}
	_ = turn.writeJSONLine(buildClaudeControlDeny(requestID, denyMsg))
}

func sandboxRiskRank(level sandbox.RiskLevel) int {
	switch level {
	case sandbox.RiskL0:
		return 0
	case sandbox.RiskL1:
		return 1
	case sandbox.RiskL2:
		return 2
	case sandbox.RiskL3:
		return 3
	default:
		return 2
	}
}

func (w *claudeCodeWorker) notifyApprovalResolved(approvalID, turnID, decision, resolvedBy string) {
	if w.cb.OnApprovalResolved != nil {
		w.cb.OnApprovalResolved(approvalID, decision, resolvedBy)
	}
	w.emit(protocol.EventApprovalResolved, turnID, "", map[string]any{
		"approval_id": approvalID,
		"decision":    decision,
		"resolved_by": resolvedBy,
	})
}

func (w *claudeCodeWorker) notifyPendingApprovalResolved(p *claudePendingApproval, decision, resolvedBy string) {
	p.notifyOnce.Do(func() {
		w.notifyApprovalResolved(p.approvalID, p.turnID, decision, resolvedBy)
	})
}

func (w *claudeCodeWorker) CancelPendingApprovals(turnID, reason string) {
	if strings.TrimSpace(reason) == "" {
		reason = "cancelled"
	}
	var targets []*claudePendingApproval
	w.apprMu.Lock()
	for id, p := range w.pendingApprovals {
		if turnID != "" && p.turnID != "" && p.turnID != turnID {
			continue
		}
		targets = append(targets, p)
		delete(w.pendingApprovals, id)
	}
	w.apprMu.Unlock()
	for _, p := range targets {
		if p.deliver(claudeApprovalOutcome{decision: "cancel", cancelled: true, resolvedBy: reason}) {
			w.notifyPendingApprovalResolved(p, "cancel", reason)
		}
	}
}

func (w *claudeCodeWorker) deletePendingApproval(approvalID string) {
	w.apprMu.Lock()
	delete(w.pendingApprovals, approvalID)
	w.apprMu.Unlock()
}

func (w *claudeCodeWorker) handleControlCancelRequest(raw map[string]any) {
	requestID := firstString(raw, "request_id")
	if requestID == "" {
		if reqObj, ok := raw["request"].(map[string]any); ok {
			requestID = firstString(reqObj, "request_id")
		}
	}
	if requestID == "" {
		return
	}
	var target *claudePendingApproval
	w.apprMu.Lock()
	for id, p := range w.pendingApprovals {
		if p.requestID == requestID {
			target = p
			delete(w.pendingApprovals, id)
			break
		}
	}
	w.apprMu.Unlock()
	if target != nil {
		target.deliver(claudeApprovalOutcome{cancelled: true})
	}
}

func isClaudeAllowDecision(decision string) bool {
	switch strings.ToLower(strings.TrimSpace(decision)) {
	case "allow", "allow_once", "accept", "approve", "allow_session", "acceptforsession", "allow_rule":
		return true
	default:
		return false
	}
}

func isClaudeSessionAllowDecision(decision string) bool {
	switch strings.ToLower(strings.TrimSpace(decision)) {
	case "allow_session", "acceptforsession", "allow_rule":
		return true
	default:
		return false
	}
}

func buildClaudeControlAllow(requestID string, input map[string]any, answers map[string][]string, isUserInput bool) map[string]any {
	updated := make(map[string]any, len(input)+1)
	for k, v := range input {
		updated[k] = v
	}
	if isUserInput && len(answers) > 0 {
		flat := make(map[string]string, len(answers))
		for k, vals := range answers {
			flat[k] = strings.Join(vals, ", ")
		}
		updated["answers"] = flat
	}
	return map[string]any{
		"type": "control_response",
		"response": map[string]any{
			"subtype":    "success",
			"request_id": requestID,
			"response": map[string]any{
				"behavior":     "allow",
				"updatedInput": updated,
			},
		},
	}
}

func buildClaudeControlDeny(requestID, message string) map[string]any {
	return map[string]any{
		"type": "control_response",
		"response": map[string]any{
			"subtype":    "success",
			"request_id": requestID,
			"response": map[string]any{
				"behavior": "deny",
				"message":  message,
			},
		},
	}
}

func (w *claudeCodeWorker) SteerTurn(_ context.Context, _, _ string) error {
	return errors.New("mid-turn steer unsupported in claude-code mode")
}

func (w *claudeCodeWorker) ResolveApproval(ctx context.Context, approvalID, decision, steerText string) error {
	return w.ResolveApprovalWithAnswers(ctx, approvalID, decision, steerText, nil)
}

func (w *claudeCodeWorker) ResolveApprovalWithAnswers(ctx context.Context, approvalID, decision, steerText string, answers map[string][]string) error {
	return w.ResolveApprovalWithAnswersBy(ctx, approvalID, decision, steerText, answers, "user")
}

func (w *claudeCodeWorker) ResolveApprovalWithAnswersBy(_ context.Context, approvalID, decision, steerText string, answers map[string][]string, resolvedBy string) error {
	resolvedBy = strings.TrimSpace(resolvedBy)
	if resolvedBy == "" {
		resolvedBy = "user"
	}
	w.apprMu.Lock()
	pending, ok := w.pendingApprovals[approvalID]
	if ok {
		delete(w.pendingApprovals, approvalID)
	}
	w.apprMu.Unlock()
	if !ok {
		return fmt.Errorf("approval %s not pending", approvalID)
	}
	delivered := pending.deliver(claudeApprovalOutcome{
		decision:   decision,
		steerText:  steerText,
		answers:    answers,
		resolvedBy: resolvedBy,
	})
	if !delivered {
		return fmt.Errorf("approval %s already resolved", approvalID)
	}
	w.notifyPendingApprovalResolved(pending, decision, resolvedBy)
	return nil
}

func (w *claudeCodeWorker) StartCompact(ctx context.Context) (string, bool, error) {
	w.mu.Lock()
	sid := w.claudeSessionID
	w.mu.Unlock()
	if sid == "" {
		return "", false, errors.New("no active Claude Code session to compact")
	}
	turn, err := w.startTurnInternal(ctx, TurnRequest{
		Prompt:         "/compact",
		ApprovalPolicy: "plan",
	}, claudeTurnOptions{
		ephemeralPolicy:       true,
		suppressCompactNotice: false,
		isCompact:             true,
		timeout:               5 * time.Minute,
	})
	if err != nil {
		return "", false, err
	}
	return turn.turnID, true, nil
}

func (w *claudeCodeWorker) CompactThread(ctx context.Context) error {
	w.mu.Lock()
	sid := w.claudeSessionID
	w.mu.Unlock()
	if sid == "" {
		return errors.New("no active Claude Code session to compact")
	}
	turn, err := w.startTurnInternal(ctx, TurnRequest{
		Prompt:         "/compact",
		ApprovalPolicy: "plan",
	}, claudeTurnOptions{
		ephemeralPolicy:       true,
		suppressCompactNotice: true,
		timeout:               5 * time.Minute,
	})
	if err != nil {
		return err
	}
	select {
	case <-turn.finished:
	case <-ctx.Done():
		_ = w.InterruptTurn(context.Background(), turn.turnID)
		return ctx.Err()
	}
	w.mu.Lock()
	isErr := turn.isErrorResult
	errMsg := turn.resultErrMsg
	exitErr := turn.exitErr
	w.mu.Unlock()
	if isErr {
		return errors.New(errMsg)
	}
	return exitErr
}

func (w *claudeCodeWorker) StartReview(ctx context.Context, instructions, baseBranch string) (string, error) {
	return w.StartReviewWithTarget(ctx, instructions, baseBranch, "")
}

func (w *claudeCodeWorker) StartReviewWithTarget(ctx context.Context, instructions, baseBranch, commitSHA string) (string, error) {
	instructions = strings.TrimSpace(instructions)
	baseBranch = strings.TrimSpace(baseBranch)
	commitSHA = strings.TrimSpace(commitSHA)

	var prompt strings.Builder
	if commitSHA != "" {
		fmt.Fprintf(&prompt, "Perform a focused code review of commit `%s` (`git show %s`).", commitSHA, commitSHA)
	} else if baseBranch != "" {
		fmt.Fprintf(&prompt, "Perform a focused code review comparing the current working tree and commits against base branch `%s` (`git diff %s...HEAD` and `git status`).", baseBranch, baseBranch)
	} else {
		prompt.WriteString("Perform a focused code review of the current uncommitted working tree changes (`git status` and `git diff`).")
	}
	prompt.WriteString(" Identify bugs, security issues, edge cases, and test gaps with concise file/line references. Do not modify files.")
	if instructions != "" {
		fmt.Fprintf(&prompt, "\n\nAdditional focus instructions:\n%s", instructions)
	}
	turn, err := w.startTurnInternal(ctx, TurnRequest{
		Prompt:         prompt.String(),
		ApprovalPolicy: "plan",
	}, claudeTurnOptions{
		ephemeralPolicy: true,
	})
	if err != nil {
		return "", err
	}
	return turn.turnID, nil
}

func (w *claudeCodeWorker) RunShellCommand(ctx context.Context, command string, timeoutMs int64) error {
	_, err := w.runShellCommandExec(ctx, command, timeoutMs)
	return err
}

func (w *claudeCodeWorker) RunShellCommandDetailed(ctx context.Context, command string, timeoutMs int64) (ShellCommandResult, error) {
	res, err := w.runShellCommandExec(ctx, command, timeoutMs)
	if err != nil {
		if _, isExit := err.(*exec.ExitError); isExit {
			return res, nil
		}
	}
	return res, err
}

func (w *claudeCodeWorker) runShellCommandExec(ctx context.Context, command string, timeoutMs int64) (ShellCommandResult, error) {
	command = strings.TrimSpace(command)
	if command == "" {
		return ShellCommandResult{}, errors.New("command is required")
	}
	if ctx == nil {
		ctx = context.Background()
	}
	timeout := 60 * time.Second
	if timeoutMs > 0 {
		timeout = time.Duration(timeoutMs) * time.Millisecond
	}
	runCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	turnID := "trn_sh_" + uuid.NewString()
	itemID := "cmd_" + uuid.NewString()
	w.emit(protocol.EventToolStarted, turnID, itemID, map[string]any{
		"call_id":      itemID,
		"kind":         "shell",
		"title":        command,
		"args_preview": command,
	})

	cmd := exec.CommandContext(runCtx, "sh", "-c", command)
	if strings.TrimSpace(w.cfg.WorkspacePath) != "" {
		cmd.Dir = w.cfg.WorkspacePath
	}
	baseEnv := ScrubSubprocessEnv(os.Environ())
	cmd.Env = replaceOrAppendPath(baseEnv, claudeAugmentedPath(baseEnv))
	sandbox.ConfigureProcessGroup(cmd)
	cmd.Cancel = func() error {
		if cmd.Process != nil {
			return sandbox.KillProcessGroup(cmd.Process.Pid, 500*time.Millisecond)
		}
		return nil
	}
	cmd.WaitDelay = 1 * time.Second

	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return ShellCommandResult{}, err
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		_ = stdout.Close()
		return ShellCommandResult{}, err
	}
	if err := cmd.Start(); err != nil {
		_ = stdout.Close()
		_ = stderr.Close()
		w.emit(protocol.EventToolCompleted, turnID, itemID, map[string]any{
			"call_id": itemID,
			"kind":    "shell",
			"status":  "failed",
			"output":  err.Error(),
		})
		return ShellCommandResult{}, err
	}

	var (
		outMu     sync.Mutex
		outBuf    strings.Builder
		stdoutBuf strings.Builder
		stderrBuf strings.Builder
		wg        sync.WaitGroup
	)
	stream := func(r io.Reader, name string) {
		defer wg.Done()
		sc := bufio.NewScanner(r)
		sc.Buffer(make([]byte, 0, 16*1024), 1024*1024)
		for sc.Scan() {
			line := sc.Text() + "\n"
			outMu.Lock()
			outBuf.WriteString(line)
			if name == "stderr" {
				stderrBuf.WriteString(line)
			} else {
				stdoutBuf.WriteString(line)
			}
			outMu.Unlock()
			w.emit(protocol.EventToolOutputDelta, turnID, itemID, map[string]any{
				"call_id": itemID,
				"stream":  name,
				"delta":   line,
			})
		}
	}
	wg.Add(2)
	go stream(stdout, "stdout")
	go stream(stderr, "stderr")
	wg.Wait()

	waitErr := cmd.Wait()
	exitCode := 0
	status := "completed"
	if waitErr != nil {
		status = "failed"
		if ee, ok := waitErr.(*exec.ExitError); ok {
			exitCode = ee.ExitCode()
		} else {
			exitCode = 1
		}
	}
	output, truncated := truncateRunes(outBuf.String(), claudeMaxToolOutRunes)
	stdoutStr, _ := truncateRunes(stdoutBuf.String(), claudeMaxToolOutRunes)
	stderrStr, _ := truncateRunes(stderrBuf.String(), claudeMaxToolOutRunes)
	w.emit(protocol.EventToolCompleted, turnID, itemID, map[string]any{
		"call_id":   itemID,
		"kind":      "shell",
		"status":    status,
		"exit_code": exitCode,
		"is_error":  waitErr != nil,
		"output":    output,
		"truncated": truncated,
	})
	return ShellCommandResult{
		ExitCode: exitCode,
		Stdout:   stdoutStr,
		Stderr:   stderrStr,
		Output:   output,
	}, waitErr
}

func (w *claudeCodeWorker) ListMCPStatus(_ context.Context) ([]map[string]any, error) {
	servers := buildClaudeMCPServersMap(w.cfg)
	w.mu.Lock()
	live := w.mcpStatuses
	w.mu.Unlock()
	if len(live) > 0 {
		out := make([]map[string]any, 0, len(live))
		for _, m := range live {
			cp := make(map[string]any, len(m)+1)
			for k, v := range m {
				cp[k] = v
			}
			if firstString(cp, "url") == "" {
				if name := firstString(cp, "name"); name != "" {
					cfgEntry, ok := servers[name]
					if !ok {
						cfgEntry, ok = servers[sanitizeTOMLKey(name)]
					}
					if ok {
						if u := firstString(cfgEntry, "url"); u != "" {
							cp["url"] = u
						}
					}
				}
			}
			out = append(out, cp)
		}
		return out, nil
	}
	keys := make([]string, 0, len(servers))
	for k := range servers {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	out := make([]map[string]any, 0, len(keys))
	for _, name := range keys {
		entry := map[string]any{
			"name":   name,
			"status": "configured",
		}
		if u := firstString(servers[name], "url"); u != "" {
			entry["url"] = u
		}
		out = append(out, entry)
	}
	return out, nil
}

func (w *claudeCodeWorker) ReloadMCPServers(_ context.Context) error {
	w.fileMu.Lock()
	defer w.fileMu.Unlock()
	mcpPath, err := writeClaudeMCPJSON(w.cfg, w.configDir)
	if err != nil {
		return err
	}
	w.mu.Lock()
	w.mcpPath = mcpPath
	w.mu.Unlock()
	return nil
}

func (w *claudeCodeWorker) InterruptTurn(_ context.Context, turnID string) error {
	w.mu.Lock()
	turn := w.activeTurn
	if turn == nil || (turnID != "" && turn.turnID != turnID) {
		w.mu.Unlock()
		return nil
	}
	turn.interrupted = true
	turn.interruptEmitted = true
	emitID := turn.turnID
	cancel := turn.cancel
	var pid int
	if turn.cmd != nil && turn.cmd.Process != nil {
		pid = turn.cmd.Process.Pid
	}
	w.mu.Unlock()

	turn.closeDone()
	turn.closeStdin()
	if cancel != nil {
		cancel()
	}
	if pid > 0 {
		_ = sandbox.KillProcessGroup(pid, 1000*time.Millisecond)
	}
	if emitID != "" {
		w.emit(protocol.EventTurnInterrupted, emitID, "", map[string]any{"reason": "user_interrupt"})
	}
	return nil
}

func (w *claudeCodeWorker) clearActiveTurn(turn *claudeActiveTurn) {
	w.mu.Lock()
	if w.activeTurn == turn {
		w.activeTurn = nil
	}
	w.mu.Unlock()
}

func (w *claudeCodeWorker) PID() int {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.activeTurn != nil && w.activeTurn.cmd != nil && w.activeTurn.cmd.Process != nil {
		return w.activeTurn.cmd.Process.Pid
	}
	return 0
}

func (w *claudeCodeWorker) Close() error {
	w.mu.Lock()
	w.closed = true
	w.mu.Unlock()
	w.CancelPendingApprovals("", "worker_closed")
	err := w.InterruptTurn(context.Background(), "")
	if w.ownedTempDir && w.configDir != "" {
		_ = os.RemoveAll(w.configDir)
	}
	return err
}

func (w *claudeCodeWorker) emit(evType, turnID, itemID string, payload map[string]any) {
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

func writeClaudeRuntimeFiles(cfg LaunchConfig, configDir, effectivePolicy string) (string, error) {
	if err := os.MkdirAll(configDir, 0o700); err != nil {
		return "", fmt.Errorf("create claude_home: %w", err)
	}
	if err := writeClaudeStateJSON(configDir); err != nil {
		return "", err
	}
	if err := writeClaudeSettingsJSON(configDir, effectivePolicy); err != nil {
		return "", err
	}
	mcpPath, err := writeClaudeMCPJSON(cfg, configDir)
	if err != nil {
		return "", err
	}
	if err := writeDefaultClaudeMD(configDir, effectivePolicy, isClaudeUltraCodeMode(cfg.ExecutionTier, cfg.ReasoningEffort)); err != nil {
		return "", err
	}
	if err := syncClaudeSkillCommands(cfg.SkillsDirs, configDir); err != nil {
		return "", err
	}
	return mcpPath, nil
}

func writeClaudeStateJSON(configDir string) error {
	path := filepath.Join(configDir, ".claude.json")
	state := map[string]any{}
	if raw, err := os.ReadFile(path); err == nil && len(bytes.TrimSpace(raw)) > 0 {
		_ = json.Unmarshal(raw, &state)
	}
	state["hasCompletedOnboarding"] = true
	state["bypassPermissionsModeAccepted"] = true
	data, err := json.MarshalIndent(state, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal .claude.json: %w", err)
	}
	data = append(data, '\n')
	if err := os.WriteFile(path, data, 0o600); err != nil {
		return fmt.Errorf("write .claude.json: %w", err)
	}
	return nil
}

func writeClaudeSettingsJSON(configDir, policy string) error {
	norm := NormalizeApprovalPolicy(policy)
	perms := map[string]any{}
	switch norm {
	case "full_bypass":
		perms["defaultMode"] = "bypassPermissions"
		perms["allow"] = []string{
			"Bash", "Bash(*)", "Read", "Write", "Edit", "MultiEdit", "Glob", "Grep", "LS",
			"WebFetch", "WebSearch", "Task", "Agent", "Skill", "SlashCommand",
			"TodoRead", "TodoWrite", "NotebookRead", "NotebookEdit",
			"BashOutput", "KillShell", "ToolSearch", "ExitPlanMode", "EnterWorktree",
			"mcp__*",
		}
	case "plan":
		perms["defaultMode"] = "plan"
		perms["allow"] = []string{
			"Read", "Glob", "Grep", "LS", "TodoRead",
			"Bash(git status:*)", "Bash(git diff:*)", "Bash(git log:*)",
			"Bash(git show:*)", "Bash(git ls-files:*)", "Bash(git rev-parse:*)",
			"Bash(git --no-optional-locks status:*)", "Bash(git --no-optional-locks diff:*)",
			"mcp__mewhub_web__*",
		}
		perms["deny"] = []string{"Write", "Edit", "MultiEdit", "NotebookEdit"}
	case "sandbox_auto":
		perms["defaultMode"] = "acceptEdits"
		perms["allow"] = []string{
			"Read", "Write", "Edit", "MultiEdit", "Glob", "Grep", "LS",
			"TodoRead", "TodoWrite", "NotebookEdit",
			"Bash(git status:*)", "Bash(git diff:*)", "Bash(git log:*)",
			"Bash(ls:*)", "Bash(cat:*)", "Bash(rg:*)",
			"mcp__mewhub_web__*",
		}
	default:
		perms["allow"] = []string{"Read", "Glob", "Grep", "LS", "TodoRead", "mcp__mewhub_web__*"}
	}
	doc := map[string]any{
		"permissions": perms,
	}
	data, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal settings.json: %w", err)
	}
	data = append(data, '\n')
	if err := os.WriteFile(filepath.Join(configDir, "settings.json"), data, 0o600); err != nil {
		return fmt.Errorf("write settings.json: %w", err)
	}
	return nil
}

func isLoopbackHost(host string) bool {
	h := strings.TrimSpace(host)
	if h == "" {
		return false
	}
	if strings.EqualFold(h, "localhost") {
		return true
	}
	ip := net.ParseIP(h)
	return ip != nil && ip.IsLoopback()
}

func urlEffectivePort(u *url.URL) string {
	if p := u.Port(); p != "" {
		return p
	}
	switch strings.ToLower(u.Scheme) {
	case "https":
		return "443"
	case "http":
		return "80"
	default:
		return ""
	}
}

func isLoopbackMCPURL(rawURL, proxyAddr string) bool {
	u, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil {
		return false
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "http" && scheme != "https" {
		return false
	}
	if !isLoopbackHost(u.Hostname()) {
		return false
	}
	addr := strings.TrimSpace(proxyAddr)
	if addr == "" {
		return true
	}
	if !strings.HasPrefix(addr, "http://") && !strings.HasPrefix(addr, "https://") {
		addr = "http://" + addr
	}
	pu, err := url.Parse(addr)
	if err != nil || !isLoopbackHost(pu.Hostname()) {
		return false
	}
	if pu.Port() != "" {
		return urlEffectivePort(u) == urlEffectivePort(pu)
	}
	return true
}

func buildClaudeMCPServersMap(cfg LaunchConfig) map[string]map[string]any {
	servers := make(map[string]map[string]any)
	token := strings.TrimSpace(cfg.SessionToken)
	for _, mcp := range cfg.MCPServers {
		name := sanitizeTOMLKey(strings.TrimSpace(mcp.ID))
		if name == "" {
			name = sanitizeTOMLKey(strings.TrimSpace(mcp.Name))
		}
		u := strings.TrimSpace(mcp.URL)
		if name == "" || u == "" {
			continue
		}
		entry := map[string]any{
			"type": "http",
			"url":  u,
		}
		if token != "" && isLoopbackMCPURL(u, cfg.ProxyAddr) {
			entry["headers"] = map[string]string{
				"Authorization": "Bearer " + token,
			}
		}
		servers[name] = entry
	}
	if addr := strings.TrimRight(strings.TrimSpace(cfg.ProxyAddr), "/"); addr != "" {
		if _, exists := servers["mewhub_web"]; !exists {
			if !strings.HasPrefix(addr, "http://") && !strings.HasPrefix(addr, "https://") {
				addr = "http://" + addr
			}
			webURL := addr + "/mcp/mewhub_web"
			entry := map[string]any{
				"type": "http",
				"url":  webURL,
			}
			if token != "" && isLoopbackMCPURL(webURL, cfg.ProxyAddr) {
				entry["headers"] = map[string]string{
					"Authorization": "Bearer " + token,
				}
			}
			servers["mewhub_web"] = entry
		}
	}
	return servers
}

func writeClaudeMCPJSON(cfg LaunchConfig, configDir string) (string, error) {
	doc := map[string]any{
		"mcpServers": buildClaudeMCPServersMap(cfg),
	}
	data, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return "", fmt.Errorf("marshal mcp.json: %w", err)
	}
	data = append(data, '\n')
	path := filepath.Join(configDir, "mcp.json")
	if err := os.WriteFile(path, data, 0o600); err != nil {
		return "", fmt.Errorf("write mcp.json: %w", err)
	}
	return path, nil
}

const claudeUltraCodeSection = "\n## UltraCode Multi-Agent Coordination Mode\n\n" +
	"- UltraCode is active for this session. Decompose non-trivial tasks into focused subtasks and delegate to specialized subagents via the `Agent`/`Task` tool:\n" +
	"  - `architect`: analyze codebase structure, constraints, and risks to design minimal implementation plans.\n" +
	"  - `implementer`: apply targeted, idiomatic code changes following repository conventions.\n" +
	"  - `verifier`: review diffs, run builds/tests, and verify edge cases without making unrequested edits.\n" +
	"- Synthesize specialist outputs clearly and verify the final result before responding.\n"

func writeDefaultClaudeMD(configDir, approvalPolicy string, ultraCode bool) error {
	path := filepath.Join(configDir, "CLAUDE.md")
	desired := buildManagedPolicyDoc(mewhubClaudeMDHeader, approvalPolicy)
	if ultraCode {
		desired += claudeUltraCodeSection
	}
	existing, err := os.ReadFile(path)
	if err == nil {
		text := string(existing)
		if !strings.HasPrefix(text, mewhubClaudeMDHeader) || text == desired {
			return nil
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("read CLAUDE.md: %w", err)
	}
	if err := os.WriteFile(path, []byte(desired), 0o600); err != nil {
		return fmt.Errorf("write CLAUDE.md: %w", err)
	}
	return nil
}

func syncClaudeSkillCommands(skillsDirs []string, configDir string) error {
	if len(skillsDirs) == 0 {
		return nil
	}
	cmdDir := filepath.Join(configDir, "commands")
	if err := os.MkdirAll(cmdDir, 0o700); err != nil {
		return fmt.Errorf("create commands dir: %w", err)
	}
	for _, rawDir := range skillsDirs {
		root := strings.TrimSpace(rawDir)
		if root == "" {
			continue
		}
		absRoot, err := filepath.Abs(root)
		if err != nil {
			continue
		}
		realRoot, err := filepath.EvalSymlinks(absRoot)
		if err != nil {
			continue
		}
		info, err := os.Stat(realRoot)
		if err != nil || !info.IsDir() {
			continue
		}
		_ = filepath.WalkDir(realRoot, func(path string, d fs.DirEntry, walkErr error) error {
			if walkErr != nil {
				return nil
			}
			if d.IsDir() {
				if d.Name() == ".git" || d.Name() == "node_modules" {
					return fs.SkipDir
				}
				return nil
			}
			if d.Type()&os.ModeSymlink != 0 {
				return nil
			}
			name := d.Name()
			if !strings.EqualFold(filepath.Ext(name), ".md") {
				return nil
			}
			var destName string
			if strings.EqualFold(name, "SKILL.md") {
				parent := filepath.Base(filepath.Dir(path))
				if parent == "" || parent == "." || parent == string(filepath.Separator) || parent == filepath.Base(realRoot) {
					return nil
				}
				destName = sanitizeSkillFileName(parent) + ".md"
			} else {
				base := strings.TrimSuffix(name, filepath.Ext(name))
				destName = sanitizeSkillFileName(base) + ".md"
			}
			if destName == ".md" || strings.ContainsAny(destName, `/\`) {
				return nil
			}
			fi, err := d.Info()
			if err != nil || fi.Size() > claudeMaxSkillBytes {
				return nil
			}
			content, err := os.ReadFile(path)
			if err != nil {
				return nil
			}
			dest := filepath.Join(cmdDir, destName)
			_ = os.WriteFile(dest, content, 0o600)
			return nil
		})
	}
	return nil
}

func sanitizeSkillFileName(raw string) string {
	var b strings.Builder
	for _, r := range strings.TrimSpace(raw) {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' {
			b.WriteRune(r)
		}
	}
	return b.String()
}

func buildClaudeUserContent(prompt string, images []string) []map[string]any {
	blocks := make([]map[string]any, 0, len(images)+1)
	for _, img := range images {
		if blk := buildClaudeImageBlock(img); blk != nil {
			blocks = append(blocks, blk)
		}
	}
	blocks = append(blocks, map[string]any{
		"type": "text",
		"text": prompt,
	})
	return blocks
}

func buildClaudeImageBlock(raw string) map[string]any {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil
	}
	if strings.HasPrefix(s, "data:") {
		comma := strings.IndexByte(s, ',')
		if comma <= 5 {
			return nil
		}
		meta := s[5:comma]
		if !strings.Contains(meta, ";base64") {
			return nil
		}
		mediaType := strings.TrimSpace(strings.TrimSuffix(meta, ";base64"))
		if mediaType == "" {
			mediaType = "image/png"
		}
		data := strings.TrimSpace(s[comma+1:])
		if data == "" {
			return nil
		}
		return map[string]any{
			"type": "image",
			"source": map[string]any{
				"type":       "base64",
				"media_type": mediaType,
				"data":       data,
			},
		}
	}
	if !strings.ContainsAny(s, "\r\n") {
		if info, err := os.Stat(s); err == nil && !info.IsDir() && info.Size() <= 20*1024*1024 {
			if data, err := os.ReadFile(s); err == nil {
				mediaType := http.DetectContentType(data)
				if !strings.HasPrefix(mediaType, "image/") {
					mediaType = "image/png"
				}
				return map[string]any{
					"type": "image",
					"source": map[string]any{
						"type":       "base64",
						"media_type": mediaType,
						"data":       base64.StdEncoding.EncodeToString(data),
					},
				}
			}
		}
	}
	mediaType := "image/png"
	switch {
	case strings.HasPrefix(s, "/9j/"):
		mediaType = "image/jpeg"
	case strings.HasPrefix(s, "R0lGOD"):
		mediaType = "image/gif"
	case strings.HasPrefix(s, "UklGR"):
		mediaType = "image/webp"
	}
	return map[string]any{
		"type": "image",
		"source": map[string]any{
			"type":       "base64",
			"media_type": mediaType,
			"data":       s,
		},
	}
}

func diffHeaderPath(fp string) string {
	return strings.TrimLeft(filepath.ToSlash(fp), "/")
}

func buildClaudeDiffFileEntry(toolName string, input map[string]any, workspacePath string) map[string]any {
	fp := firstString(input, "file_path", "path", "notebook_path")
	if fp == "" {
		return nil
	}
	hdrPath := diffHeaderPath(fp)
	var (
		diff      strings.Builder
		additions int
		deletions int
		status    = "M"
	)
	switch toolName {
	case "Edit":
		oldStr, _ := input["old_string"].(string)
		newStr, _ := input["new_string"].(string)
		hunk, add, del := formatSimpleHunk(oldStr, newStr)
		if hunk == "" {
			return nil
		}
		fmt.Fprintf(&diff, "--- a/%s\n+++ b/%s\n%s", hdrPath, hdrPath, hunk)
		additions, deletions = add, del
	case "MultiEdit":
		edits, _ := input["edits"].([]any)
		if len(edits) == 0 {
			return nil
		}
		fmt.Fprintf(&diff, "--- a/%s\n+++ b/%s\n", hdrPath, hdrPath)
		for _, e := range edits {
			em, ok := e.(map[string]any)
			if !ok {
				continue
			}
			oldStr, _ := em["old_string"].(string)
			newStr, _ := em["new_string"].(string)
			hunk, add, del := formatSimpleHunk(oldStr, newStr)
			diff.WriteString(hunk)
			additions += add
			deletions += del
		}
		if additions == 0 && deletions == 0 {
			return nil
		}
	case "Write":
		content, _ := input["content"].(string)
		status = "A"
		statPath := fp
		if !filepath.IsAbs(statPath) && strings.TrimSpace(workspacePath) != "" {
			statPath = filepath.Join(workspacePath, statPath)
		}
		if _, err := os.Stat(statPath); err == nil {
			status = "M"
		}
		hunk, add, _ := formatSimpleHunk("", content)
		if hunk == "" {
			return nil
		}
		fmt.Fprintf(&diff, "--- /dev/null\n+++ b/%s\n%s", hdrPath, hunk)
		additions = add
	case "NotebookEdit":
		newSrc, _ := input["new_source"].(string)
		hunk, add, _ := formatSimpleHunk("", newSrc)
		if hunk == "" {
			return nil
		}
		fmt.Fprintf(&diff, "--- a/%s\n+++ b/%s\n%s", hdrPath, hdrPath, hunk)
		additions = add
	default:
		return nil
	}
	rawDiff := diff.String()
	return map[string]any{
		"path":      fp,
		"status":    status,
		"additions": additions,
		"deletions": deletions,
		"raw_diff":  rawDiff,
		"diff":      rawDiff,
	}
}

func formatSimpleHunk(oldStr, newStr string) (hunk string, additions, deletions int) {
	var oldLines, newLines []string
	if oldStr != "" {
		oldLines = strings.Split(strings.TrimSuffix(oldStr, "\n"), "\n")
	}
	if newStr != "" {
		newLines = strings.Split(strings.TrimSuffix(newStr, "\n"), "\n")
	}
	if len(oldLines) == 0 && len(newLines) == 0 {
		return "", 0, 0
	}
	var b strings.Builder
	fmt.Fprintf(&b, "@@ -%d,%d +%d,%d @@\n", boolToInt(len(oldLines) > 0), len(oldLines), boolToInt(len(newLines) > 0), len(newLines))
	for _, l := range oldLines {
		b.WriteByte('-')
		b.WriteString(l)
		b.WriteByte('\n')
		deletions++
	}
	for _, l := range newLines {
		b.WriteByte('+')
		b.WriteString(l)
		b.WriteByte('\n')
		additions++
	}
	return b.String(), additions, deletions
}

func boolToInt(v bool) int {
	if v {
		return 1
	}
	return 0
}

func normalizeClaudeTodoSteps(rawTodos []any) []map[string]any {
	steps := make([]map[string]any, 0, len(rawTodos))
	for i, el := range rawTodos {
		m, ok := el.(map[string]any)
		if !ok {
			continue
		}
		title := strings.TrimSpace(firstString(m, "title", "content", "step", "activeForm"))
		if title == "" {
			continue
		}
		id := strings.TrimSpace(firstString(m, "id"))
		if id == "" {
			id = strconv.Itoa(i + 1)
		}
		status := strings.ToLower(strings.TrimSpace(firstString(m, "status")))
		switch status {
		case "completed", "done":
			status = "completed"
		case "in_progress", "inprogress", "running", "active":
			status = "in_progress"
		case "failed", "error":
			status = "failed"
		default:
			status = "pending"
		}
		step := map[string]any{
			"id":     id,
			"title":  title,
			"status": status,
		}
		if detail := strings.TrimSpace(firstString(m, "detail", "activeForm")); detail != "" && detail != title {
			step["detail"] = detail
		}
		steps = append(steps, step)
	}
	return steps
}

var (
	reClaudeToolsBeforeSummary = regexp.MustCompile(`(?s)<tools-used-before-summary>.*?</tools-used-before-summary>`)
	reClaudeUsageBlock         = regexp.MustCompile(`(?s)<usage>.*?</usage>`)
	reClaudeAgentIDLine        = regexp.MustCompile(`(?m)^agentId:\s*\S+.*$`)
)

func cleanClaudeAgentOutputPreview(raw string) string {
	s := strings.ReplaceAll(raw, "\r\n", "\n")
	s = reClaudeToolsBeforeSummary.ReplaceAllString(s, "")
	s = reClaudeUsageBlock.ReplaceAllString(s, "")
	s = reClaudeAgentIDLine.ReplaceAllString(s, "")
	strippedFrame := false
	if strings.Contains(s, "[Subagent hand-back]") {
		if idx := strings.Index(s, "The report follows:"); idx >= 0 {
			s = s[idx+len("The report follows:"):]
			s = strings.TrimPrefix(s, "\n")
			strippedFrame = true
		}
	}
	if strippedFrame {
		lines := strings.Split(s, "\n")
		for i, line := range lines {
			lines[i] = strings.TrimPrefix(line, "  ")
		}
		s = strings.Join(lines, "\n")
	}
	return strings.TrimSpace(s)
}

func normalizeClaudeQuestions(v any) []map[string]any {
	list, ok := v.([]any)
	if !ok || len(list) == 0 {
		return nil
	}
	out := make([]map[string]any, 0, len(list))
	for i, el := range list {
		m, ok := el.(map[string]any)
		if !ok {
			continue
		}
		cp := make(map[string]any, len(m)+4)
		for k, val := range m {
			cp[k] = val
		}
		if firstString(cp, "id") == "" {
			if q := firstString(cp, "question", "header"); q != "" {
				cp["id"] = q
			} else {
				cp["id"] = fmt.Sprintf("q_%d", i+1)
			}
		}
		if _, exists := cp["isOther"]; !exists {
			if iso, hasSnake := cp["is_other"]; hasSnake {
				cp["isOther"] = iso
			} else {
				cp["isOther"] = true
			}
		}
		if ms, ok := cp["multiSelect"]; ok {
			if _, hasSnake := cp["multi_select"]; !hasSnake {
				cp["multi_select"] = ms
			}
		} else if ms, ok := cp["multi_select"]; ok {
			cp["multiSelect"] = ms
		}
		out = append(out, cp)
	}
	return out
}

func extractClaudeToolResultText(v any) string {
	switch val := v.(type) {
	case string:
		return val
	case []any:
		var parts []string
		for _, el := range val {
			if m, ok := el.(map[string]any); ok {
				if txt := firstString(m, "text"); txt != "" {
					parts = append(parts, txt)
				}
			} else if s, ok := el.(string); ok && s != "" {
				parts = append(parts, s)
			}
		}
		return strings.Join(parts, "\n")
	case map[string]any:
		return firstString(val, "text", "content", "output")
	default:
		return ""
	}
}

func compactJSONPreview(v any, maxRunes int) string {
	if v == nil {
		return ""
	}
	raw, err := json.Marshal(v)
	if err != nil {
		return ""
	}
	s, _ := truncateRunes(string(raw), maxRunes)
	return s
}

func truncateRunes(s string, max int) (string, bool) {
	if max <= 0 {
		return "", s != ""
	}
	runes := []rune(s)
	if len(runes) <= max {
		return s, false
	}
	return string(runes[:max]) + "…", true
}

func tailText(s string, maxBytes int) string {
	if len(s) <= maxBytes {
		return s
	}
	return "…" + s[len(s)-maxBytes:]
}

func containsString(list []string, target string) bool {
	for _, s := range list {
		if s == target {
			return true
		}
	}
	return false
}

func intFromAny(v any) int {
	switch n := v.(type) {
	case int:
		return n
	case int64:
		return int(n)
	case float64:
		return int(n)
	case json.Number:
		i, _ := n.Int64()
		return int(i)
	case string:
		i, _ := strconv.Atoi(strings.TrimSpace(n))
		return i
	default:
		return 0
	}
}

func int64FromMap(m map[string]any, key string) int64 {
	if m == nil {
		return 0
	}
	switch n := m[key].(type) {
	case int:
		return int64(n)
	case int64:
		return n
	case float64:
		return int64(n)
	case json.Number:
		i, _ := n.Int64()
		return i
	case string:
		i, _ := strconv.ParseInt(strings.TrimSpace(n), 10, 64)
		return i
	default:
		return 0
	}
}

func float64FromMap(m map[string]any, key string) float64 {
	if m == nil {
		return 0
	}
	switch n := m[key].(type) {
	case float64:
		return n
	case float32:
		return float64(n)
	case int:
		return float64(n)
	case int64:
		return float64(n)
	case json.Number:
		f, _ := n.Float64()
		return f
	case string:
		f, _ := strconv.ParseFloat(strings.TrimSpace(n), 64)
		return f
	default:
		return 0
	}
}
