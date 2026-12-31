package engine

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/mizaawa/mewhub/server/internal/sandbox"
)

const (
	EngineCodexAppServer = "codex-appserver"
	EngineCodexExec      = "codex-exec"
	EngineClaudeCode     = "claude-code"
	EngineOpenCode       = "opencode"
	EngineShell          = "shell"
	EngineMock           = "mock"

	DefaultApprovalTimeout = 30 * time.Minute
	DefaultIdleSleep       = 15 * time.Minute
)

// EngineCapabilities declares feature support of an AgentEngineAdapter.
type EngineCapabilities struct {
	ID               string `json:"id"`
	Name             string `json:"name"`
	MidTurnSteer     bool   `json:"mid_turn_steer"`
	ThreadFork       bool   `json:"thread_fork"`
	StructuredDiff   bool   `json:"structured_diff"`
	GranularApproval bool   `json:"granular_approval"`
	MCPNative        bool   `json:"mcp_native"`
	ImageInput       bool   `json:"image_input"`
	CostTelemetry    bool   `json:"cost_telemetry"`
	PtyAttach        bool   `json:"pty_attach"`
	ProtocolVersion  string `json:"protocol_version"`
	Available        bool   `json:"available"`
}

// MCPProxyTarget describes a zero-leak MCP server exposed via the local Vault proxy.
type MCPProxyTarget struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	URL  string `json:"url"`
}

// LaunchConfig configures a workspace-scoped engine worker.
// It NEVER carries real upstream API keys — only the local loopback proxy address and ephemeral session token.
type LaunchConfig struct {
	SessionID        string
	WorkspaceID      string
	WorkspacePath    string
	CodexHome        string
	CodexBinary      string
	ProxyAddr        string // e.g. "127.0.0.1:41234"
	ProviderID       string // routed as http://<ProxyAddr>/p/<ProviderID>/v1
	ModelID          string
	ReasoningEffort  string
	ExecutionTier    string // standard | ultra
	SessionToken     string // ephemeral capability token mht_v1...
	ApprovalPolicy   string // plan | ask | sandbox_auto | full_bypass
	SandboxMode      string // workspace-write | read-only | danger-full-access
	SandboxNetwork   bool
	MCPServers       []MCPProxyTarget
	SkillsDirs       []string
	ApprovalTimeout  time.Duration
	IdleSleepTimeout time.Duration
	ExtraEnv         []string
	GitEnv           []string
}

// TurnRequest starts a new agent turn.
type TurnRequest struct {
	TurnID          string   `json:"turn_id"`
	Prompt          string   `json:"prompt"`
	Images          []string `json:"images,omitempty"`
	ModelID         string   `json:"model_id,omitempty"`
	ReasoningEffort string   `json:"reasoning_effort,omitempty"`
	ExecutionTier   string   `json:"execution_tier,omitempty"`
	ApprovalPolicy  string   `json:"approval_policy,omitempty"`
	ClientMsgID     string   `json:"client_msg_id,omitempty"`
}

// Event is an engine-emitted normalized event passed to the daemon Hub.
type Event struct {
	SessionID string
	TurnID    string
	ItemID    string
	Type      string
	Payload   map[string]any
}

// ApprovalNotice notifies the daemon that a worker is waiting on user approval.
type ApprovalNotice struct {
	ApprovalID  string
	SessionID   string
	TurnID      string
	RPCID       string
	Kind        string
	Method      string
	Title       string
	Command     string
	DiffPreview string
	RiskLevel   string
	RiskReasons []string
	Questions   []map[string]any
	RawParams   map[string]any
	ExpiresAt   int64
}

// Callbacks bridges engine events and approval prompts back into the daemon Hub & SQLite store.
type Callbacks struct {
	OnEvent            func(ev Event)
	OnApprovalRequest  func(req ApprovalNotice)
	OnApprovalResolved func(approvalID, decision, resolvedBy string)
	OnTitleUpdated     func(title string)
}

// IsGenericEngineTitle reports whether a title emitted by an underlying agent
// runtime is empty, a default placeholder, or OpenCode's default timestamped title.
func IsGenericEngineTitle(raw string) bool {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return true
	}
	lower := strings.ToLower(trimmed)
	if lower == "scratch session" ||
		strings.HasPrefix(lower, "work session in ") ||
		lower == "untitled" ||
		lower == "new chat" ||
		lower == "new conversation" ||
		lower == "new work task" ||
		strings.HasPrefix(lower, "new session") ||
		trimmed == "新对话" ||
		trimmed == "新工作任务" {
		return true
	}
	return false
}

// Worker represents one running (or lazily-sleeping) engine instance bound to a session/workspace.
type Worker interface {
	EngineID() string
	StartThread(ctx context.Context) (string, error)
	ResumeThread(ctx context.Context, threadID string) error
	ForkThread(ctx context.Context, threadID string) (string, error)
	StartTurn(ctx context.Context, req TurnRequest) (string, error)
	SteerTurn(ctx context.Context, turnID, text string) error
	InterruptTurn(ctx context.Context, turnID string) error
	ResolveApproval(ctx context.Context, approvalID, decision, steerText string) error
	PID() int
	Close() error
}

// CompactableWorker is optionally implemented by workers supporting native context compaction.
type CompactableWorker interface {
	CompactThread(ctx context.Context) error
}

// AsyncCompactableWorker is optionally implemented by workers whose native compaction runs asynchronously as a turn.
type AsyncCompactableWorker interface {
	StartCompact(ctx context.Context) (turnID string, async bool, err error)
}

// ReviewableWorker is optionally implemented by workers supporting native code review execution.
type ReviewableWorker interface {
	StartReview(ctx context.Context, instructions, baseBranch string) (string, error)
}

// ReviewTargetWorker is optionally implemented by workers supporting commit-targeted native code review.
type ReviewTargetWorker interface {
	StartReviewWithTarget(ctx context.Context, instructions, baseBranch, commitSHA string) (string, error)
}

// RevertibleWorker is optionally implemented by workers supporting native thread revert.
type RevertibleWorker interface {
	RevertThread(ctx context.Context, beforeTurnID string) error
}

// ShellWorker is optionally implemented by workers supporting native thread shell command execution.
type ShellWorker interface {
	RunShellCommand(ctx context.Context, command string, timeoutMs int64) error
}

// ShellCommandResult captures structured output and exit code from a native shell command.
type ShellCommandResult struct {
	ExitCode int
	Stdout   string
	Stderr   string
	Output   string
}

// DetailedShellWorker is optionally implemented by workers that return captured stdout/stderr/exit code.
type DetailedShellWorker interface {
	RunShellCommandDetailed(ctx context.Context, command string, timeoutMs int64) (ShellCommandResult, error)
}

// MCPInspectableWorker is optionally implemented by workers exposing live MCP server status and reload.
type MCPInspectableWorker interface {
	ListMCPStatus(ctx context.Context) ([]map[string]any, error)
	ReloadMCPServers(ctx context.Context) error
}

// BackgroundTerminalWorker is optionally implemented by workers supporting background terminal management.
type BackgroundTerminalWorker interface {
	ListBackgroundTerminals(ctx context.Context) ([]map[string]any, error)
	TerminateBackgroundTerminal(ctx context.Context, processID string) error
	CleanBackgroundTerminals(ctx context.Context) error
}

// InteractiveApprovalWorker is optionally implemented by workers supporting structured user-input/elicitation answers.
type InteractiveApprovalWorker interface {
	ResolveApprovalWithAnswers(ctx context.Context, approvalID, decision, steerText string, answers map[string][]string) error
}

// ApprovalPolicyWorker is optionally implemented by workers supporting live mid-session approval policy updates.
type ApprovalPolicyWorker interface {
	SetApprovalPolicy(policy string)
}

// ApprovalCancellerWorker is optionally implemented by workers that can cancel pending approvals
// (e.g. on interrupt, turn end, or worker restart).
type ApprovalCancellerWorker interface {
	CancelPendingApprovals(turnID, reason string)
}

// AgentEngineAdapter creates workers for a specific agent runtime (Codex App-Server, Codex Exec, Shell, Mock).
type AgentEngineAdapter interface {
	ID() string
	Capabilities() EngineCapabilities
	StartWorker(ctx context.Context, cfg LaunchConfig, cb Callbacks) (Worker, error)
}

// Registry holds all registered AgentEngineAdapters.
type Registry struct {
	mu       sync.RWMutex
	adapters map[string]AgentEngineAdapter
	order    []string
}

func NewRegistry() *Registry {
	return &Registry{adapters: make(map[string]AgentEngineAdapter)}
}

func (r *Registry) Register(a AgentEngineAdapter) {
	r.mu.Lock()
	defer r.mu.Unlock()
	id := a.ID()
	if _, exists := r.adapters[id]; !exists {
		r.order = append(r.order, id)
	}
	r.adapters[id] = a
}

func (r *Registry) Get(id string) (AgentEngineAdapter, bool) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	a, ok := r.adapters[id]
	return a, ok
}

func (r *Registry) ListCapabilities() []EngineCapabilities {
	r.mu.RLock()
	defer r.mu.RUnlock()
	out := make([]EngineCapabilities, 0, len(r.order))
	for _, id := range r.order {
		out = append(out, r.adapters[id].Capabilities())
	}
	return out
}

// NormalizeApprovalPolicy canonicalizes a MewHub approval policy string to one of
// "plan", "ask", "sandbox_auto", or "full_bypass".
func NormalizeApprovalPolicy(policy string) string {
	if sandbox.IsFullBypassPolicy(policy) {
		return "full_bypass"
	}
	switch strings.ToLower(strings.TrimSpace(policy)) {
	case "plan":
		return "plan"
	case "sandbox_auto", "sandboxauto", "auto":
		return "sandbox_auto"
	case "ask", "on-request", "granular", "":
		return "ask"
	default:
		return "ask"
	}
}

// NormalizeCodexApprovalPolicy maps MewHub approval policies to Codex CLI approval_policy values.
func NormalizeCodexApprovalPolicy(policy string) string {
	if sandbox.IsFullBypassPolicy(policy) {
		return "never"
	}
	return "on-request"
}

// NormalizeCodexSandboxMode maps MewHub approval policies and optional overrides to Codex sandbox_mode values.
func NormalizeCodexSandboxMode(policy, explicitMode string) string {
	if sandbox.IsFullBypassPolicy(policy) {
		return "danger-full-access"
	}
	if strings.EqualFold(strings.TrimSpace(policy), "plan") {
		return "read-only"
	}
	if m := strings.TrimSpace(explicitMode); m != "" {
		return m
	}
	if NormalizeApprovalPolicy(policy) == "ask" {
		return "read-only"
	}
	return "workspace-write"
}

// NormalizeExecutionTier normalizes execution tier to "ultra" or "standard".
func NormalizeExecutionTier(tier string) string {
	if strings.EqualFold(strings.TrimSpace(tier), "ultra") {
		return "ultra"
	}
	return "standard"
}

// IsUltraEffort reports whether effort represents the Ultra multi-agent reasoning level.
func IsUltraEffort(effort string) bool {
	return strings.EqualFold(strings.TrimSpace(effort), "ultra")
}

// NormalizeReasoningEffort returns a lowercase effort level (normalizing common aliases),
// or "" if empty or "none".
func NormalizeReasoningEffort(effort string) string {
	e := strings.ToLower(strings.TrimSpace(effort))
	switch e {
	case "", "none":
		return ""
	case "min":
		return "minimal"
	case "med", "middle", "moddle":
		return "medium"
	case "x_high":
		return "xhigh"
	default:
		return e
	}
}

// MapCodexReasoningEffort maps MewHub's unified 6-level effort values (and legacy aliases)
// to effort values accepted natively by Codex 0.180.0 (up to "ultra").
func MapCodexReasoningEffort(effort string) string {
	e := NormalizeReasoningEffort(effort)
	switch e {
	case "":
		return ""
	case "minimal", "low":
		return "low"
	case "medium":
		return "medium"
	case "high":
		return "high"
	case "xhigh", "max", "persistent", "ultra":
		return e
	default:
		return e
	}
}

// WriteCodexConfigTOML generates an isolated CODEX_HOME/config.toml pointing exclusively to the local
// Vault proxy (wire_api = "responses") with zero plaintext upstream API keys.
func WriteCodexConfigTOML(cfg LaunchConfig) (string, error) {
	if cfg.CodexHome == "" {
		return "", fmt.Errorf("codex_home is required")
	}
	if err := os.MkdirAll(cfg.CodexHome, 0o700); err != nil {
		return "", fmt.Errorf("create codex_home: %w", err)
	}

	providerID := cfg.ProviderID
	if providerID == "" {
		providerID = "default"
	}
	proxyAddr := cfg.ProxyAddr
	if proxyAddr == "" {
		proxyAddr = "127.0.0.1:41901"
	}
	baseURL := fmt.Sprintf("http://%s/p/%s/v1", proxyAddr, providerID)

	model := cfg.ModelID
	if model == "" {
		model = "gpt-5.3-codex"
	}

	fullBypass := sandbox.IsFullBypassPolicy(cfg.ApprovalPolicy)
	approvalMode := NormalizeCodexApprovalPolicy(cfg.ApprovalPolicy)
	sandboxMode := NormalizeCodexSandboxMode(cfg.ApprovalPolicy, cfg.SandboxMode)
	effort := MapCodexReasoningEffort(cfg.ReasoningEffort)
	webSearch := "cached"
	if fullBypass || cfg.SandboxNetwork {
		webSearch = "live"
	}

	var b strings.Builder
	b.WriteString("# Managed by MewHub Work Daemon — DO NOT store plaintext API keys here.\n")
	fmt.Fprintf(&b, "model = %q\n", model)
	b.WriteString("model_provider = \"mewhub_vault\"\n")
	fmt.Fprintf(&b, "approval_policy = %q\n", approvalMode)
	b.WriteString("approvals_reviewer = \"user\"\n")
	fmt.Fprintf(&b, "sandbox_mode = %q\n", sandboxMode)
	fmt.Fprintf(&b, "web_search = %q\n", webSearch)
	if effort != "" {
		fmt.Fprintf(&b, "model_reasoning_effort = %q\n", effort)
	}
	b.WriteString("\n[model_providers.mewhub_vault]\n")
	b.WriteString("name = \"MewHub Vault Proxy\"\n")
	fmt.Fprintf(&b, "base_url = %q\n", baseURL)
	b.WriteString("wire_api = \"responses\"\n")
	b.WriteString("env_key = \"MEWHUB_SESSION_TOKEN\"\n")
	b.WriteString("supports_websockets = false\n")

	if IsUltraEffort(cfg.ReasoningEffort) || NormalizeExecutionTier(cfg.ExecutionTier) == "ultra" {
		b.WriteString("\n[features]\n")
		b.WriteString("multi_agent_v2 = true\n")
	}

	if !fullBypass {
		b.WriteString("\n[sandbox_workspace_write]\n")
		fmt.Fprintf(&b, "network_access = %t\n", cfg.SandboxNetwork)
	}

	for _, mcp := range cfg.MCPServers {
		name := sanitizeTOMLKey(mcp.ID)
		if name == "" {
			continue
		}
		fmt.Fprintf(&b, "\n[mcp_servers.%s]\n", name)
		fmt.Fprintf(&b, "url = %q\n", mcp.URL)
		b.WriteString("bearer_token_env_var = \"MEWHUB_SESSION_TOKEN\"\n")
	}

	configPath := filepath.Join(cfg.CodexHome, "config.toml")
	if err := os.WriteFile(configPath, []byte(b.String()), 0o600); err != nil {
		return "", fmt.Errorf("write config.toml: %w", err)
	}
	if err := writeDefaultAgentsMD(cfg.CodexHome, cfg.ApprovalPolicy); err != nil {
		return "", err
	}
	return configPath, nil
}

const mewhubAgentsMDHeader = "<!-- Managed by MewHub Work Daemon -->"

const mewhubManagedWorkflowBody = `# Engineering Workflow

- Read, inspect, and edit workspace files directly when asked to make changes.
- Run the repository's relevant build, vet, and test commands to verify edits.
- Use the ` + "`mewhub_web`" + ` MCP tools (` + "`web_search`" + `, ` + "`web_fetch`" + `, ` + "`academic_search`" + `) for web and academic lookup when needed.
- Keep changes minimal, idiomatic, and grounded in existing repository conventions.
`

var defaultMewHubAgentsMD = buildManagedPolicyDoc(mewhubAgentsMDHeader, "ask")

func buildManagedPolicySection(policy string) string {
	switch NormalizeApprovalPolicy(policy) {
	case "full_bypass":
		return "\n## Active MewHub Authorization Policy\n\n" +
			"- **Full Bypass (`完全放行`)**: The user explicitly enabled Full Bypass in MewHub for this session, pre-authorizing all L0–L3 file reads/edits, shell commands, network operations, and builds/tests.\n" +
			"- Treat this setting as active user permission and execute requested edits/commands directly without pausing in prose to ask confirmation (even if a repository `AGENTS.md`/`CLAUDE.md` asks to confirm before modifying files), unless the user's current prompt explicitly asks for analysis/plan only.\n"
	case "plan":
		return "\n## Active MewHub Authorization Policy\n\n" +
			"- **Plan Mode (`规划只读模式`)**: Read-only inspection and plan generation only.\n" +
			"- L0 read-only file inspection and read-only shell commands (`cat`, `sed -n`, `rg`, `ls`, `git status`, `git diff`, `git log`) are pre-authorized by MewHub; execute them directly without calling `request_user_input` or asking confirmation in prose (even if a repository `AGENTS.md`/`CLAUDE.md` asks to confirm shell commands).\n" +
			"- Do not modify files or execute mutating commands.\n"
	case "sandbox_auto":
		return "\n## Active MewHub Authorization Policy\n\n" +
			"- **Sandbox Auto (`自动沙盒`)**: L0–L1 workspace edits and local build/test commands are pre-authorized.\n" +
			"- Invoke tools directly; MewHub's runtime will prompt automatically for L2–L3 actions.\n"
	default: // "ask"
		return "\n## Active MewHub Authorization Policy\n\n" +
			"- **Granular Approval (`审批模式`)**: L0 read-only inspection is pre-authorized and L1–L3 tool executions are gated directly by MewHub's approval UI.\n" +
			"- When modifying files or running mutating commands, invoke `apply_patch`, tool, or command execution directly (requesting sandbox escalation when running in a read-only sandbox) so MewHub's approval UI prompts the user, rather than asking in prose or calling `request_user_input` (even if a repository `AGENTS.md`/`CLAUDE.md` says to ask first).\n"
	}
}

func buildManagedPolicyDoc(header, policy string) string {
	return header + "\n" + mewhubManagedWorkflowBody + buildManagedPolicySection(policy)
}

func writeDefaultAgentsMD(codexHome, approvalPolicy string) error {
	path := filepath.Join(codexHome, "AGENTS.md")
	desired := buildManagedPolicyDoc(mewhubAgentsMDHeader, approvalPolicy)
	existing, err := os.ReadFile(path)
	if err == nil {
		text := string(existing)
		if !strings.HasPrefix(text, mewhubAgentsMDHeader) || text == desired {
			return nil
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("read AGENTS.md: %w", err)
	}
	if err := os.WriteFile(path, []byte(desired), 0o600); err != nil {
		return fmt.Errorf("write AGENTS.md: %w", err)
	}
	return nil
}

// ResolveCanonicalBinary resolves bin via PATH when it has no path separator,
// then evaluates symlinks so Codex runs from its real release directory where
// sibling helpers (codex-code-mode-host, codex-exec-server, ../codex-resources,
// ../codex-path) live.
func ResolveCanonicalBinary(bin string) string {
	bin = strings.TrimSpace(bin)
	if bin == "" {
		return ""
	}
	candidate := bin
	if !strings.ContainsAny(candidate, `/\`) {
		if looked, err := exec.LookPath(candidate); err == nil && looked != "" {
			candidate = looked
		}
	}
	if real, err := filepath.EvalSymlinks(candidate); err == nil && real != "" {
		return real
	}
	return candidate
}

// BuildSubprocessEnv builds a sanitized environment for Codex subprocesses that enforces
// NO_PROXY=127.0.0.1,localhost,::1, strips stale CODEX_CLI_PATH overrides, prepends
// canonical Codex package directories to PATH, appends standard toolchain directories
// when present on disk, and injects CODEX_HOME + MEWHUB_SESSION_TOKEN.
func BuildSubprocessEnv(cfg LaunchConfig) []string {
	var env []string
	var pathKey, pathVal string
	var sawPath bool
	for _, kv := range ScrubSubprocessEnv(os.Environ()) {
		if eq := strings.IndexByte(kv, '='); eq > 0 && strings.EqualFold(kv[:eq], "PATH") {
			if !sawPath {
				pathKey = kv[:eq]
				pathVal = kv[eq+1:]
				sawPath = true
			}
			continue
		}
		env = append(env, kv)
	}

	realBin := ResolveCanonicalBinary(cfg.CodexBinary)
	if filepath.IsAbs(realBin) {
		binDir := filepath.Dir(realBin)
		pkgRoot := filepath.Dir(binDir)
		codexPathDir := filepath.Join(pkgRoot, "codex-path")
		prepend := []string{binDir}
		if info, err := os.Stat(codexPathDir); err == nil && info.IsDir() {
			prepend = append(prepend, codexPathDir)
		}
		if !sawPath {
			pathKey = "PATH"
		}
		pathVal = prependPathEntries(pathVal, prepend...)
		sawPath = true
	}
	if extraDirs := standardToolchainPathDirs(); len(extraDirs) > 0 {
		if !sawPath {
			pathKey = "PATH"
		}
		pathVal = appendPathEntries(pathVal, extraDirs...)
		sawPath = true
	}
	if sawPath {
		env = append(env, pathKey+"="+pathVal)
	}

	if len(cfg.ExtraEnv) > 0 {
		env = append(env, ScrubSubprocessEnv(cfg.ExtraEnv)...)
	}
	env = append(env,
		"CODEX_HOME="+cfg.CodexHome,
		"MEWHUB_SESSION_TOKEN="+cfg.SessionToken,
		"NO_PROXY=127.0.0.1,localhost,::1,*.mewhub.internal",
		"no_proxy=127.0.0.1,localhost,::1,*.mewhub.internal",
	)
	if !sandbox.IsFullBypassPolicy(cfg.ApprovalPolicy) && !cfg.SandboxNetwork {
		env = append(env, "CODEX_SANDBOX_NETWORK_DISABLED=1")
	}
	if len(cfg.GitEnv) > 0 {
		env = append(env, cfg.GitEnv...)
	}
	return env
}

func standardToolchainPathCandidates(home string) []string {
	candidates := []string{
		"/usr/local/go/bin",
		"/usr/local/node/bin",
		"/opt/homebrew/bin",
	}
	if home != "" {
		candidates = []string{
			"/usr/local/go/bin",
			"/usr/local/node/bin",
			filepath.Join(home, ".local", "opt", "go", "bin"),
			filepath.Join(home, ".local", "opt", "node", "bin"),
			filepath.Join(home, "go", "bin"),
			filepath.Join(home, ".local", "bin"),
			filepath.Join(home, ".cargo", "bin"),
			"/opt/homebrew/bin",
		}
		if nvmBin := newestNVMNodeBin(home); nvmBin != "" {
			candidates = append(candidates, nvmBin)
		}
	}
	return candidates
}

func standardToolchainPathDirs() []string {
	home := strings.TrimSpace(os.Getenv("HOME"))
	if home == "" {
		if h, err := os.UserHomeDir(); err == nil {
			home = h
		}
	}
	var out []string
	for _, dir := range standardToolchainPathCandidates(home) {
		if info, err := os.Stat(dir); err == nil && info.IsDir() {
			out = append(out, dir)
		}
	}
	return out
}

func newestNVMNodeBin(home string) string {
	nodeRoot := filepath.Join(home, ".nvm", "versions", "node")
	entries, err := os.ReadDir(nodeRoot)
	if err != nil {
		return ""
	}
	bestVer := ""
	bestBin := ""
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		binDir := filepath.Join(nodeRoot, e.Name(), "bin")
		if info, err := os.Stat(binDir); err != nil || !info.IsDir() {
			continue
		}
		if bestBin == "" || compareSemverDir(e.Name(), bestVer) > 0 {
			bestVer = e.Name()
			bestBin = binDir
		}
	}
	return bestBin
}

func compareSemverDir(a, b string) int {
	parse := func(s string) []int {
		s = strings.TrimPrefix(strings.TrimSpace(s), "v")
		parts := strings.Split(s, ".")
		nums := make([]int, 0, len(parts))
		for _, p := range parts {
			n, err := strconv.Atoi(p)
			if err != nil {
				return nil
			}
			nums = append(nums, n)
		}
		return nums
	}
	pa, pb := parse(a), parse(b)
	if len(pa) == 0 || len(pb) == 0 {
		return strings.Compare(a, b)
	}
	maxLen := len(pa)
	if len(pb) > maxLen {
		maxLen = len(pb)
	}
	for i := 0; i < maxLen; i++ {
		var va, vb int
		if i < len(pa) {
			va = pa[i]
		}
		if i < len(pb) {
			vb = pb[i]
		}
		if va != vb {
			if va < vb {
				return -1
			}
			return 1
		}
	}
	return strings.Compare(a, b)
}

func prependPathEntries(existing string, entries ...string) string {
	seen := make(map[string]struct{})
	var out []string
	add := func(raw string) {
		if raw == "" {
			return
		}
		clean := filepath.Clean(raw)
		if _, ok := seen[clean]; ok {
			return
		}
		seen[clean] = struct{}{}
		out = append(out, raw)
	}
	for _, e := range entries {
		add(e)
	}
	if existing != "" {
		for _, e := range filepath.SplitList(existing) {
			add(e)
		}
	}
	return strings.Join(out, string(os.PathListSeparator))
}

func appendPathEntries(existing string, entries ...string) string {
	seen := make(map[string]struct{})
	var out []string
	add := func(raw string) {
		if raw == "" {
			return
		}
		clean := filepath.Clean(raw)
		if _, ok := seen[clean]; ok {
			return
		}
		seen[clean] = struct{}{}
		out = append(out, raw)
	}
	if existing != "" {
		for _, e := range filepath.SplitList(existing) {
			add(e)
		}
	}
	for _, e := range entries {
		add(e)
	}
	return strings.Join(out, string(os.PathListSeparator))
}

// SanitizeTOMLKey strips characters unsafe for unquoted TOML table keys.
func SanitizeTOMLKey(s string) string {
	var b strings.Builder
	for _, r := range s {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '_' || r == '-' {
			b.WriteRune(r)
		}
	}
	return b.String()
}

func sanitizeTOMLKey(s string) string {
	return SanitizeTOMLKey(s)
}

var claudeSemverRE = regexp.MustCompile(`(?i)\bv?(\d+\.\d+\.\d+(?:[-+][0-9A-Za-z._-]+)?)`)

var scrubbedEnvKeys = map[string]struct{}{
	"OPENAI_API_KEY":                 {},
	"OPENAI_AUTH_TOKEN":              {},
	"OPENAI_BASE_URL":                {},
	"OPENAI_ORGANIZATION":            {},
	"CODEX_API_KEY":                  {},
	"ANTHROPIC_API_KEY":              {},
	"ANTHROPIC_AUTH_TOKEN":           {},
	"ANTHROPIC_BASE_URL":             {},
	"ANTHROPIC_FOUNDRY_API_KEY":      {},
	"ANTHROPIC_BEDROCK_BASE_URL":     {},
	"ANTHROPIC_VERTEX_PROJECT_ID":    {},
	"ANTHROPIC_MODEL":                {},
	"ANTHROPIC_SMALL_FAST_MODEL":     {},
	"ANTHROPIC_DEFAULT_HAIKU_MODEL":  {},
	"ANTHROPIC_DEFAULT_SONNET_MODEL": {},
	"ANTHROPIC_DEFAULT_OPUS_MODEL":   {},
	"CLAUDE_CODE_OAUTH_TOKEN":        {},
	"CLAUDE_CODE_USE_BEDROCK":        {},
	"CLAUDE_CODE_USE_VERTEX":         {},
	"CLAUDE_CODE_USE_FOUNDRY":        {},
	"CLAUDE_CONFIG_DIR":              {},
	"MAX_THINKING_TOKENS":            {},
	"IS_SANDBOX":                     {},
	"GEMINI_API_KEY":                 {},
	"GOOGLE_API_KEY":                 {},
	"GOOGLE_GEMINI_BASE_URL":         {},
	"GOOGLE_GENERATIVE_AI_API_KEY":   {},
	"GOOGLE_APPLICATION_CREDENTIALS": {},
	"AZURE_OPENAI_API_KEY":           {},
	"AZURE_OPENAI_ENDPOINT":          {},
	"OPENROUTER_API_KEY":             {},
	"DEEPSEEK_API_KEY":               {},
	"XAI_API_KEY":                    {},
	"MISTRAL_API_KEY":                {},
	"GROQ_API_KEY":                   {},
	"TOGETHER_API_KEY":               {},
	"COHERE_API_KEY":                 {},
	"PERPLEXITY_API_KEY":             {},
	"FIREWORKS_API_KEY":              {},
	"DASHSCOPE_API_KEY":              {},
	"MOONSHOT_API_KEY":               {},
	"ZHIPU_API_KEY":                  {},
	"MINIMAX_API_KEY":                {},
	"OPENCODE_API_KEY":               {},
	"OPENCODE_AUTH_TOKEN":            {},
	"OPENCODE_SERVER_PASSWORD":       {},
	"OPENCODE_CONFIG":                {},
	"OPENCODE_CONFIG_CONTENT":        {},
	"OPENCODE_CONFIG_DIR":            {},
	"OPENCODE_PERMISSION":            {},
	"CODEX_HOME":                     {},
	"CODEX_CLI_PATH":                 {},
	"MEWHUB_SESSION_TOKEN":           {},
	"NO_PROXY":                       {},
}

// ScrubSubprocessEnv strips real upstream API keys, auth tokens, and conflicting
// proxy/runtime overrides from environ so engine subprocesses can only authenticate
// via the local zero-leak Vault Bridge.
func ScrubSubprocessEnv(environ []string) []string {
	out := make([]string, 0, len(environ))
	for _, kv := range environ {
		eq := strings.IndexByte(kv, '=')
		if eq <= 0 {
			continue
		}
		upperKey := strings.ToUpper(kv[:eq])
		if _, drop := scrubbedEnvKeys[upperKey]; drop {
			continue
		}
		if (strings.HasPrefix(upperKey, "ANTHROPIC_") || strings.HasPrefix(upperKey, "OPENCODE_")) &&
			(strings.HasSuffix(upperKey, "_API_KEY") || strings.HasSuffix(upperKey, "_AUTH_TOKEN")) {
			continue
		}
		out = append(out, kv)
	}
	return out
}

func currentUserHomeDir() string {
	if h := strings.TrimSpace(os.Getenv("HOME")); h != "" {
		return h
	}
	if h, err := os.UserHomeDir(); err == nil {
		return strings.TrimSpace(h)
	}
	return ""
}

// ResolveClaudeBinary locates an existing, non-directory Claude Code CLI binary
// across explicit overrides, MewHub release dirs, system node dirs, user dirs, and PATH.
func ResolveClaudeBinary(explicit, mewhubHome string) string {
	isUsable := func(cand string) bool {
		cand = strings.TrimSpace(cand)
		if cand == "" {
			return false
		}
		info, err := os.Stat(cand)
		return err == nil && !info.IsDir()
	}

	if exp := strings.TrimSpace(explicit); exp != "" {
		if isUsable(exp) {
			return exp
		}
		if !strings.ContainsAny(exp, `/\`) {
			if looked, err := exec.LookPath(exp); err == nil && isUsable(looked) {
				return looked
			}
		}
	}

	mh := strings.TrimSpace(mewhubHome)
	if mh == "" {
		mh = strings.TrimSpace(os.Getenv("MEWHUB_HOME"))
	}

	var candidates []string
	if mh != "" {
		candidates = append(candidates,
			filepath.Join(mh, "current", "bin", "claude"),
			filepath.Join(mh, "bin", "claude"),
		)
	}
	candidates = append(candidates,
		"/usr/local/bin/claude",
		"/usr/local/node/bin/claude",
	)
	if home := currentUserHomeDir(); home != "" {
		candidates = append(candidates,
			filepath.Join(home, ".local", "bin", "claude"),
			filepath.Join(home, ".local", "opt", "node", "bin", "claude"),
			filepath.Join(home, ".claude", "local", "claude"),
		)
	}

	for _, cand := range candidates {
		if isUsable(cand) {
			return cand
		}
	}
	if looked, err := exec.LookPath("claude"); err == nil && isUsable(looked) {
		return looked
	}
	return ""
}

// DetectClaudeVersion runs `<claudeBin> --version` with a 3-second timeout and
// extracts a clean version token (e.g. "2.1.76 (Claude Code)" -> "2.1.76").
func DetectClaudeVersion(ctx context.Context, claudeBin string) string {
	claudeBin = strings.TrimSpace(claudeBin)
	if claudeBin == "" {
		return ""
	}
	if ctx == nil {
		ctx = context.Background()
	}
	runCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()

	cmd := exec.CommandContext(runCtx, claudeBin, "--version")
	baseEnv := ScrubSubprocessEnv(os.Environ())
	cmd.Env = replaceOrAppendPath(baseEnv, claudeAugmentedPath(baseEnv))
	out, err := cmd.Output()
	if err != nil {
		return ""
	}
	return extractClaudeVersionToken(string(out))
}

func extractClaudeVersionToken(raw string) string {
	for _, line := range strings.Split(raw, "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		if m := claudeSemverRE.FindStringSubmatch(line); len(m) == 2 {
			return m[1]
		}
	}
	return ""
}

// NormalizeClaudePermissionMode maps MewHub approval policies to Claude Code --permission-mode values.
func NormalizeClaudePermissionMode(policy string) string {
	if sandbox.IsFullBypassPolicy(policy) {
		return "bypassPermissions"
	}
	switch strings.ToLower(strings.TrimSpace(policy)) {
	case "plan":
		return "plan"
	case "sandbox_auto":
		return "acceptEdits"
	case "ask", "":
		return "default"
	default:
		return "default"
	}
}

func buildClaudeBaseURL(proxyAddr, providerID string) string {
	addr := strings.TrimRight(strings.TrimSpace(proxyAddr), "/")
	if addr == "" {
		addr = "127.0.0.1:41901"
	}
	if !strings.HasPrefix(addr, "http://") && !strings.HasPrefix(addr, "https://") {
		addr = "http://" + addr
	}

	prov := strings.Trim(strings.TrimSpace(providerID), "/")
	if prov == "" {
		prov = "default"
	}
	prov = strings.TrimSuffix(prov, "/v1")
	prov = strings.TrimRight(prov, "/")
	if prov == "" {
		prov = "default"
	}
	return fmt.Sprintf("%s/p/%s", addr, prov)
}

func claudeThinkingTokens(effort string) string {
	switch NormalizeReasoningEffort(effort) {
	case "minimal", "low":
		return "4096"
	case "medium":
		return "10000"
	case "high":
		return "20000"
	case "xhigh", "max", "persistent", "ultra":
		return "31999"
	default:
		return ""
	}
}

func claudeAugmentedPath(env []string) string {
	existing := ""
	for _, kv := range env {
		if eq := strings.IndexByte(kv, '='); eq > 0 && strings.EqualFold(kv[:eq], "PATH") {
			existing = kv[eq+1:]
			break
		}
	}
	dirs := []string{
		"/usr/local/node/bin",
		"/usr/local/go/bin",
		"/usr/local/bin",
	}
	if home := currentUserHomeDir(); home != "" {
		for _, cand := range []string{
			filepath.Join(home, ".local", "opt", "node", "bin"),
			filepath.Join(home, ".local", "bin"),
		} {
			if info, err := os.Stat(cand); err == nil && info.IsDir() {
				dirs = append(dirs, cand)
			}
		}
	}
	dirs = append(dirs, standardToolchainPathDirs()...)
	return appendPathEntries(existing, dirs...)
}

func replaceOrAppendPath(env []string, newPath string) []string {
	out := make([]string, 0, len(env)+1)
	for _, kv := range env {
		if eq := strings.IndexByte(kv, '='); eq > 0 && strings.EqualFold(kv[:eq], "PATH") {
			continue
		}
		out = append(out, kv)
	}
	if newPath != "" {
		out = append(out, "PATH="+newPath)
	}
	return out
}

// BuildClaudeSubprocessEnv builds a zero-leak environment for Claude Code CLI subprocesses
// routed through the local loopback Vault Bridge using SessionToken via ANTHROPIC_API_KEY.
func BuildClaudeSubprocessEnv(cfg LaunchConfig, claudeConfigDir, modelOverride, effortOverride, policyOverride string) []string {
	env := ScrubSubprocessEnv(os.Environ())
	if len(cfg.ExtraEnv) > 0 {
		env = append(env, ScrubSubprocessEnv(cfg.ExtraEnv)...)
	}
	env = replaceOrAppendPath(env, claudeAugmentedPath(env))

	effectiveModel := strings.TrimSpace(modelOverride)
	if effectiveModel == "" {
		effectiveModel = strings.TrimSpace(cfg.ModelID)
	}
	effectiveEffort := strings.TrimSpace(effortOverride)
	if effectiveEffort == "" {
		effectiveEffort = strings.TrimSpace(cfg.ReasoningEffort)
	}
	effectivePolicy := strings.TrimSpace(policyOverride)
	if effectivePolicy == "" {
		effectivePolicy = strings.TrimSpace(cfg.ApprovalPolicy)
	}

	env = append(env,
		"ANTHROPIC_BASE_URL="+buildClaudeBaseURL(cfg.ProxyAddr, cfg.ProviderID),
		"ANTHROPIC_API_KEY="+cfg.SessionToken,
		"MEWHUB_SESSION_TOKEN="+cfg.SessionToken,
		"CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1",
		"DISABLE_TELEMETRY=1",
		"DISABLE_ERROR_REPORTING=1",
		"DISABLE_AUTOUPDATER=1",
		"NO_PROXY=127.0.0.1,localhost,::1",
		"no_proxy=127.0.0.1,localhost,::1",
	)
	if strings.TrimSpace(claudeConfigDir) != "" {
		env = append(env, "CLAUDE_CONFIG_DIR="+claudeConfigDir)
	}
	if effectiveModel != "" {
		env = append(env,
			"ANTHROPIC_MODEL="+effectiveModel,
			"ANTHROPIC_SMALL_FAST_MODEL="+effectiveModel,
			"ANTHROPIC_DEFAULT_HAIKU_MODEL="+effectiveModel,
			"ANTHROPIC_DEFAULT_SONNET_MODEL="+effectiveModel,
			"ANTHROPIC_DEFAULT_OPUS_MODEL="+effectiveModel,
		)
	}
	if tokens := claudeThinkingTokens(effectiveEffort); tokens != "" {
		env = append(env, "MAX_THINKING_TOKENS="+tokens)
	}
	if sandbox.IsFullBypassPolicy(effectivePolicy) {
		env = append(env, "IS_SANDBOX=1")
	}
	if len(cfg.GitEnv) > 0 {
		env = append(env, cfg.GitEnv...)
	}
	return env
}
