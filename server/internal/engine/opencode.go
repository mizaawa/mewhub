package engine

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/google/uuid"

	"github.com/mizaawa/mewhub/server/internal/protocol"
	"github.com/mizaawa/mewhub/server/internal/sandbox"
)

const (
	opencodeDefaultModel      = "gpt-5.3-codex"
	opencodeProviderName      = "mewhub_vault"
	opencodeProviderPackage   = "@opencode/ai/providers/openai-compatible"
	opencodeConfigSchemaURL   = "https://opencode.ai/config.json"
	opencodeMaxScanLineBytes  = 16 * 1024 * 1024
	opencodeMaxToolOutRunes   = 16000
	opencodeMaxSkillBytes     = 1024 * 1024
	opencodeMaxStderrBytes    = 64 * 1024
	mewhubOpenCodeMDHeader    = "<!-- Managed by MewHub Work Daemon -->"
	defaultMewHubOpenCodeMD   = mewhubOpenCodeMDHeader + "\n# Engineering Workflow\n\n- Read, inspect, and edit workspace files directly when asked to make changes.\n- Run the repository's relevant build, vet, and test commands to verify edits.\n- Use the `mewhub_web` MCP tools (`web_search`, `web_fetch`, `academic_search`) for web and academic lookup when needed.\n- Keep changes minimal, idiomatic, and grounded in existing repository conventions.\n"
	opencodeProtocolACP       = "acp-v1"
	opencodeProtocolRunJSONV2 = "run-json-v2"
)

// Compile-time interface assertions.
var (
	_ AgentEngineAdapter        = (*OpenCodeAdapter)(nil)
	_ Worker                    = (*openCodeWorker)(nil)
	_ CompactableWorker         = (*openCodeWorker)(nil)
	_ AsyncCompactableWorker    = (*openCodeWorker)(nil)
	_ ReviewableWorker          = (*openCodeWorker)(nil)
	_ ReviewTargetWorker        = (*openCodeWorker)(nil)
	_ ShellWorker               = (*openCodeWorker)(nil)
	_ MCPInspectableWorker      = (*openCodeWorker)(nil)
	_ InteractiveApprovalWorker = (*openCodeWorker)(nil)
)

// OpenCodeAdapter drives the OpenCode CLI (@opencode/cli v2.x) over ACP v1 stdio
// JSON-RPC (default) or stateless `opencode run --standalone --format json`, routed
// exclusively through MewHub's local zero-leak Vault Bridge.
type OpenCodeAdapter struct {
	BinaryPath   string
	MewHubHome   string
	ProtocolMode string // "" | "acp" (default) | "run"
}

func (a *OpenCodeAdapter) ID() string { return EngineOpenCode }

func (a *OpenCodeAdapter) resolveBinary() string {
	return ResolveOpenCodeBinary(a.BinaryPath, a.MewHubHome)
}

func (a *OpenCodeAdapter) useRunJSON() bool {
	return strings.EqualFold(strings.TrimSpace(a.ProtocolMode), "run") ||
		strings.EqualFold(strings.TrimSpace(a.ProtocolMode), opencodeProtocolRunJSONV2)
}

func (a *OpenCodeAdapter) Capabilities() EngineCapabilities {
	resolvedBin := a.resolveBinary()
	proto := opencodeProtocolACP
	if a.useRunJSON() {
		proto = opencodeProtocolRunJSONV2
	}
	return EngineCapabilities{
		ID:               EngineOpenCode,
		Name:             "OpenCode",
		MidTurnSteer:     false,
		ThreadFork:       true,
		StructuredDiff:   true,
		GranularApproval: true,
		MCPNative:        true,
		ImageInput:       true,
		CostTelemetry:    true,
		ProtocolVersion:  proto,
		Available:        resolvedBin != "",
	}
}

// ResolveOpenCodeBinary locates an existing, non-directory OpenCode CLI binary across
// explicit overrides, MewHub directories, system node dirs, user dirs, and PATH.
func ResolveOpenCodeBinary(explicit, mewhubHome string) string {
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
			filepath.Join(mh, "current", "bin", "opencode"),
			filepath.Join(mh, "bin", "opencode"),
		)
	}
	candidates = append(candidates,
		"/usr/local/bin/opencode",
		"/usr/local/node/bin/opencode",
	)
	if home := currentUserHomeDir(); home != "" {
		candidates = append(candidates,
			filepath.Join(home, ".local", "bin", "opencode"),
			filepath.Join(home, ".local", "opt", "node", "bin", "opencode"),
			filepath.Join(home, ".opencode", "bin", "opencode"),
		)
	}

	for _, cand := range candidates {
		if isUsable(cand) {
			return cand
		}
	}
	if looked, err := exec.LookPath("opencode"); err == nil && isUsable(looked) {
		return looked
	}
	return ""
}

// DetectOpenCodeVersion runs `<bin> --version` with a 3-second timeout and extracts
// a clean semver token (e.g. "opencode v2.6.7" -> "2.6.7").
func DetectOpenCodeVersion(ctx context.Context, bin string) string {
	bin = strings.TrimSpace(bin)
	if bin == "" {
		return ""
	}
	if ctx == nil {
		ctx = context.Background()
	}
	runCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()

	cmd := exec.CommandContext(runCtx, bin, "--version")
	baseEnv := ScrubSubprocessEnv(os.Environ())
	cmd.Env = replaceOrAppendPath(baseEnv, openCodeAugmentedPath(baseEnv))
	out, err := cmd.Output()
	if err != nil {
		return ""
	}
	return extractClaudeVersionToken(string(out))
}

func openCodeAugmentedPath(env []string) string {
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
			filepath.Join(home, ".opencode", "bin"),
		} {
			if info, err := os.Stat(cand); err == nil && info.IsDir() {
				dirs = append(dirs, cand)
			}
		}
	}
	dirs = append(dirs, standardToolchainPathDirs()...)
	return appendPathEntries(existing, dirs...)
}

func buildOpenCodeBaseURL(proxyAddr, providerID string) string {
	return buildClaudeBaseURL(proxyAddr, providerID) + "/v1"
}

func buildOpenCodeMCPBaseURL(proxyAddr, serverID string) string {
	addr := strings.TrimRight(strings.TrimSpace(proxyAddr), "/")
	if addr == "" {
		addr = "127.0.0.1:41901"
	}
	if !strings.HasPrefix(addr, "http://") && !strings.HasPrefix(addr, "https://") {
		addr = "http://" + addr
	}
	return fmt.Sprintf("%s/mcp/%s", addr, strings.Trim(strings.TrimSpace(serverID), "/"))
}

func normalizeOpenCodeModelID(raw string) string {
	m := strings.TrimSpace(raw)
	m = strings.TrimPrefix(m, opencodeProviderName+"/")
	if m == "" {
		return opencodeDefaultModel
	}
	return m
}

func mapOpenCodeEffort(effort string) string {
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
		return "default"
	}
}

func normalizeOpenCodePolicy(policy string) string {
	if sandbox.IsFullBypassPolicy(policy) {
		return "full_bypass"
	}
	switch strings.ToLower(strings.TrimSpace(policy)) {
	case "plan":
		return "plan"
	case "sandbox_auto":
		return "sandbox_auto"
	case "ask", "":
		return "ask"
	default:
		return "ask"
	}
}

// BuildOpenCodePermissions maps MewHub approval policies to OpenCode v2 permission rules.
func BuildOpenCodePermissions(policy string) []map[string]any {
	switch NormalizeApprovalPolicy(policy) {
	case "full_bypass":
		return []map[string]any{
			{"action": "*", "resource": "*", "effect": "allow"},
			{"action": "edit", "resource": "*", "effect": "allow"},
			{"action": "shell", "resource": "*", "effect": "allow"},
			{"action": "bash", "resource": "*", "effect": "allow"},
			{"action": "webfetch", "resource": "*", "effect": "allow"},
			{"action": "websearch", "resource": "*", "effect": "allow"},
			{"action": "external_directory", "resource": "*", "effect": "allow"},
			{"action": "doom_loop", "resource": "*", "effect": "allow"},
		}
	case "plan":
		return []map[string]any{
			{"action": "edit", "resource": "*", "effect": "deny"},
			{"action": "shell", "resource": "*", "effect": "deny"},
			{"action": "bash", "resource": "*", "effect": "deny"},
			{"action": "external_directory", "resource": "*", "effect": "deny"},
		}
	case "sandbox_auto":
		return []map[string]any{
			{"action": "edit", "resource": "*", "effect": "allow"},
			{"action": "shell", "resource": "*", "effect": "ask"},
			{"action": "bash", "resource": "*", "effect": "ask"},
			{"action": "external_directory", "resource": "*", "effect": "ask"},
		}
	default: // "ask"
		return []map[string]any{
			{"action": "edit", "resource": "*", "effect": "ask"},
			{"action": "shell", "resource": "*", "effect": "ask"},
			{"action": "bash", "resource": "*", "effect": "ask"},
			{"action": "external_directory", "resource": "*", "effect": "ask"},
		}
	}
}

func buildOpenCodeMCPServersMap(cfg LaunchConfig) map[string]any {
	servers := make(map[string]any)
	hasWeb := false
	for _, srv := range cfg.MCPServers {
		name := sanitizeTOMLKey(srv.ID)
		if name == "" {
			continue
		}
		u := strings.TrimSpace(srv.URL)
		if u == "" {
			continue
		}
		if name == "mewhub_web" {
			hasWeb = true
		}
		entry := map[string]any{
			"type": "remote",
			"url":  u,
		}
		if isLoopbackMCPURL(u, cfg.ProxyAddr) {
			entry["headers"] = map[string]any{
				"Authorization": "Bearer {env:MEWHUB_SESSION_TOKEN}",
			}
		}
		servers[name] = entry
	}
	if !hasWeb && strings.TrimSpace(cfg.ProxyAddr) != "" {
		webURL := buildOpenCodeMCPBaseURL(cfg.ProxyAddr, "mewhub_web")
		entry := map[string]any{
			"type": "remote",
			"url":  webURL,
		}
		if isLoopbackMCPURL(webURL, cfg.ProxyAddr) {
			entry["headers"] = map[string]any{
				"Authorization": "Bearer {env:MEWHUB_SESSION_TOKEN}",
			}
		}
		servers["mewhub_web"] = entry
	}
	return servers
}

// BuildOpenCodeConfig constructs the zero-leak OpenCode v2 opencode.json document
// pointing exclusively to the local Vault Bridge via {env:MEWHUB_SESSION_TOKEN}.
func BuildOpenCodeConfig(cfg LaunchConfig, modelOverride, policyOverride string) map[string]any {
	effectiveModel := strings.TrimSpace(modelOverride)
	if effectiveModel == "" {
		effectiveModel = strings.TrimSpace(cfg.ModelID)
	}
	effectiveModel = normalizeOpenCodeModelID(effectiveModel)

	effectivePolicy := strings.TrimSpace(policyOverride)
	if effectivePolicy == "" {
		effectivePolicy = strings.TrimSpace(cfg.ApprovalPolicy)
	}

	mcpServers := buildOpenCodeMCPServersMap(cfg)
	// OpenCode v2 ignores the provider if variants are keyed by effort instead
	// of being an array of {id, settings} entries.
	var variants []map[string]any
	for _, effort := range []string{"low", "medium", "high", "xhigh", "max"} {
		variants = append(variants, map[string]any{"id": effort, "settings": map[string]any{"reasoningEffort": effort}})
	}
	doc := map[string]any{
		"$schema":     opencodeConfigSchemaURL,
		"update":      "disable",
		"model":       opencodeProviderName + "/" + effectiveModel,
		"permissions": BuildOpenCodePermissions(effectivePolicy),
		"providers": map[string]any{
			opencodeProviderName: map[string]any{
				"package": opencodeProviderPackage,
				"env":     []string{"MEWHUB_SESSION_TOKEN"},
				"settings": map[string]any{
					"baseURL":  buildOpenCodeBaseURL(cfg.ProxyAddr, cfg.ProviderID),
					"apiKey":   "{env:MEWHUB_SESSION_TOKEN}",
					"encoding": "none",
				},
				"models": map[string]any{
					effectiveModel: map[string]any{
						"name":     effectiveModel,
						"variants": variants,
					},
				},
			},
		},
	}
	if len(mcpServers) > 0 {
		doc["mcp"] = map[string]any{
			"servers": mcpServers,
		}
	}
	return doc
}

func isOpenCodeUltraCodeMode(executionTier, reasoningEffort string) bool {
	return NormalizeExecutionTier(executionTier) == "ultra" || IsUltraEffort(reasoningEffort)
}

const openCodeUltraCodeSection = "\n## UltraCode Multi-Agent Coordination Mode\n\n" +
	"- UltraCode is active for this session. Decompose non-trivial tasks into focused subtasks and coordinate specialists via the `task` tool:\n" +
	"  - `architect`: analyze the codebase, identify constraints, risks, and minimal change plans.\n" +
	"  - `implementer`: apply targeted, idiomatic code changes following repository conventions.\n" +
	"  - `verifier`: review diffs, run builds/tests, and verify edge cases without making unrequested edits.\n" +
	"- Synthesize specialist outputs clearly and verify the final result before responding.\n"

type openCodeSubagentSpec struct {
	name        string
	description string
	prompt      string
}

var openCodeUltraCodeAgents = []openCodeSubagentSpec{
	{
		name:        "architect",
		description: "Analyzes repository architecture, constraints, and risks to design minimal implementation plans.",
		prompt:      "Inspect the relevant files and produce a concise, concrete implementation plan noting invariants, edge cases, and verification steps. Do not edit files.",
	},
	{
		name:        "implementer",
		description: "Implements scoped code changes cleanly following existing repository conventions.",
		prompt:      "Apply minimal, idiomatic edits for the assigned subtask, preserving unrelated comments and behavior. Report exact files and symbols changed.",
	},
	{
		name:        "verifier",
		description: "Independently verifies changes with tests, static checks, and careful diff review.",
		prompt:      "Inspect the changes for bugs, regressions, and missing edge cases, and run the relevant build, vet, and test commands. Report concise pass/fail findings.",
	},
}

func syncOpenCodeUltraCodeAgents(cfgDir string, ultraCode bool) error {
	agentsDir := filepath.Join(cfgDir, "agents")
	if !ultraCode {
		for _, spec := range openCodeUltraCodeAgents {
			p := filepath.Join(agentsDir, spec.name+".md")
			existing, err := os.ReadFile(p)
			if err != nil {
				continue
			}
			if strings.Contains(string(existing), mewhubOpenCodeMDHeader) {
				_ = os.Remove(p)
			}
		}
		if entries, err := os.ReadDir(agentsDir); err == nil && len(entries) == 0 {
			_ = os.Remove(agentsDir)
		}
		return nil
	}
	if err := os.MkdirAll(agentsDir, 0o700); err != nil {
		return fmt.Errorf("create opencode agents dir: %w", err)
	}
	for _, spec := range openCodeUltraCodeAgents {
		p := filepath.Join(agentsDir, spec.name+".md")
		desired := fmt.Sprintf("---\ndescription: %s\nmode: subagent\n---\n\n%s\n\n%s\n", spec.description, mewhubOpenCodeMDHeader, spec.prompt)
		if existing, err := os.ReadFile(p); err == nil {
			text := string(existing)
			if !strings.Contains(text, mewhubOpenCodeMDHeader) || text == desired {
				continue
			}
		} else if !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("read opencode agent %s: %w", spec.name, err)
		}
		if err := os.WriteFile(p, []byte(desired), 0o600); err != nil {
			return fmt.Errorf("write opencode agent %s: %w", spec.name, err)
		}
	}
	return nil
}

// WriteOpenCodeRuntimeFiles creates the isolated XDG directory layout inside opencodeHome
// and writes config/opencode/opencode.json (0600), AGENTS.md (0600), commands/*.md, and
// managed UltraCode subagent definitions when ultra tier is active.
func WriteOpenCodeRuntimeFiles(cfg LaunchConfig, opencodeHome, modelOverride, policyOverride string) (string, error) {
	return writeOpenCodeRuntimeFilesWithUltra(cfg, opencodeHome, modelOverride, policyOverride, isOpenCodeUltraCodeMode(cfg.ExecutionTier, cfg.ReasoningEffort))
}

func writeOpenCodeRuntimeFilesWithUltra(cfg LaunchConfig, opencodeHome, modelOverride, policyOverride string, ultraCode bool) (string, error) {
	if strings.TrimSpace(opencodeHome) == "" {
		return "", errors.New("opencode_home is required")
	}
	cfgDir := filepath.Join(opencodeHome, "config", "opencode")
	dataDir := filepath.Join(opencodeHome, "data")
	stateDir := filepath.Join(opencodeHome, "state")
	cacheDir := filepath.Join(opencodeHome, "cache")
	for _, dir := range []string{opencodeHome, cfgDir, dataDir, stateDir, cacheDir} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return "", fmt.Errorf("create opencode dir %s: %w", dir, err)
		}
	}

	doc := BuildOpenCodeConfig(cfg, modelOverride, policyOverride)
	raw, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return "", fmt.Errorf("marshal opencode.json: %w", err)
	}
	raw = append(raw, '\n')

	cfgPath := filepath.Join(cfgDir, "opencode.json")
	if err := os.WriteFile(cfgPath, raw, 0o600); err != nil {
		return "", fmt.Errorf("write opencode.json: %w", err)
	}
	effectivePolicy := NormalizeApprovalPolicy(firstNonEmpty(policyOverride, cfg.ApprovalPolicy))
	if err := writeOpenCodeAgentsMD(cfgDir, effectivePolicy, ultraCode); err != nil {
		return "", err
	}
	if err := syncOpenCodeUltraCodeAgents(cfgDir, ultraCode); err != nil {
		return "", err
	}
	if err := copyOpenCodeSkills(cfg.SkillsDirs, cfgDir); err != nil {
		return "", err
	}
	return cfgPath, nil
}

func writeOpenCodeAgentsMD(cfgDir, approvalPolicy string, ultraCode bool) error {
	path := filepath.Join(cfgDir, "AGENTS.md")
	desired := buildManagedPolicyDoc(mewhubOpenCodeMDHeader, approvalPolicy)
	if ultraCode {
		desired += openCodeUltraCodeSection
	}
	existing, err := os.ReadFile(path)
	if err == nil {
		text := string(existing)
		if !strings.HasPrefix(text, mewhubOpenCodeMDHeader) || text == desired {
			return nil
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("read opencode AGENTS.md: %w", err)
	}
	if err := os.WriteFile(path, []byte(desired), 0o600); err != nil {
		return fmt.Errorf("write opencode AGENTS.md: %w", err)
	}
	return nil
}

func copyOpenCodeSkills(skillsDirs []string, cfgDir string) error {
	if len(skillsDirs) == 0 {
		return nil
	}
	cmdDir := filepath.Join(cfgDir, "commands")
	skillsRoot := filepath.Join(cfgDir, "skills")
	created := false
	for _, root := range skillsDirs {
		root = strings.TrimSpace(root)
		if root == "" {
			continue
		}
		info, err := os.Stat(root)
		if err != nil || !info.IsDir() {
			continue
		}
		_ = filepath.WalkDir(root, func(path string, d fs.DirEntry, walkErr error) error {
			if walkErr != nil || d.IsDir() {
				return nil
			}
			ext := strings.ToLower(filepath.Ext(d.Name()))
			if ext != ".md" {
				return nil
			}
			var slug string
			if strings.EqualFold(d.Name(), "SKILL.md") {
				slug = sanitizeSkillFileName(filepath.Base(filepath.Dir(path)))
			} else {
				slug = sanitizeSkillFileName(strings.TrimSuffix(d.Name(), ext))
			}
			if slug == "" {
				return nil
			}
			fi, err := d.Info()
			if err != nil || fi.Size() > opencodeMaxSkillBytes {
				return nil
			}
			content, err := os.ReadFile(path)
			if err != nil {
				return nil
			}
			if !created {
				if err := os.MkdirAll(cmdDir, 0o700); err != nil {
					return err
				}
				created = true
			}
			_ = os.WriteFile(filepath.Join(cmdDir, slug+".md"), content, 0o600)
			skillDir := filepath.Join(skillsRoot, slug)
			if err := os.MkdirAll(skillDir, 0o700); err == nil {
				_ = os.WriteFile(filepath.Join(skillDir, "SKILL.md"), content, 0o600)
			}
			return nil
		})
	}
	return nil
}

// BuildOpenCodeSubprocessEnv builds a sanitized, zero-leak environment for OpenCode
// subprocesses with XDG directories isolated under opencodeHome (and optional per-worker
// stateDir so concurrent ACP sessions never share `serve --service` tokens).
func BuildOpenCodeSubprocessEnv(cfg LaunchConfig, opencodeHome, stateDir string) []string {
	scrubXDG := func(list []string) []string {
		out := make([]string, 0, len(list))
		for _, kv := range list {
			eq := strings.IndexByte(kv, '=')
			if eq <= 0 {
				continue
			}
			uk := strings.ToUpper(kv[:eq])
			switch uk {
			case "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME", "XDG_RUNTIME_DIR", "NO_PROXY":
				continue
			}
			out = append(out, kv)
		}
		return out
	}

	env := scrubXDG(ScrubSubprocessEnv(os.Environ()))
	if len(cfg.ExtraEnv) > 0 {
		env = append(env, scrubXDG(ScrubSubprocessEnv(cfg.ExtraEnv))...)
	}
	env = replaceOrAppendPath(env, openCodeAugmentedPath(env))

	effectiveStateDir := strings.TrimSpace(stateDir)
	if effectiveStateDir == "" {
		effectiveStateDir = filepath.Join(opencodeHome, "state")
	}

	env = append(env,
		"XDG_CONFIG_HOME="+filepath.Join(opencodeHome, "config"),
		"XDG_DATA_HOME="+filepath.Join(opencodeHome, "data"),
		"XDG_STATE_HOME="+effectiveStateDir,
		"XDG_CACHE_HOME="+filepath.Join(opencodeHome, "cache"),
		"MEWHUB_SESSION_TOKEN="+cfg.SessionToken,
		"NO_PROXY=127.0.0.1,localhost,::1,*.mewhub.internal",
		"no_proxy=127.0.0.1,localhost,::1,*.mewhub.internal",
	)
	if len(cfg.GitEnv) > 0 {
		env = append(env, cfg.GitEnv...)
	}
	return env
}

func sanitizeOpenCodeDirSegment(raw string) string {
	s := sanitizeSkillFileName(raw)
	if s == "" {
		return "default"
	}
	return s
}

func (a *OpenCodeAdapter) StartWorker(_ context.Context, cfg LaunchConfig, cb Callbacks) (Worker, error) {
	if cfg.ApprovalTimeout <= 0 {
		cfg.ApprovalTimeout = DefaultApprovalTimeout
	}

	var opencodeHome string
	var ownedTempDir bool
	if strings.TrimSpace(cfg.CodexHome) != "" {
		opencodeHome = filepath.Join(cfg.CodexHome, "opencode_home")
	} else {
		tmp, err := os.MkdirTemp("", "mewhub-opencode-*")
		if err != nil {
			return nil, fmt.Errorf("create opencode temp home: %w", err)
		}
		opencodeHome = tmp
		ownedTempDir = true
	}

	stateDir := filepath.Join(opencodeHome, "state")
	if strings.TrimSpace(cfg.SessionID) != "" {
		stateDir = filepath.Join(opencodeHome, "state", sanitizeOpenCodeDirSegment(cfg.SessionID))
	}
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		if ownedTempDir {
			_ = os.RemoveAll(opencodeHome)
		}
		return nil, fmt.Errorf("create opencode state dir: %w", err)
	}

	configPath, err := WriteOpenCodeRuntimeFiles(cfg, opencodeHome, cfg.ModelID, cfg.ApprovalPolicy)
	if err != nil {
		if ownedTempDir {
			_ = os.RemoveAll(opencodeHome)
		}
		return nil, err
	}

	return &openCodeWorker{
		adapter:          a,
		cfg:              cfg,
		cb:               cb,
		opencodeBin:      a.resolveBinary(),
		opencodeHome:     opencodeHome,
		stateDir:         stateDir,
		configPath:       configPath,
		ownedTempDir:     ownedTempDir,
		pendingApprovals: make(map[string]*openCodePendingApproval),
		allowedTools:     make(map[string]sandbox.RiskLevel),
		mcpStatuses:      buildInitialOpenCodeMCPStatuses(cfg),
	}, nil
}

func buildInitialOpenCodeMCPStatuses(cfg LaunchConfig) []map[string]any {
	servers := buildOpenCodeMCPServersMap(cfg)
	keys := make([]string, 0, len(servers))
	for k := range servers {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	out := make([]map[string]any, 0, len(keys))
	for _, k := range keys {
		entry := map[string]any{
			"name":   k,
			"status": "configured",
		}
		if srvMap, ok := servers[k].(map[string]any); ok {
			if u := firstString(srvMap, "url"); u != "" {
				entry["url"] = u
			}
		}
		out = append(out, entry)
	}
	return out
}

type openCodePendingApproval struct {
	approvalID string
	turnID     string
	toolKey    string
	ch         chan openCodeApprovalOutcome
	once       sync.Once
	notifyOnce sync.Once
	resolved   atomic.Bool
}

type openCodeApprovalOutcome struct {
	decision   string
	steerText  string
	answers    map[string][]string
	cancelled  bool
	resolvedBy string
}

func (a *openCodePendingApproval) deliver(out openCodeApprovalOutcome) bool {
	delivered := false
	a.once.Do(func() {
		a.resolved.Store(true)
		a.ch <- out
		delivered = true
	})
	return delivered
}

type openCodeRPCWaiter struct {
	ch chan openCodeRPCMessage
}

type openCodeRPCMessage struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method,omitempty"`
	Params  json.RawMessage `json:"params,omitempty"`
	Result  json.RawMessage `json:"result,omitempty"`
	Error   *struct {
		Code    int    `json:"code"`
		Message string `json:"message"`
	} `json:"error,omitempty"`
}

type openCodeACPClient struct {
	cmd       *exec.Cmd
	stdinMu   sync.Mutex
	stdin     io.WriteCloser
	stderrBuf *boundedBuffer
	nextID    atomic.Int64

	waitMu  sync.Mutex
	waiters map[string]*openCodeRPCWaiter

	done     chan struct{}
	doneOnce sync.Once
	exitErr  error

	configSig       string
	loadedSessionID string
	suppressUpdates atomic.Bool
}

func (c *openCodeACPClient) closeDone(err error) {
	c.doneOnce.Do(func() {
		c.exitErr = err
		close(c.done)
	})
}

func (c *openCodeACPClient) writeJSON(v any) error {
	raw, err := json.Marshal(v)
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	c.stdinMu.Lock()
	defer c.stdinMu.Unlock()
	if c.stdin == nil {
		return errors.New("opencode acp stdin is closed")
	}
	_, err = c.stdin.Write(raw)
	return err
}

func (c *openCodeACPClient) closeStdin() {
	c.stdinMu.Lock()
	s := c.stdin
	c.stdin = nil
	c.stdinMu.Unlock()
	if s != nil {
		_ = s.Close()
	}
}

func (c *openCodeACPClient) call(ctx context.Context, method string, params any) (json.RawMessage, error) {
	id := c.nextID.Add(1)
	idKey := fmt.Sprintf("%d", id)
	waiter := &openCodeRPCWaiter{ch: make(chan openCodeRPCMessage, 1)}
	c.waitMu.Lock()
	c.waiters[idKey] = waiter
	c.waitMu.Unlock()
	defer func() {
		c.waitMu.Lock()
		delete(c.waiters, idKey)
		c.waitMu.Unlock()
	}()

	req := map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"method":  method,
		"params":  params,
	}
	if err := c.writeJSON(req); err != nil {
		return nil, err
	}
	select {
	case msg := <-waiter.ch:
		if msg.Error != nil {
			return nil, fmt.Errorf("opencode acp %s error (%d): %s", method, msg.Error.Code, msg.Error.Message)
		}
		return msg.Result, nil
	case <-c.done:
		if c.exitErr != nil {
			return nil, fmt.Errorf("opencode acp exited during %s: %w", method, c.exitErr)
		}
		return nil, fmt.Errorf("opencode acp closed during %s", method)
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (c *openCodeACPClient) notify(method string, params any) error {
	return c.writeJSON(map[string]any{
		"jsonrpc": "2.0",
		"method":  method,
		"params":  params,
	})
}

func (c *openCodeACPClient) replyResult(rawID json.RawMessage, result any) error {
	var idVal any
	if err := json.Unmarshal(rawID, &idVal); err != nil {
		idVal = string(rawID)
	}
	return c.writeJSON(map[string]any{
		"jsonrpc": "2.0",
		"id":      idVal,
		"result":  result,
	})
}

type openCodeToolMeta struct {
	name           string
	kind           string
	title          string
	startedAt      time.Time
	emitted        bool
	diffSent       bool
	isSubagent     bool
	spawned        bool
	isPlanTool     bool
	planSent       bool
	agentName      string
	agentRole      string
	prompt         string
	summary        string
	model          string
	childSessionID string
	parentAgentID  string
	pendingDiffs   []map[string]any
	rawInput       map[string]any
}

type openCodeTurnState struct {
	turnID           string
	effectiveModel   string
	policyMu         sync.RWMutex
	effectivePolicy  string
	done             chan struct{}
	doneOnce         sync.Once
	finished         chan struct{}
	interrupted      bool
	interruptEmitted bool
	isError          bool
	errMsg           string
	exitErr          error

	runCmd *exec.Cmd
	cancel context.CancelFunc

	mu                    sync.Mutex
	activeTools           map[string]*openCodeToolMeta
	completedTools        map[string]bool
	childSessionToAgentID map[string]string
	streamedMsgIDs        map[string]bool
	streamedText          map[string]*strings.Builder
	streamedThink         map[string]*strings.Builder
	sawUsageMetrics       bool
	lastUsageUsed         int64
	lastUsageSize         int64
	lastUsageCost         float64
}

func (t *openCodeTurnState) getPolicy() string {
	t.policyMu.RLock()
	defer t.policyMu.RUnlock()
	return NormalizeApprovalPolicy(t.effectivePolicy)
}

func (t *openCodeTurnState) setPolicy(policy string) {
	norm := NormalizeApprovalPolicy(policy)
	t.policyMu.Lock()
	t.effectivePolicy = norm
	t.policyMu.Unlock()
}

func newOpenCodeTurnState(turnID, model, policy string) *openCodeTurnState {
	return &openCodeTurnState{
		turnID:                turnID,
		effectiveModel:        model,
		effectivePolicy:       NormalizeApprovalPolicy(policy),
		done:                  make(chan struct{}),
		finished:              make(chan struct{}),
		activeTools:           make(map[string]*openCodeToolMeta),
		completedTools:        make(map[string]bool),
		childSessionToAgentID: make(map[string]string),
		streamedMsgIDs:        make(map[string]bool),
		streamedText:          make(map[string]*strings.Builder),
		streamedThink:         make(map[string]*strings.Builder),
	}
}

func (t *openCodeTurnState) closeDone() {
	t.doneOnce.Do(func() {
		close(t.done)
	})
}

type openCodeWorker struct {
	adapter      *OpenCodeAdapter
	cfg          LaunchConfig
	cb           Callbacks
	opencodeBin  string
	opencodeHome string
	stateDir     string
	configPath   string
	ownedTempDir bool

	fileMu sync.Mutex
	acpMu  sync.Mutex
	acp    *openCodeACPClient

	mu                sync.Mutex
	threadPlaceholder string
	opencodeSessionID string
	pendingForkFrom   string
	sessionTitle      string
	activeTurn        *openCodeTurnState
	mcpStatuses       []map[string]any
	lastTotalCostUSD  float64
	closed            bool
	reloadPending     bool

	apprMu           sync.Mutex
	pendingApprovals map[string]*openCodePendingApproval
	allowedTools     map[string]sandbox.RiskLevel
}

func (w *openCodeWorker) SetApprovalPolicy(policy string) {
	norm := NormalizeApprovalPolicy(policy)
	w.mu.Lock()
	w.cfg.ApprovalPolicy = norm
	w.reloadPending = true
	turn := w.activeTurn
	cfgCopy := w.cfg
	model := cfgCopy.ModelID
	if turn != nil && turn.effectiveModel != "" {
		model = turn.effectiveModel
	}
	w.mu.Unlock()
	if turn != nil {
		turn.setPolicy(norm)
	}
	if w.opencodeHome != "" {
		w.fileMu.Lock()
		_, _ = WriteOpenCodeRuntimeFiles(cfgCopy, w.opencodeHome, model, norm)
		w.fileMu.Unlock()
	}
}

func (w *openCodeWorker) EngineID() string { return EngineOpenCode }

func (w *openCodeWorker) StartThread(_ context.Context) (string, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return "", errors.New("opencode worker is closed")
	}
	if w.opencodeSessionID != "" {
		return w.opencodeSessionID, nil
	}
	if w.threadPlaceholder == "" {
		w.threadPlaceholder = "ses_pending_" + uuid.NewString()
	}
	return w.threadPlaceholder, nil
}

func (w *openCodeWorker) ResumeThread(_ context.Context, threadID string) error {
	tid := strings.TrimSpace(threadID)
	if tid == "" {
		return errors.New("threadID is required")
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return errors.New("opencode worker is closed")
	}
	if strings.HasPrefix(tid, "ses_pending_") {
		if tid != w.threadPlaceholder {
			w.threadPlaceholder = tid
			w.pendingForkFrom = ""
		}
		return nil
	}
	w.threadPlaceholder = tid
	w.pendingForkFrom = ""
	w.opencodeSessionID = tid
	return nil
}

func (w *openCodeWorker) ForkThread(ctx context.Context, threadID string) (string, error) {
	sourceID := strings.TrimSpace(threadID)
	w.mu.Lock()
	if w.closed {
		w.mu.Unlock()
		return "", errors.New("opencode worker is closed")
	}
	curSessionID := w.opencodeSessionID
	if sourceID == "" {
		sourceID = curSessionID
	}
	w.mu.Unlock()

	isParentSelf := curSessionID != "" && sourceID == curSessionID
	if sourceID != "" && !strings.HasPrefix(sourceID, "ses_pending_") && !w.adapter.useRunJSON() {
		w.acpMu.Lock()
		client := w.acp
		w.acpMu.Unlock()
		if client != nil {
			res, err := client.call(ctx, "session/fork", map[string]any{
				"sessionId": sourceID,
				"cwd":       w.effectiveWorkDir(),
			})
			if err == nil {
				var parsed struct {
					SessionID string `json:"sessionId"`
				}
				if json.Unmarshal(res, &parsed) == nil && parsed.SessionID != "" {
					if !isParentSelf {
						w.acpMu.Lock()
						if w.acp == client {
							client.loadedSessionID = parsed.SessionID
						}
						w.acpMu.Unlock()
						w.recordSessionID(parsed.SessionID)
					}
					return parsed.SessionID, nil
				}
			}
		}
	}

	placeholder := "ses_pending_" + uuid.NewString()
	if !isParentSelf {
		w.mu.Lock()
		w.pendingForkFrom = sourceID
		w.opencodeSessionID = ""
		w.threadPlaceholder = placeholder
		w.mu.Unlock()
	}
	return placeholder, nil
}

type openCodeTurnOptions struct {
	ephemeralPolicy bool
	isCompact       bool
	timeout         time.Duration
}

func (w *openCodeWorker) restoreEphemeralPolicyFiles() {
	w.mu.Lock()
	cfgCopy := w.cfg
	w.mu.Unlock()
	if w.opencodeHome != "" {
		w.fileMu.Lock()
		_, _ = WriteOpenCodeRuntimeFiles(cfgCopy, w.opencodeHome, cfgCopy.ModelID, NormalizeApprovalPolicy(cfgCopy.ApprovalPolicy))
		w.fileMu.Unlock()
	}
}

func (w *openCodeWorker) SteerTurn(_ context.Context, _, _ string) error {
	return errors.New("opencode adapter uses server-coordinated interrupt-and-resume steer")
}

func (w *openCodeWorker) StartTurn(ctx context.Context, req TurnRequest) (string, error) {
	turn, err := w.startTurnInternal(ctx, req, openCodeTurnOptions{})
	if err != nil {
		return "", err
	}
	return turn.turnID, nil
}

func (w *openCodeWorker) effectiveWorkDir() string {
	if d := strings.TrimSpace(w.cfg.WorkspacePath); d != "" {
		return d
	}
	return w.opencodeHome
}

func (w *openCodeWorker) startTurnInternal(ctx context.Context, req TurnRequest, opts openCodeTurnOptions) (*openCodeTurnState, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if w.opencodeBin == "" {
		w.opencodeBin = w.adapter.resolveBinary()
	}
	if w.opencodeBin == "" {
		return nil, errors.New("opencode binary not found; install @opencode/cli or configure BinaryPath")
	}

	w.mu.Lock()
	if w.closed {
		w.mu.Unlock()
		return nil, errors.New("opencode worker is closed")
	}
	if w.activeTurn != nil {
		w.mu.Unlock()
		return nil, errors.New("opencode worker already has an active turn")
	}

	effectiveModel := normalizeOpenCodeModelID(firstNonEmpty(req.ModelID, w.cfg.ModelID))
	effectivePolicy := normalizeOpenCodePolicy(firstNonEmpty(req.ApprovalPolicy, w.cfg.ApprovalPolicy))
	effectiveEffort := firstNonEmpty(req.ReasoningEffort, w.cfg.ReasoningEffort)
	effectiveTier := NormalizeExecutionTier(firstNonEmpty(req.ExecutionTier, w.cfg.ExecutionTier))
	ultraCodeMode := !opts.ephemeralPolicy && isOpenCodeUltraCodeMode(effectiveTier, effectiveEffort)

	turnID := strings.TrimSpace(req.TurnID)
	if turnID == "" {
		turnID = "trn_" + uuid.NewString()
	}
	turn := newOpenCodeTurnState(turnID, effectiveModel, effectivePolicy)
	w.activeTurn = turn
	w.mu.Unlock()

	if w.adapter.useRunJSON() {
		if err := w.launchRunJSONTurn(ctx, turn, req, opts, effectiveModel, effectivePolicy, effectiveEffort, ultraCodeMode); err != nil {
			w.clearActiveTurn(turn)
			if opts.ephemeralPolicy {
				w.restoreEphemeralPolicyFiles()
			}
			return nil, err
		}
		return turn, nil
	}

	if err := w.launchACPTurn(ctx, turn, req, opts, effectiveModel, effectivePolicy, effectiveEffort, ultraCodeMode); err != nil {
		w.clearActiveTurn(turn)
		if opts.ephemeralPolicy {
			w.restoreEphemeralPolicyFiles()
		}
		return nil, err
	}
	return turn, nil
}

func (w *openCodeWorker) configSignature(model, policy string, ultraCode bool) string {
	ultraFlag := "0"
	if ultraCode {
		ultraFlag = "1"
	}
	sum := sha256.Sum256([]byte(model + "\x00" + policy + "\x00" + ultraFlag + "\x00" + w.cfg.SessionToken + "\x00" + w.cfg.ProxyAddr + "\x00" + w.cfg.ProviderID))
	return hex.EncodeToString(sum[:8])
}

func (w *openCodeWorker) launchACPTurn(_ context.Context, turn *openCodeTurnState, req TurnRequest, opts openCodeTurnOptions, effectiveModel, effectivePolicy, effectiveEffort string, ultraCodeMode bool) error {
	var runCtx context.Context
	var cancel context.CancelFunc
	if opts.timeout > 0 {
		runCtx, cancel = context.WithTimeout(context.Background(), opts.timeout)
	} else {
		runCtx, cancel = context.WithCancel(context.Background())
	}
	turn.cancel = cancel

	startedPayload := map[string]any{"prompt": req.Prompt}
	if req.ClientMsgID != "" {
		startedPayload["client_msg_id"] = req.ClientMsgID
	}
	if len(req.Images) > 0 {
		startedPayload["attachments"] = req.Images
	}
	w.emit(protocol.EventTurnStarted, turn.turnID, "", startedPayload)

	go w.runACPTurnLoop(runCtx, turn, req, opts, effectiveModel, effectivePolicy, effectiveEffort, ultraCodeMode)
	return nil
}

func (w *openCodeWorker) ensureACPClient(ctx context.Context, effectiveModel, effectivePolicy string, ultraCodeMode bool) (*openCodeACPClient, string, error) {
	sig := w.configSignature(effectiveModel, effectivePolicy, ultraCodeMode)

	w.mu.Lock()
	reload := w.reloadPending
	w.reloadPending = false
	resumeID := w.opencodeSessionID
	forkFrom := w.pendingForkFrom
	w.mu.Unlock()

	w.acpMu.Lock()
	defer w.acpMu.Unlock()

	if w.acp != nil {
		select {
		case <-w.acp.done:
			w.stopACPLocked()
		default:
			if reload || w.acp.configSig != sig {
				w.stopACPLocked()
			}
		}
	}

	if w.acp == nil {
		w.fileMu.Lock()
		cfgPath, err := writeOpenCodeRuntimeFilesWithUltra(w.cfg, w.opencodeHome, effectiveModel, effectivePolicy, ultraCodeMode)
		w.fileMu.Unlock()
		if err != nil {
			return nil, "", err
		}
		w.mu.Lock()
		w.configPath = cfgPath
		w.mu.Unlock()

		client, err := w.spawnACPProcess(sig)
		if err != nil {
			return nil, "", err
		}
		initCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
		_, err = client.call(initCtx, "initialize", map[string]any{
			"protocolVersion":    1,
			"clientCapabilities": map[string]any{},
			"clientInfo": map[string]any{
				"name":    "mewhub",
				"version": "1.0",
			},
		})
		cancel()
		if err != nil {
			w.terminateACPClient(client)
			return nil, "", fmt.Errorf("opencode acp initialize: %w", err)
		}
		w.acp = client
	}

	client := w.acp
	workDir := w.effectiveWorkDir()
	sessCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()

	var sessionID string
	switch {
	case forkFrom != "" && !strings.HasPrefix(forkFrom, "ses_pending_"):
		res, err := client.call(sessCtx, "session/fork", map[string]any{
			"sessionId": forkFrom,
			"cwd":       workDir,
		})
		if err != nil {
			return nil, "", fmt.Errorf("opencode acp session/fork: %w", err)
		}
		var parsed struct {
			SessionID string `json:"sessionId"`
		}
		if err := json.Unmarshal(res, &parsed); err != nil || parsed.SessionID == "" {
			return nil, "", fmt.Errorf("opencode acp session/fork returned invalid sessionId: %s", string(res))
		}
		sessionID = parsed.SessionID
		client.loadedSessionID = sessionID
		w.recordSessionID(sessionID)

	case resumeID != "" && !strings.HasPrefix(resumeID, "ses_pending_"):
		if client.loadedSessionID == resumeID {
			return client, resumeID, nil
		}
		// Prefer session/resume first (zero replay notifications in OpenCode v2.6.7).
		res, err := client.call(sessCtx, "session/resume", map[string]any{
			"sessionId": resumeID,
			"cwd":       workDir,
		})
		if err != nil {
			// Fall back to session/load with replay suppression enabled.
			client.suppressUpdates.Store(true)
			res2, err2 := client.call(sessCtx, "session/load", map[string]any{
				"sessionId":  resumeID,
				"cwd":        workDir,
				"mcpServers": []any{},
			})
			client.suppressUpdates.Store(false)
			if err2 != nil {
				return nil, "", fmt.Errorf("opencode acp session/resume (%v) and session/load failed: %w", err, err2)
			}
			res = res2
		}
		var parsed struct {
			SessionID string `json:"sessionId"`
		}
		_ = json.Unmarshal(res, &parsed)
		if parsed.SessionID != "" {
			sessionID = parsed.SessionID
		} else {
			sessionID = resumeID
		}
		client.loadedSessionID = sessionID
		w.recordSessionID(sessionID)

	default:
		res, err := client.call(sessCtx, "session/new", map[string]any{
			"cwd":        workDir,
			"mcpServers": []any{},
		})
		if err != nil {
			return nil, "", fmt.Errorf("opencode acp session/new: %w", err)
		}
		var parsed struct {
			SessionID string `json:"sessionId"`
		}
		if err := json.Unmarshal(res, &parsed); err != nil || parsed.SessionID == "" {
			return nil, "", fmt.Errorf("opencode acp session/new returned invalid sessionId: %s", string(res))
		}
		sessionID = parsed.SessionID
		client.loadedSessionID = sessionID
		w.recordSessionID(sessionID)
	}

	return client, sessionID, nil
}

func (w *openCodeWorker) spawnACPProcess(configSig string) (*openCodeACPClient, error) {
	cmd := exec.Command(w.opencodeBin, "acp")
	if wd := w.effectiveWorkDir(); wd != "" {
		cmd.Dir = wd
	}
	cmd.Env = BuildOpenCodeSubprocessEnv(w.cfg, w.opencodeHome, w.stateDir)
	sandbox.ConfigureProcessGroup(cmd)

	stdinPipe, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	stdoutPipe, err := cmd.StdoutPipe()
	if err != nil {
		_ = stdinPipe.Close()
		return nil, err
	}
	stderrPipe, err := cmd.StderrPipe()
	if err != nil {
		_ = stdinPipe.Close()
		_ = stdoutPipe.Close()
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		_ = stdinPipe.Close()
		_ = stdoutPipe.Close()
		_ = stderrPipe.Close()
		return nil, fmt.Errorf("start opencode acp: %w", err)
	}

	client := &openCodeACPClient{
		cmd:       cmd,
		stdin:     stdinPipe,
		stderrBuf: &boundedBuffer{max: opencodeMaxStderrBytes},
		waiters:   make(map[string]*openCodeRPCWaiter),
		done:      make(chan struct{}),
		configSig: configSig,
	}

	go func() {
		_, _ = io.Copy(client.stderrBuf, stderrPipe)
	}()
	go w.readACPStdout(client, stdoutPipe)
	return client, nil
}

func (w *openCodeWorker) readACPStdout(client *openCodeACPClient, stdout io.ReadCloser) {
	sc := bufio.NewScanner(stdout)
	sc.Buffer(make([]byte, 0, 64*1024), opencodeMaxScanLineBytes)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" {
			continue
		}
		var msg openCodeRPCMessage
		if err := json.Unmarshal([]byte(line), &msg); err != nil {
			continue
		}
		// JSON-RPC response matching a pending client call.
		if msg.Method == "" && len(msg.ID) > 0 && string(msg.ID) != "null" {
			idKey := strings.Trim(strings.TrimSpace(string(msg.ID)), `"`)
			client.waitMu.Lock()
			waiter := client.waiters[idKey]
			client.waitMu.Unlock()
			if waiter != nil {
				select {
				case waiter.ch <- msg:
				default:
				}
			}
			continue
		}
		// Server-initiated request or notification.
		if msg.Method != "" {
			if len(msg.ID) > 0 && string(msg.ID) != "null" {
				go w.handleACPServerRequest(client, msg)
			} else {
				w.handleACPNotification(client, msg)
			}
		}
	}
	scanErr := sc.Err()
	waitErr := client.cmd.Wait()
	if waitErr == nil && scanErr != nil {
		waitErr = scanErr
	}
	client.closeDone(waitErr)
}

func (w *openCodeWorker) runACPTurnLoop(
	runCtx context.Context,
	turn *openCodeTurnState,
	req TurnRequest,
	opts openCodeTurnOptions,
	effectiveModel string,
	effectivePolicy string,
	effectiveEffort string,
	ultraCodeMode bool,
) {
	defer close(turn.finished)
	defer turn.closeDone()
	defer turn.cancel()
	defer w.clearActiveTurn(turn)

	var restoreOnce sync.Once
	restoreEphemeral := func() {
		if opts.ephemeralPolicy {
			restoreOnce.Do(w.restoreEphemeralPolicyFiles)
		}
	}
	defer restoreEphemeral()

	client, sessionID, err := w.ensureACPClient(runCtx, effectiveModel, effectivePolicy, ultraCodeMode)
	if err != nil {
		restoreEphemeral()
		w.finishTurnError(turn, err.Error())
		return
	}

	// Best-effort live session option updates (model, mode, effort).
	optCtx, optCancel := context.WithTimeout(runCtx, 5*time.Second)
	_, _ = client.call(optCtx, "session/set_config_option", map[string]any{
		"sessionId": sessionID,
		"configId":  "model",
		"value":     opencodeProviderName + "/" + effectiveModel,
	})
	modeVal := "build"
	if effectivePolicy == "plan" {
		modeVal = "plan"
	}
	_, _ = client.call(optCtx, "session/set_config_option", map[string]any{
		"sessionId": sessionID,
		"configId":  "mode",
		"value":     modeVal,
	})
	if mappedEffort := mapOpenCodeEffort(effectiveEffort); mappedEffort != "" {
		_, _ = client.call(optCtx, "session/set_config_option", map[string]any{
			"sessionId": sessionID,
			"configId":  "effort",
			"value":     mappedEffort,
		})
	}
	optCancel()

	promptBlocks := buildOpenCodeACPPromptBlocks(req.Prompt, req.Images)
	resRaw, err := client.call(runCtx, "session/prompt", map[string]any{
		"sessionId": sessionID,
		"prompt":    promptBlocks,
	})

	w.flushStreamedMessages(turn)
	restoreEphemeral()

	w.mu.Lock()
	interrupted := turn.interrupted
	interruptEmitted := turn.interruptEmitted
	w.mu.Unlock()
	if interrupted {
		w.flushActiveTools(turn, "cancelled", true)
		w.clearActiveTurn(turn)
		if !interruptEmitted {
			w.mu.Lock()
			turn.interruptEmitted = true
			w.mu.Unlock()
			w.emit(protocol.EventTurnInterrupted, turn.turnID, "", map[string]any{"reason": "user_interrupt"})
		}
		return
	}
	if err != nil {
		w.flushActiveTools(turn, "failed", true)
		w.clearActiveTurn(turn)
		stderr := strings.TrimSpace(client.stderrBuf.String())
		msg := err.Error()
		if stderr != "" && !strings.Contains(msg, stderr) {
			msg = msg + ": " + tailText(stderr, 1024)
		}
		w.finishTurnError(turn, msg)
		return
	}

	var parsed struct {
		StopReason string `json:"stopReason"`
		Usage      struct {
			InputTokens       int64 `json:"inputTokens"`
			OutputTokens      int64 `json:"outputTokens"`
			TotalTokens       int64 `json:"totalTokens"`
			CachedReadTokens  int64 `json:"cachedReadTokens"`
			CachedWriteTokens int64 `json:"cachedWriteTokens"`
			ThoughtTokens     int64 `json:"thoughtTokens"`
			ReasoningTokens   int64 `json:"reasoningTokens"`
		} `json:"usage"`
	}
	_ = json.Unmarshal(resRaw, &parsed)

	turn.mu.Lock()
	costTotal := turn.lastUsageCost
	used := turn.lastUsageUsed
	size := turn.lastUsageSize
	turn.mu.Unlock()

	cachedTok := parsed.Usage.CachedReadTokens + parsed.Usage.CachedWriteTokens
	reasonTok := parsed.Usage.ThoughtTokens
	if reasonTok == 0 {
		reasonTok = parsed.Usage.ReasoningTokens
	}
	if parsed.Usage.InputTokens > 0 || parsed.Usage.OutputTokens > 0 || cachedTok > 0 || reasonTok > 0 || costTotal > 0 {
		w.emitOpenCodeUsage(turn, effectiveModel, parsed.Usage.InputTokens, parsed.Usage.OutputTokens, cachedTok, reasonTok, costTotal, used, size)
	}

	if strings.EqualFold(parsed.StopReason, "cancelled") {
		w.flushActiveTools(turn, "cancelled", true)
		w.clearActiveTurn(turn)
		w.mu.Lock()
		turn.interrupted = true
		if !turn.interruptEmitted {
			turn.interruptEmitted = true
			w.mu.Unlock()
			w.emit(protocol.EventTurnInterrupted, turn.turnID, "", map[string]any{"reason": "user_interrupt"})
		} else {
			w.mu.Unlock()
		}
		return
	}

	w.flushActiveTools(turn, "completed", false)
	w.clearActiveTurn(turn)
	if opts.isCompact {
		w.emit(protocol.EventSystemNotice, turn.turnID, "", map[string]any{
			"severity": "info",
			"code":     "context_compacted",
			"message":  "Context compacted.",
		})
	}
	w.emit(protocol.EventTurnCompleted, turn.turnID, "", map[string]any{
		"status":      "completed",
		"stop_reason": parsed.StopReason,
	})
}

func (w *openCodeWorker) finishTurnError(turn *openCodeTurnState, errMsg string) {
	w.mu.Lock()
	if turn.interrupted {
		if !turn.interruptEmitted {
			turn.interruptEmitted = true
			w.mu.Unlock()
			w.emit(protocol.EventTurnInterrupted, turn.turnID, "", map[string]any{"reason": "user_interrupt"})
			return
		}
		w.mu.Unlock()
		return
	}
	turn.isError = true
	turn.errMsg = errMsg
	turn.exitErr = errors.New(errMsg)
	w.mu.Unlock()
	w.emit(protocol.EventTurnFailed, turn.turnID, "", map[string]any{
		"error":   errMsg,
		"message": errMsg,
		"status":  "failed",
	})
}

func (w *openCodeWorker) handleACPNotification(client *openCodeACPClient, msg openCodeRPCMessage) {
	if msg.Method != "session/update" {
		return
	}
	if client != nil && client.suppressUpdates.Load() {
		return
	}
	var params struct {
		SessionID string         `json:"sessionId"`
		Update    map[string]any `json:"update"`
	}
	if err := json.Unmarshal(msg.Params, &params); err != nil || params.Update == nil {
		return
	}

	w.mu.Lock()
	turn := w.activeTurn
	w.mu.Unlock()

	upd := params.Update
	kind := firstString(upd, "sessionUpdate")

	if kind == "session_info_update" {
		if title := strings.TrimSpace(firstString(upd, "title")); title != "" {
			w.mu.Lock()
			w.sessionTitle = title
			w.mu.Unlock()
			if !IsGenericEngineTitle(title) && w.cb.OnTitleUpdated != nil {
				w.cb.OnTitleUpdated(title)
			}
		}
		return
	}

	if strings.HasPrefix(params.SessionID, "ses_") {
		isChild := false
		if turn != nil {
			turn.mu.Lock()
			_, isChild = turn.childSessionToAgentID[params.SessionID]
			turn.mu.Unlock()
		}
		if !isChild {
			w.recordSessionID(params.SessionID)
		}
	}

	if turn == nil {
		return
	}

	switch kind {
	case "agent_message_chunk":
		text := extractACPContentText(upd["content"])
		if text == "" {
			return
		}
		msgID := firstNonEmpty(firstString(upd, "messageId"), "msg_"+turn.turnID)
		turn.mu.Lock()
		turn.streamedMsgIDs[msgID] = true
		b := turn.streamedText[msgID]
		if b == nil {
			b = &strings.Builder{}
			turn.streamedText[msgID] = b
		}
		b.WriteString(text)
		turn.mu.Unlock()
		w.emit(protocol.EventMessageDelta, turn.turnID, msgID, map[string]any{
			"delta": text,
			"text":  text,
		})

	case "agent_thought_chunk":
		text := extractACPContentText(upd["content"])
		if text == "" {
			return
		}
		msgID := firstNonEmpty(firstString(upd, "messageId"), "rsn_"+turn.turnID)
		turn.mu.Lock()
		b := turn.streamedThink[msgID]
		if b == nil {
			b = &strings.Builder{}
			turn.streamedThink[msgID] = b
		}
		b.WriteString(text)
		turn.mu.Unlock()
		w.emit(protocol.EventReasoningDelta, turn.turnID, msgID, map[string]any{
			"delta": text,
			"text":  text,
		})

	case "tool_call", "tool_call_update":
		w.handleACPToolUpdate(turn, params.SessionID, upd)

	case "usage_update":
		used := int64FromMap(upd, "used")
		size := int64FromMap(upd, "size")
		var cost float64
		if costObj, ok := upd["cost"].(map[string]any); ok {
			cost = float64FromMap(costObj, "amount")
		}
		turn.mu.Lock()
		if used > 0 {
			turn.lastUsageUsed = used
		}
		if size > 0 {
			turn.lastUsageSize = size
		}
		if cost > 0 {
			turn.lastUsageCost = cost
		}
		turn.mu.Unlock()
	}
}

func (w *openCodeWorker) flushStreamedMessages(turn *openCodeTurnState) {
	turn.mu.Lock()
	texts := make(map[string]string, len(turn.streamedText))
	for id, sb := range turn.streamedText {
		if sb != nil {
			texts[id] = sb.String()
		}
	}
	thinks := make(map[string]string, len(turn.streamedThink))
	for id, sb := range turn.streamedThink {
		if sb != nil {
			thinks[id] = sb.String()
		}
	}
	turn.streamedText = make(map[string]*strings.Builder)
	turn.streamedThink = make(map[string]*strings.Builder)
	turn.mu.Unlock()

	for id, txt := range thinks {
		if txt != "" {
			w.emit(protocol.EventReasoningCompleted, turn.turnID, id, map[string]any{"text": txt})
		}
	}
	for id, txt := range texts {
		if txt != "" {
			w.emit(protocol.EventMessageCompleted, turn.turnID, id, map[string]any{
				"text":     txt,
				"model_id": turn.effectiveModel,
			})
		}
	}
}

func extractOpenCodeExitCode(rawOutput any) (int64, bool) {
	ro, ok := rawOutput.(map[string]any)
	if !ok || ro == nil {
		return 0, false
	}
	if md, ok := ro["metadata"].(map[string]any); ok && md != nil {
		for _, key := range []string{"exit", "exitCode", "exit_code"} {
			if val, exists := md[key]; exists && val != nil {
				return int64FromMap(md, key), true
			}
		}
	}
	for _, key := range []string{"exit", "exitCode", "exit_code"} {
		if val, exists := ro[key]; exists && val != nil {
			return int64FromMap(ro, key), true
		}
	}
	return 0, false
}

func extractOpenCodeChildSessionID(upd map[string]any) string {
	if upd == nil {
		return ""
	}
	for _, key := range []string{"childSessionId", "childSessionID", "child_session_id"} {
		if s := firstString(upd, key); strings.HasPrefix(s, "ses_") {
			return s
		}
	}
	if ro, ok := upd["rawOutput"].(map[string]any); ok && ro != nil {
		for _, key := range []string{"sessionID", "sessionId", "session_id"} {
			if s := firstString(ro, key); strings.HasPrefix(s, "ses_") {
				return s
			}
		}
		if md, ok := ro["metadata"].(map[string]any); ok && md != nil {
			for _, key := range []string{"sessionID", "sessionId", "session_id"} {
				if s := firstString(md, key); strings.HasPrefix(s, "ses_") {
					return s
				}
			}
		}
	}
	if md, ok := upd["metadata"].(map[string]any); ok && md != nil {
		for _, key := range []string{"sessionID", "sessionId", "session_id"} {
			if s := firstString(md, key); strings.HasPrefix(s, "ses_") {
				return s
			}
		}
	}
	return ""
}

func (t *openCodeTurnState) markToolCompletedLocked(callID string) {
	if callID == "" {
		return
	}
	if t.completedTools == nil || len(t.completedTools) > 1024 {
		t.completedTools = make(map[string]bool)
	}
	t.completedTools[callID] = true
}

func (w *openCodeWorker) emitOpenCodeMetaDone(turn *openCodeTurnState, callID string, meta *openCodeToolMeta, status string, isErr bool) {
	if meta == nil || meta.isPlanTool || !meta.emitted {
		return
	}
	normStatus := normalizeTerminalToolStatus(status, isErr)
	durationMs := int64(0)
	if !meta.startedAt.IsZero() {
		durationMs = time.Since(meta.startedAt).Milliseconds()
	}
	if meta.isSubagent {
		now := time.Now().UnixMilli()
		evType := protocol.EventAgentCompleted
		if isErr || normStatus != "completed" {
			evType = protocol.EventAgentFailed
		}
		payload := map[string]any{
			"agent_id":        callID,
			"session_id":      w.cfg.SessionID,
			"turn_id":         turn.turnID,
			"parent_agent_id": "agent_main",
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
		w.emit(evType, turn.turnID, callID, payload)
		return
	}
	kind := meta.kind
	if kind == "" {
		kind = "tool"
	}
	payload := map[string]any{
		"call_id":     callID,
		"kind":        kind,
		"name":        firstNonEmpty(meta.name, kind),
		"status":      normStatus,
		"is_error":    isErr,
		"duration_ms": durationMs,
	}
	if meta.parentAgentID != "" {
		payload["agent_id"] = meta.parentAgentID
		payload["parent_agent_id"] = meta.parentAgentID
	}
	w.emit(protocol.EventToolCompleted, turn.turnID, callID, payload)
}

func (w *openCodeWorker) flushChildTools(turn *openCodeTurnState, parentCallID, status string, isErr bool) {
	if turn == nil || parentCallID == "" {
		return
	}
	type entry struct {
		id   string
		meta *openCodeToolMeta
	}
	var children []entry
	turn.mu.Lock()
	for id, meta := range turn.activeTools {
		if meta != nil && meta.parentAgentID == parentCallID {
			children = append(children, entry{id: id, meta: meta})
			delete(turn.activeTools, id)
			turn.markToolCompletedLocked(id)
		}
	}
	turn.mu.Unlock()

	sort.Slice(children, func(i, j int) bool {
		if !children[i].meta.startedAt.Equal(children[j].meta.startedAt) {
			return children[i].meta.startedAt.Before(children[j].meta.startedAt)
		}
		return children[i].id < children[j].id
	})
	for _, ch := range children {
		if ch.meta.isSubagent {
			w.flushChildTools(turn, ch.id, status, isErr)
		}
		w.emitOpenCodeMetaDone(turn, ch.id, ch.meta, status, isErr)
	}
}

func (w *openCodeWorker) flushActiveTools(turn *openCodeTurnState, terminalStatus string, isErr bool) {
	if turn == nil {
		return
	}
	type entry struct {
		id   string
		meta *openCodeToolMeta
	}
	var tools, agents []entry
	turn.mu.Lock()
	for id, meta := range turn.activeTools {
		delete(turn.activeTools, id)
		turn.markToolCompletedLocked(id)
		if meta == nil || meta.isPlanTool || !meta.emitted {
			continue
		}
		if meta.isSubagent {
			agents = append(agents, entry{id: id, meta: meta})
		} else {
			tools = append(tools, entry{id: id, meta: meta})
		}
	}
	turn.mu.Unlock()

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
		w.emitOpenCodeMetaDone(turn, item.id, item.meta, terminalStatus, isErr)
	}
	for _, item := range agents {
		w.emitOpenCodeMetaDone(turn, item.id, item.meta, terminalStatus, isErr)
	}
}

func (w *openCodeWorker) handleACPToolUpdate(turn *openCodeTurnState, eventSessionID string, upd map[string]any) {
	callID := firstString(upd, "toolCallId", "callId", "call_id", "tool_call_id", "id")
	if callID == "" {
		callID = "tool_" + uuid.NewString()
	}
	status := strings.ToLower(strings.TrimSpace(firstString(upd, "status")))
	if status == "" {
		if ro, ok := upd["rawOutput"].(map[string]any); ok {
			status = strings.ToLower(strings.TrimSpace(firstString(ro, "status")))
		}
	}
	toolName := firstString(upd, "name")
	rawTitle := firstString(upd, "title")
	rawKind := strings.ToLower(firstString(upd, "kind"))
	input, _ := upd["rawInput"].(map[string]any)

	var childCallPrefix string
	if idx := strings.IndexByte(callID, ':'); idx > 0 && strings.HasPrefix(callID[:idx], "ses_") {
		childCallPrefix = callID[:idx]
	}
	childSID := extractOpenCodeChildSessionID(upd)

	turn.mu.Lock()
	if turn.completedTools != nil && turn.completedTools[callID] {
		turn.mu.Unlock()
		return
	}
	if turn.activeTools == nil {
		turn.activeTools = make(map[string]*openCodeToolMeta)
	}
	meta := turn.activeTools[callID]
	if meta == nil {
		meta = &openCodeToolMeta{startedAt: time.Now()}
		turn.activeTools[callID] = meta
	}
	if toolName != "" {
		meta.name = toolName
	}
	if rawTitle != "" {
		meta.title = rawTitle
	}
	if len(input) > 0 {
		meta.rawInput = input
	}
	if meta.parentAgentID == "" {
		if childCallPrefix != "" {
			if parentID := turn.childSessionToAgentID[childCallPrefix]; parentID != "" {
				meta.parentAgentID = parentID
			}
		} else if eventSessionID != "" {
			if parentID := turn.childSessionToAgentID[eventSessionID]; parentID != "" {
				meta.parentAgentID = parentID
			}
		}
	}
	ln := strings.ToLower(strings.TrimSpace(meta.name))
	if ln == "subagent" || ln == "task" {
		meta.isSubagent = true
		if childSID != "" {
			meta.childSessionID = childSID
			if turn.childSessionToAgentID == nil {
				turn.childSessionToAgentID = make(map[string]string)
			}
			turn.childSessionToAgentID[childSID] = callID
		}
		if meta.agentName == "" {
			meta.agentName = firstNonEmpty(firstString(meta.rawInput, "name", "subagent_type", "agent", "description"), meta.title, "Sub-Agent")
		}
		if meta.agentRole == "" {
			meta.agentRole = firstNonEmpty(firstString(meta.rawInput, "subagent_type", "agent", "role"), "helper")
		}
		if meta.prompt == "" {
			meta.prompt = firstString(meta.rawInput, "prompt", "task", "description")
		}
		if meta.summary == "" {
			meta.summary = firstNonEmpty(firstString(meta.rawInput, "description", "task", "prompt"), meta.title)
		}
		if meta.model == "" {
			meta.model = firstString(meta.rawInput, "model")
		}
	}
	if ln == "todowrite" {
		if rawTodos, hasTodos := meta.rawInput["todos"].([]any); hasTodos {
			meta.isPlanTool = true
			if !meta.planSent {
				meta.planSent = true
				steps := normalizeClaudeTodoSteps(rawTodos)
				turn.mu.Unlock()
				w.emit(protocol.EventPlanUpdated, turn.turnID, callID, map[string]any{
					"steps": steps,
				})
				return
			}
		}
	}

	kind, title, argsPreview, riskLevel := classifyOpenCodeTool(meta.name, rawKind, meta.title, meta.rawInput, w.effectiveWorkDir())
	meta.kind = kind

	isTerminal := isTerminalToolStatus(status)
	isActiveStatus := status == "in_progress" || status == "inprogress" || status == "running" || status == "started" || status == "active" || status == "executing"
	deferBareShell := (ln == "shell" || ln == "bash") && !isTerminal && firstString(meta.rawInput, "command") == ""
	shouldEmitStart := !meta.emitted && !meta.isPlanTool && !deferBareShell && (isActiveStatus || isTerminal || len(meta.rawInput) > 0)
	if shouldEmitStart {
		meta.emitted = true
	}
	shouldEmitSpawn := meta.isSubagent && shouldEmitStart && !meta.spawned
	if shouldEmitSpawn {
		meta.spawned = true
	}

	extractedDiffs := extractOpenCodeDiffEntries(meta.name, meta.rawInput, upd["content"], upd["rawOutput"], w.effectiveWorkDir())
	if len(extractedDiffs) > 0 {
		meta.pendingDiffs = extractedDiffs
	}
	parentAgentID := meta.parentAgentID
	isSubagent := meta.isSubagent
	isPlanTool := meta.isPlanTool
	agentName := meta.agentName
	agentRole := meta.agentRole
	agentPrompt := meta.prompt
	agentSummary := meta.summary
	agentModel := meta.model
	resolvedName := firstNonEmpty(meta.name, kind)
	turn.mu.Unlock()

	if shouldEmitSpawn {
		now := time.Now().UnixMilli()
		payload := map[string]any{
			"agent_id":        callID,
			"session_id":      w.cfg.SessionID,
			"turn_id":         turn.turnID,
			"parent_agent_id": "agent_main",
			"name":            agentName,
			"role":            agentRole,
			"status":          "running",
			"task_summary":    agentSummary,
			"prompt":          agentPrompt,
			"current_action":  "running",
			"started_at":      now,
			"updated_at":      now,
		}
		if agentModel != "" {
			payload["model_ref"] = agentModel
			payload["model"] = agentModel
		}
		w.emit(protocol.EventAgentSpawned, turn.turnID, callID, payload)
	} else if shouldEmitStart && !isSubagent {
		payload := map[string]any{
			"call_id":      callID,
			"kind":         kind,
			"name":         resolvedName,
			"title":        title,
			"args_preview": argsPreview,
			"risk_level":   riskLevel,
		}
		if len(meta.rawInput) > 0 {
			payload["args"] = meta.rawInput
		}
		if parentAgentID != "" {
			payload["agent_id"] = parentAgentID
			payload["parent_agent_id"] = parentAgentID
		}
		w.emit(protocol.EventToolStarted, turn.turnID, callID, payload)
	}

	if !isTerminal {
		return
	}

	turn.mu.Lock()
	durationMs := time.Since(meta.startedAt).Milliseconds()
	pendingDiffs := meta.pendingDiffs
	diffSent := meta.diffSent
	if !isSubagent && !isPlanTool {
		meta.diffSent = true
	}
	delete(turn.activeTools, callID)
	turn.markToolCompletedLocked(callID)
	turn.mu.Unlock()

	exitCode, hasExitCode := extractOpenCodeExitCode(upd["rawOutput"])
	isErr := isToolFailureStatus(status) || (hasExitCode && exitCode != 0)
	finalStatus := normalizeTerminalToolStatus(status, isErr)
	outText := extractACPContentListText(upd["content"])
	if outText == "" {
		if ro, ok := upd["rawOutput"].(map[string]any); ok {
			outText = firstString(ro, "error", "output", "text")
		}
	}
	output, truncated := truncateRunes(outText, opencodeMaxToolOutRunes)

	if isPlanTool {
		return
	}

	if isSubagent {
		w.flushChildTools(turn, callID, finalStatus, isErr || finalStatus != "completed")
		now := time.Now().UnixMilli()
		evType := protocol.EventAgentCompleted
		if isErr || finalStatus != "completed" {
			evType = protocol.EventAgentFailed
		}
		payload := map[string]any{
			"agent_id":        callID,
			"session_id":      w.cfg.SessionID,
			"turn_id":         turn.turnID,
			"parent_agent_id": "agent_main",
			"name":            agentName,
			"role":            agentRole,
			"status":          finalStatus,
			"task_summary":    agentSummary,
			"prompt":          agentPrompt,
			"current_action":  finalStatus,
			"output_preview":  output,
			"updated_at":      now,
			"completed_at":    now,
		}
		if agentModel != "" {
			payload["model_ref"] = agentModel
			payload["model"] = agentModel
		}
		w.emit(evType, turn.turnID, callID, payload)
		return
	}

	if !isErr && finalStatus == "completed" && !diffSent && len(pendingDiffs) > 0 {
		w.emit(protocol.EventFileDiffUpdated, turn.turnID, callID, map[string]any{
			"files": pendingDiffs,
		})
	}

	if output != "" {
		streamName := "stdout"
		if isErr {
			streamName = "stderr"
		}
		deltaPayload := map[string]any{
			"call_id":   callID,
			"stream":    streamName,
			"delta":     output,
			"truncated": truncated,
		}
		if parentAgentID != "" {
			deltaPayload["agent_id"] = parentAgentID
			deltaPayload["parent_agent_id"] = parentAgentID
		}
		w.emit(protocol.EventToolOutputDelta, turn.turnID, callID, deltaPayload)
	}
	completedPayload := map[string]any{
		"call_id":     callID,
		"kind":        kind,
		"name":        resolvedName,
		"status":      finalStatus,
		"is_error":    isErr,
		"duration_ms": durationMs,
		"truncated":   truncated,
	}
	if hasExitCode {
		completedPayload["exit_code"] = exitCode
	}
	if parentAgentID != "" {
		completedPayload["agent_id"] = parentAgentID
		completedPayload["parent_agent_id"] = parentAgentID
	}
	// On error, output was already emitted via tool.output_delta(stream="stderr").
	// Omit duplicating identical text in tool.completed.output.
	if !isErr {
		completedPayload["output"] = output
	}
	w.emit(protocol.EventToolCompleted, turn.turnID, callID, completedPayload)
}

func (w *openCodeWorker) handleACPServerRequest(client *openCodeACPClient, msg openCodeRPCMessage) {
	if msg.Method != "session/request_permission" {
		_ = client.replyResult(msg.ID, map[string]any{"outcome": map[string]any{"outcome": "cancelled"}})
		return
	}

	var params struct {
		SessionID string         `json:"sessionId"`
		ToolCall  map[string]any `json:"toolCall"`
		Options   []struct {
			OptionID string `json:"optionId"`
			Kind     string `json:"kind"`
			Name     string `json:"name"`
		} `json:"options"`
	}
	if err := json.Unmarshal(msg.Params, &params); err != nil {
		_ = client.replyResult(msg.ID, map[string]any{"outcome": map[string]any{"outcome": "cancelled"}})
		return
	}

	pickOption := func(kinds ...string) string {
		for _, want := range kinds {
			for _, o := range params.Options {
				if strings.EqualFold(o.Kind, want) {
					return o.OptionID
				}
			}
		}
		for _, want := range kinds {
			for _, o := range params.Options {
				if strings.Contains(strings.ToLower(o.OptionID), strings.Split(want, "_")[0]) {
					return o.OptionID
				}
			}
		}
		if len(params.Options) > 0 {
			return params.Options[0].OptionID
		}
		return "once"
	}

	w.mu.Lock()
	turn := w.activeTurn
	w.mu.Unlock()
	if turn == nil || (client != nil && client.suppressUpdates.Load()) {
		_ = client.replyResult(msg.ID, map[string]any{"outcome": map[string]any{"outcome": "cancelled"}})
		return
	}

	toolName := firstString(params.ToolCall, "name", "title")
	rawKind := strings.ToLower(firstString(params.ToolCall, "kind"))
	input, _ := params.ToolCall["rawInput"].(map[string]any)
	kind, title, argsPreview, riskLevel := classifyOpenCodeTool(toolName, rawKind, firstString(params.ToolCall, "title"), input, w.effectiveWorkDir())

	// Stash diff entries on activeTools so file.diff_updated only fires after tool success (!isErr).
	diffPreview := ""
	if files := extractOpenCodeDiffEntries(toolName, input, params.ToolCall["content"], nil, w.effectiveWorkDir()); len(files) > 0 {
		diffPreview, _ = files[0]["raw_diff"].(string)
		if callID := firstString(params.ToolCall, "toolCallId"); callID != "" {
			turn.mu.Lock()
			meta := turn.activeTools[callID]
			if meta == nil {
				meta = &openCodeToolMeta{startedAt: time.Now()}
				turn.activeTools[callID] = meta
			}
			if meta.name == "" && toolName != "" {
				meta.name = toolName
			}
			if len(input) > 0 && len(meta.rawInput) == 0 {
				meta.rawInput = input
			}
			meta.pendingDiffs = files
			turn.mu.Unlock()
		}
	}

	var questions []map[string]any
	if kind == "user_input" {
		questions = extractOpenCodeQuestions(params.ToolCall, input, title)
	}

	curPolicy := turn.getPolicy()
	if kind != "user_input" {
		switch curPolicy {
		case "full_bypass":
			optID := pickOption("allow_always", "allow_once")
			_ = client.replyResult(msg.ID, map[string]any{"outcome": map[string]any{"outcome": "selected", "optionId": optID}})
			w.emit(protocol.EventApprovalResolved, turn.turnID, "", map[string]any{
				"approval_id": "auto_" + uuid.NewString(),
				"kind":        kind,
				"method":      "session/request_permission",
				"risk_level":  riskLevel,
				"decision":    "allow_session",
				"resolved_by": "policy_auto",
			})
			return
		case "plan":
			if sandbox.RiskLevel(riskLevel) == sandbox.RiskL0 {
				optID := pickOption("allow_once", "allow_always")
				_ = client.replyResult(msg.ID, map[string]any{"outcome": map[string]any{"outcome": "selected", "optionId": optID}})
				w.emit(protocol.EventApprovalResolved, turn.turnID, "", map[string]any{
					"approval_id": "auto_" + uuid.NewString(),
					"kind":        kind,
					"method":      "session/request_permission",
					"risk_level":  riskLevel,
					"decision":    "allow_once",
					"resolved_by": "policy_auto",
				})
				return
			}
			optID := pickOption("reject_once", "reject_always")
			_ = client.replyResult(msg.ID, map[string]any{"outcome": map[string]any{"outcome": "selected", "optionId": optID}})
			w.emit(protocol.EventApprovalResolved, turn.turnID, "", map[string]any{
				"approval_id": "plan_" + uuid.NewString(),
				"kind":        kind,
				"method":      "session/request_permission",
				"risk_level":  riskLevel,
				"decision":    "deny",
				"resolved_by": "policy_plan",
			})
			return
		case "sandbox_auto", "ask":
			if sandbox.ShouldAutoApprove(curPolicy, sandbox.RiskLevel(riskLevel)) {
				optID := pickOption("allow_once", "allow_always")
				_ = client.replyResult(msg.ID, map[string]any{"outcome": map[string]any{"outcome": "selected", "optionId": optID}})
				w.emit(protocol.EventApprovalResolved, turn.turnID, "", map[string]any{
					"approval_id": "auto_" + uuid.NewString(),
					"kind":        kind,
					"method":      "session/request_permission",
					"risk_level":  riskLevel,
					"decision":    "allow_once",
					"resolved_by": "policy_auto",
				})
				return
			}
		}
	}

	toolKey := strings.ToLower(firstNonEmpty(toolName, kind))
	if kind != "user_input" && sandbox.RiskLevel(riskLevel) != sandbox.RiskL3 {
		w.apprMu.Lock()
		maxAllowed, hasAllow := w.allowedTools[toolKey]
		w.apprMu.Unlock()
		if hasAllow && sandboxRiskRank(sandbox.RiskLevel(riskLevel)) <= sandboxRiskRank(maxAllowed) {
			optID := pickOption("allow_once", "allow_always")
			_ = client.replyResult(msg.ID, map[string]any{"outcome": map[string]any{"outcome": "selected", "optionId": optID}})
			w.emit(protocol.EventApprovalResolved, turn.turnID, "", map[string]any{
				"approval_id": "auto_" + uuid.NewString(),
				"kind":        kind,
				"method":      "session/request_permission",
				"risk_level":  riskLevel,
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
	pending := &openCodePendingApproval{
		approvalID: approvalID,
		turnID:     turn.turnID,
		toolKey:    toolKey,
		ch:         make(chan openCodeApprovalOutcome, 1),
	}
	w.apprMu.Lock()
	w.pendingApprovals[approvalID] = pending
	w.apprMu.Unlock()
	defer w.deletePendingApproval(approvalID)

	expiresAt := time.Now().Add(approvalTimeout).UnixMilli()
	notice := ApprovalNotice{
		ApprovalID:  approvalID,
		SessionID:   w.cfg.SessionID,
		TurnID:      turn.turnID,
		RPCID:       strings.TrimSpace(string(msg.ID)),
		Kind:        kind,
		Method:      "session/request_permission",
		Title:       title,
		Command:     argsPreview,
		DiffPreview: diffPreview,
		RiskLevel:   riskLevel,
		Questions:   questions,
		RawParams:   params.ToolCall,
		ExpiresAt:   expiresAt,
	}
	if w.cb.OnApprovalRequest != nil {
		w.cb.OnApprovalRequest(notice)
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
			"method":       notice.Method,
			"title":        title,
			"command":      argsPreview,
			"diff_preview": diffPreview,
			"risk_level":   riskLevel,
			"expires_at":   expiresAt,
		}
		if len(questions) > 0 {
			evPayload["questions"] = questions
		}
		w.emit(protocol.EventApprovalRequested, turn.turnID, "", evPayload)
	}

	timeout := time.NewTimer(approvalTimeout)
	defer timeout.Stop()

	var (
		out        openCodeApprovalOutcome
		resolvedBy string
	)
	select {
	case out = <-pending.ch:
	case <-turn.done:
		w.deletePendingApproval(approvalID)
		if !pending.deliver(openCodeApprovalOutcome{decision: "deny", cancelled: true}) {
			out = <-pending.ch
			break
		}
		out = <-pending.ch
		w.mu.Lock()
		interrupted := turn.interrupted
		w.mu.Unlock()
		resolvedBy = "turn_ended"
		if interrupted {
			resolvedBy = "turn_interrupted"
		}
	case <-timeout.C:
		w.deletePendingApproval(approvalID)
		if !pending.deliver(openCodeApprovalOutcome{decision: "deny", cancelled: true}) {
			out = <-pending.ch
			break
		}
		out = <-pending.ch
		resolvedBy = "timeout"
	}
	if resolvedBy != "" {
		w.notifyPendingApprovalResolved(pending, "deny", resolvedBy)
	} else if out.cancelled {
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

	if out.cancelled {
		_ = client.replyResult(msg.ID, map[string]any{"outcome": map[string]any{"outcome": "cancelled"}})
		return
	}
	dec := strings.ToLower(strings.TrimSpace(out.decision))
	switch dec {
	case "allow_session", "allow_rule", "acceptforsession", "allow_always", "always":
		if kind != "user_input" && sandbox.RiskLevel(riskLevel) != sandbox.RiskL3 {
			rl := sandbox.RiskLevel(riskLevel)
			w.apprMu.Lock()
			if w.allowedTools == nil {
				w.allowedTools = make(map[string]sandbox.RiskLevel)
			}
			prev, exists := w.allowedTools[toolKey]
			if !exists || sandboxRiskRank(rl) > sandboxRiskRank(prev) {
				w.allowedTools[toolKey] = rl
			}
			w.apprMu.Unlock()
		}
		optID := pickOption("allow_always", "allow_once")
		outcome := map[string]any{"outcome": "selected", "optionId": optID}
		if steer := strings.TrimSpace(out.steerText); steer != "" {
			outcome["message"] = steer
		}
		_ = client.replyResult(msg.ID, map[string]any{"outcome": outcome})
	case "allow", "accept", "approve", "allow_once", "once":
		optID := pickOption("allow_once", "allow_always")
		outcome := map[string]any{"outcome": "selected", "optionId": optID}
		result := map[string]any{"outcome": outcome}
		if kind == "user_input" && len(out.answers) > 0 {
			flat := make(map[string]string, len(out.answers))
			for k, vals := range out.answers {
				flat[k] = strings.Join(vals, ", ")
			}
			outcome["answers"] = flat
			result["answers"] = flat
		}
		if steer := strings.TrimSpace(out.steerText); steer != "" {
			outcome["message"] = steer
		}
		_ = client.replyResult(msg.ID, result)
	default:
		optID := pickOption("reject_once", "reject_always")
		outcome := map[string]any{"outcome": "selected", "optionId": optID}
		if steer := strings.TrimSpace(out.steerText); steer != "" {
			outcome["message"] = steer
			outcome["reason"] = steer
		}
		_ = client.replyResult(msg.ID, map[string]any{"outcome": outcome})
	}
}

func extractOpenCodeQuestions(toolCall, input map[string]any, title string) []map[string]any {
	if input != nil {
		if qs := normalizeClaudeQuestions(input["questions"]); len(qs) > 0 {
			return qs
		}
		if qStr := strings.TrimSpace(firstString(input, "question", "prompt", "message")); qStr != "" {
			q := map[string]any{
				"id":       "q_1",
				"question": qStr,
				"isOther":  true,
			}
			if hdr := strings.TrimSpace(firstString(input, "header", "title")); hdr != "" {
				q["header"] = hdr
			}
			if opts, ok := input["options"]; ok {
				q["options"] = opts
			}
			if ms, ok := input["multiSelect"]; ok {
				q["multiSelect"] = ms
			} else if ms, ok := input["multi_select"]; ok {
				q["multi_select"] = ms
			}
			return normalizeClaudeQuestions([]any{q})
		}
	}
	if toolCall != nil {
		if qs := normalizeClaudeQuestions(toolCall["questions"]); len(qs) > 0 {
			return qs
		}
	}
	qText := strings.TrimSpace(title)
	if qText == "" {
		qText = "OpenCode requested user input"
	}
	return normalizeClaudeQuestions([]any{
		map[string]any{
			"id":       "q_1",
			"question": qText,
			"isOther":  true,
		},
	})
}

func (w *openCodeWorker) launchRunJSONTurn(
	ctx context.Context,
	turn *openCodeTurnState,
	req TurnRequest,
	opts openCodeTurnOptions,
	effectiveModel string,
	effectivePolicy string,
	effectiveEffort string,
	ultraCodeMode bool,
) error {
	w.fileMu.Lock()
	cfgPath, err := writeOpenCodeRuntimeFilesWithUltra(w.cfg, w.opencodeHome, effectiveModel, effectivePolicy, ultraCodeMode)
	w.fileMu.Unlock()
	if err != nil {
		return err
	}
	w.mu.Lock()
	w.configPath = cfgPath
	resumeID := w.opencodeSessionID
	forkFrom := w.pendingForkFrom
	w.mu.Unlock()

	args, cleanupFiles := buildOpenCodeRunArgs(req, effectiveModel, effectivePolicy, effectiveEffort, resumeID, forkFrom, filepath.Join(w.opencodeHome, "cache", "inputs"))
	var runCtx context.Context
	var cancel context.CancelFunc
	if opts.timeout > 0 {
		runCtx, cancel = context.WithTimeout(context.Background(), opts.timeout)
	} else {
		runCtx, cancel = context.WithCancel(context.Background())
	}
	turn.cancel = cancel

	cmd := exec.CommandContext(runCtx, w.opencodeBin, args...)
	if wd := w.effectiveWorkDir(); wd != "" {
		cmd.Dir = wd
	}
	cmd.Env = BuildOpenCodeSubprocessEnv(w.cfg, w.opencodeHome, w.stateDir)
	sandbox.ConfigureProcessGroup(cmd)
	cmd.Cancel = func() error {
		if cmd.Process != nil {
			return sandbox.KillProcessGroup(cmd.Process.Pid, 500*time.Millisecond)
		}
		return nil
	}
	cmd.WaitDelay = 1 * time.Second

	stdoutPipe, err := cmd.StdoutPipe()
	if err != nil {
		cancel()
		cleanupFiles()
		return err
	}
	stderrPipe, err := cmd.StderrPipe()
	if err != nil {
		_ = stdoutPipe.Close()
		cancel()
		cleanupFiles()
		return err
	}
	if err := cmd.Start(); err != nil {
		_ = stdoutPipe.Close()
		_ = stderrPipe.Close()
		cancel()
		cleanupFiles()
		return fmt.Errorf("start opencode run: %w", err)
	}
	turn.runCmd = cmd

	startedPayload := map[string]any{"prompt": req.Prompt}
	if req.ClientMsgID != "" {
		startedPayload["client_msg_id"] = req.ClientMsgID
	}
	if len(req.Images) > 0 {
		startedPayload["attachments"] = req.Images
	}
	w.emit(protocol.EventTurnStarted, turn.turnID, "", startedPayload)

	go w.consumeRunJSONStream(turn, opts, effectiveModel, stdoutPipe, stderrPipe, cleanupFiles)
	return nil
}

func buildOpenCodeRunArgs(req TurnRequest, effectiveModel, effectivePolicy, effectiveEffort, resumeID, forkFrom, tempImgDir string) (args []string, cleanup func()) {
	var tmpFiles []string
	cleanup = func() {
		for _, p := range tmpFiles {
			_ = os.Remove(p)
		}
	}

	modelArg := opencodeProviderName + "/" + effectiveModel
	if mappedEffort := mapOpenCodeEffort(effectiveEffort); mappedEffort != "" && mappedEffort != "default" {
		modelArg += "#" + mappedEffort
	}
	args = []string{
		"run",
		"--standalone",
		"--format", "json",
		"--thinking",
		"--model", modelArg,
	}
	if effectivePolicy == "plan" {
		args = append(args, "--agent", "plan")
	} else {
		// A resumed session may still have the plan agent selected. --auto
		// would also approve actions that require an explicit user decision.
		args = append(args, "--agent", "build")
		if effectivePolicy == "full_bypass" {
			args = append(args, "--auto")
		}
	}
	if forkFrom != "" && !strings.HasPrefix(forkFrom, "ses_pending_") {
		args = append(args, "--session", forkFrom, "--fork")
	} else if resumeID != "" && !strings.HasPrefix(resumeID, "ses_pending_") {
		args = append(args, "--session", resumeID)
	}

	for _, img := range req.Images {
		p, isTmp := materializeImageFile(img, tempImgDir)
		if p != "" {
			args = append(args, "--file", p)
			if isTmp {
				tmpFiles = append(tmpFiles, p)
			}
		}
	}
	args = append(args, "--", req.Prompt)
	return args, cleanup
}

func (w *openCodeWorker) consumeRunJSONStream(turn *openCodeTurnState, opts openCodeTurnOptions, effectiveModel string, stdout, stderr io.ReadCloser, cleanup func()) {
	defer close(turn.finished)
	defer turn.closeDone()
	defer turn.cancel()
	defer cleanup()
	defer w.clearActiveTurn(turn)

	var restoreOnce sync.Once
	restoreEphemeral := func() {
		if opts.ephemeralPolicy {
			restoreOnce.Do(w.restoreEphemeralPolicyFiles)
		}
	}
	defer restoreEphemeral()

	stderrBuf := &boundedBuffer{max: opencodeMaxStderrBytes}
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		_, _ = io.Copy(stderrBuf, stderr)
	}()

	sawError := false
	errMsg := ""

	sc := bufio.NewScanner(stdout)
	sc.Buffer(make([]byte, 0, 64*1024), opencodeMaxScanLineBytes)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" {
			continue
		}
		var ev map[string]any
		if err := json.Unmarshal([]byte(line), &ev); err != nil {
			continue
		}
		if sid := firstString(ev, "sessionID", "session_id"); strings.HasPrefix(sid, "ses_") {
			w.recordSessionID(sid)
		}

		evType := strings.ToLower(firstString(ev, "type"))
		if title := extractOpenCodeCLISessionTitle(ev, evType); title != "" {
			w.mu.Lock()
			changed := w.sessionTitle != title
			w.sessionTitle = title
			w.mu.Unlock()
			if changed && !IsGenericEngineTitle(title) && w.cb.OnTitleUpdated != nil {
				w.cb.OnTitleUpdated(title)
			}
		}
		part, _ := ev["part"].(map[string]any)
		if part != nil {
			if sid := firstString(part, "sessionID", "session_id"); strings.HasPrefix(sid, "ses_") {
				w.recordSessionID(sid)
			}
		}

		switch evType {
		case "text":
			txt := firstString(part, "text")
			if txt == "" {
				txt = firstString(ev, "text")
			}
			if txt == "" {
				continue
			}
			itemID := firstNonEmpty(firstString(part, "id", "partID"), "msg_"+uuid.NewString())
			w.emit(protocol.EventMessageDelta, turn.turnID, itemID, map[string]any{
				"delta": txt,
				"text":  txt,
			})
			w.emit(protocol.EventMessageCompleted, turn.turnID, itemID, map[string]any{
				"text":     txt,
				"model_id": effectiveModel,
			})

		case "reasoning", "thinking":
			txt := firstString(part, "text", "thinking")
			if txt == "" {
				txt = firstString(ev, "text")
			}
			if txt == "" {
				continue
			}
			itemID := firstNonEmpty(firstString(part, "id", "partID"), "rsn_"+uuid.NewString())
			w.emit(protocol.EventReasoningDelta, turn.turnID, itemID, map[string]any{
				"delta": txt,
				"text":  txt,
			})
			w.emit(protocol.EventReasoningCompleted, turn.turnID, itemID, map[string]any{
				"text": txt,
			})

		case "tool_use":
			w.handleRunJSONToolUse(turn, part)

		case "step_finish":
			if part != nil {
				cost := float64FromMap(part, "cost")
				tokens, _ := part["tokens"].(map[string]any)
				inTok := int64FromMap(tokens, "input")
				outTok := int64FromMap(tokens, "output")
				reasonTok := int64FromMap(tokens, "reasoning")
				var cachedTok int64
				if cache, ok := tokens["cache"].(map[string]any); ok {
					cachedTok = int64FromMap(cache, "read") + int64FromMap(cache, "write")
				}
				if inTok > 0 || outTok > 0 || cachedTok > 0 || reasonTok > 0 || cost > 0 {
					w.emitOpenCodeUsage(turn, effectiveModel, inTok, outTok, cachedTok, reasonTok, cost, 0, 0)
				}
			}

		case "error":
			sawError = true
			if eObj, ok := ev["error"].(map[string]any); ok {
				errMsg = firstNonEmpty(firstString(eObj, "message", "error"), compactJSONPreview(eObj, 400))
			} else {
				errMsg = firstNonEmpty(firstString(ev, "error", "message"), "OpenCode run failed")
			}
		}
	}
	wg.Wait()
	waitErr := turn.runCmd.Wait()
	stderrText := strings.TrimSpace(stderrBuf.String())
	restoreEphemeral()

	w.mu.Lock()
	interrupted := turn.interrupted
	interruptEmitted := turn.interruptEmitted
	w.mu.Unlock()
	if interrupted {
		w.flushActiveTools(turn, "cancelled", true)
		w.clearActiveTurn(turn)
		if !interruptEmitted {
			w.mu.Lock()
			turn.interruptEmitted = true
			w.mu.Unlock()
			w.emit(protocol.EventTurnInterrupted, turn.turnID, "", map[string]any{"reason": "user_interrupt"})
		}
		return
	}

	if sawError {
		w.flushActiveTools(turn, "failed", true)
		w.clearActiveTurn(turn)
		if errMsg == "" {
			errMsg = "OpenCode turn failed"
		}
		w.finishTurnError(turn, errMsg)
		return
	}
	if waitErr != nil {
		w.flushActiveTools(turn, "failed", true)
		w.clearActiveTurn(turn)
		msg := waitErr.Error()
		if stderrText != "" {
			msg = tailText(stderrText, 1024)
		}
		w.finishTurnError(turn, msg)
		return
	}
	w.flushActiveTools(turn, "completed", false)
	w.clearActiveTurn(turn)
	if opts.isCompact {
		w.emit(protocol.EventSystemNotice, turn.turnID, "", map[string]any{
			"severity": "info",
			"code":     "context_compacted",
			"message":  "Context compacted.",
		})
	}
	// OpenCode v2.x pitfall: `opencode run --format json` can exit 0 without emitting a
	// final `step_finish` event; always treat exit 0 with no error event as completed.
	w.emit(protocol.EventTurnCompleted, turn.turnID, "", map[string]any{
		"status": "completed",
	})
}

func (w *openCodeWorker) handleRunJSONToolUse(turn *openCodeTurnState, part map[string]any) {
	if part == nil {
		return
	}
	callID := firstNonEmpty(firstString(part, "id", "callID", "call_id", "toolCallId", "tool_call_id", "partID"), "tool_"+uuid.NewString())
	toolName := firstString(part, "tool", "name")
	ln := strings.ToLower(strings.TrimSpace(toolName))
	state, _ := part["state"].(map[string]any)
	status := strings.ToLower(strings.TrimSpace(firstString(state, "status")))
	input, _ := state["input"].(map[string]any)
	rawTitle := firstString(state, "title")

	turn.mu.Lock()
	if turn.completedTools != nil && turn.completedTools[callID] {
		turn.mu.Unlock()
		return
	}
	turn.mu.Unlock()

	if ln == "todowrite" {
		if rawTodos, hasTodos := input["todos"].([]any); hasTodos {
			w.emit(protocol.EventPlanUpdated, turn.turnID, callID, map[string]any{
				"steps": normalizeClaudeTodoSteps(rawTodos),
			})
			return
		}
	}

	var metaRaw any
	if state != nil {
		metaRaw = state["metadata"]
	}
	exitCode, hasExitCode := extractOpenCodeExitCode(metaRaw)
	isErr := isToolFailureStatus(status) || (hasExitCode && exitCode != 0)
	explicitNonTerminal := status != "" && !isTerminalToolStatus(status)
	outText := firstString(state, "output", "error")
	output, truncated := truncateRunes(outText, opencodeMaxToolOutRunes)

	if ln == "subagent" || ln == "task" {
		now := time.Now().UnixMilli()
		name := firstNonEmpty(firstString(input, "name", "subagent_type", "agent", "description"), rawTitle, "Sub-Agent")
		role := firstNonEmpty(firstString(input, "subagent_type", "agent", "role"), "helper")
		prompt := firstString(input, "prompt", "task", "description")
		summary := firstNonEmpty(firstString(input, "description", "task", "prompt"), rawTitle)
		model := firstString(input, "model")

		turn.mu.Lock()
		if turn.activeTools == nil {
			turn.activeTools = make(map[string]*openCodeToolMeta)
		}
		meta := turn.activeTools[callID]
		if meta == nil {
			meta = &openCodeToolMeta{startedAt: time.Now()}
			turn.activeTools[callID] = meta
		}
		meta.name = toolName
		meta.kind = "agent"
		meta.isSubagent = true
		meta.agentName = name
		meta.agentRole = role
		meta.prompt = prompt
		meta.summary = summary
		meta.model = model
		shouldEmitStart := !meta.emitted
		if shouldEmitStart {
			meta.emitted = true
			meta.spawned = true
		}
		if !explicitNonTerminal {
			delete(turn.activeTools, callID)
			turn.markToolCompletedLocked(callID)
		}
		turn.mu.Unlock()

		base := map[string]any{
			"agent_id":        callID,
			"session_id":      w.cfg.SessionID,
			"turn_id":         turn.turnID,
			"parent_agent_id": "agent_main",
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
			base["model_ref"] = model
			base["model"] = model
		}
		if shouldEmitStart {
			w.emit(protocol.EventAgentSpawned, turn.turnID, callID, base)
		}
		if explicitNonTerminal {
			return
		}

		finalStatus := normalizeTerminalToolStatus(status, isErr)
		w.flushChildTools(turn, callID, finalStatus, isErr || finalStatus != "completed")
		donePayload := make(map[string]any, len(base)+2)
		for k, v := range base {
			donePayload[k] = v
		}
		evType := protocol.EventAgentCompleted
		if isErr || finalStatus != "completed" {
			evType = protocol.EventAgentFailed
		}
		donePayload["status"] = finalStatus
		donePayload["current_action"] = finalStatus
		donePayload["output_preview"] = output
		donePayload["completed_at"] = now
		w.emit(evType, turn.turnID, callID, donePayload)
		return
	}

	kind, title, argsPreview, riskLevel := classifyOpenCodeTool(toolName, "", rawTitle, input, w.effectiveWorkDir())
	resolvedName := firstNonEmpty(toolName, kind)

	turn.mu.Lock()
	if turn.activeTools == nil {
		turn.activeTools = make(map[string]*openCodeToolMeta)
	}
	meta := turn.activeTools[callID]
	if meta == nil {
		meta = &openCodeToolMeta{startedAt: time.Now()}
		turn.activeTools[callID] = meta
	}
	meta.name = resolvedName
	meta.kind = kind
	meta.title = title
	if len(input) > 0 {
		meta.rawInput = input
	}
	shouldEmitStart := !meta.emitted
	if shouldEmitStart {
		meta.emitted = true
	}
	startedAt := meta.startedAt
	if !explicitNonTerminal {
		delete(turn.activeTools, callID)
		turn.markToolCompletedLocked(callID)
	}
	turn.mu.Unlock()

	if shouldEmitStart {
		startedPayload := map[string]any{
			"call_id":      callID,
			"kind":         kind,
			"name":         resolvedName,
			"title":        title,
			"args_preview": argsPreview,
			"risk_level":   riskLevel,
		}
		if len(input) > 0 {
			startedPayload["args"] = input
		}
		w.emit(protocol.EventToolStarted, turn.turnID, callID, startedPayload)
	}
	if explicitNonTerminal {
		return
	}

	finalStatus := normalizeTerminalToolStatus(status, isErr)
	if !isErr && finalStatus == "completed" {
		if files := extractOpenCodeDiffEntries(toolName, input, nil, metaRaw, w.effectiveWorkDir()); len(files) > 0 {
			w.emit(protocol.EventFileDiffUpdated, turn.turnID, callID, map[string]any{
				"files": files,
			})
		}
	}

	if output != "" {
		streamName := "stdout"
		if isErr {
			streamName = "stderr"
		}
		w.emit(protocol.EventToolOutputDelta, turn.turnID, callID, map[string]any{
			"call_id":   callID,
			"stream":    streamName,
			"delta":     output,
			"truncated": truncated,
		})
	}

	var durationMs int64
	if tm, ok := state["time"].(map[string]any); ok {
		startMs := int64FromMap(tm, "start")
		endMs := int64FromMap(tm, "end")
		if endMs >= startMs && startMs > 0 {
			durationMs = endMs - startMs
		}
	}
	if durationMs == 0 && !startedAt.IsZero() {
		durationMs = time.Since(startedAt).Milliseconds()
	}
	completedPayload := map[string]any{
		"call_id":     callID,
		"kind":        kind,
		"name":        resolvedName,
		"status":      finalStatus,
		"is_error":    isErr,
		"duration_ms": durationMs,
		"truncated":   truncated,
	}
	if hasExitCode {
		completedPayload["exit_code"] = exitCode
	}
	if !isErr {
		completedPayload["output"] = output
	}
	w.emit(protocol.EventToolCompleted, turn.turnID, callID, completedPayload)
}

func (w *openCodeWorker) emitOpenCodeUsage(turn *openCodeTurnState, effectiveModel string, inTok, outTok, cachedTok, reasonTok int64, totalCost float64, ctxUsed, ctxSize int64) {
	w.mu.Lock()
	turnCost := totalCost
	if totalCost > 0 && w.lastTotalCostUSD > 0 {
		if totalCost >= w.lastTotalCostUSD {
			turnCost = totalCost - w.lastTotalCostUSD
		}
	}
	if totalCost > w.lastTotalCostUSD {
		w.lastTotalCostUSD = totalCost
	}
	w.mu.Unlock()

	payload := map[string]any{
		"source":           "opencode",
		"input_tokens":     inTok,
		"output_tokens":    outTok,
		"cached_tokens":    cachedTok,
		"reasoning_tokens": reasonTok,
		"estimated_usd":    turnCost,
		"total_cost_usd":   totalCost,
		"model_id":         effectiveModel,
		"provider_id":      w.cfg.ProviderID,
	}
	if ctxUsed > 0 {
		payload["context_used"] = ctxUsed
	}
	if ctxSize > 0 {
		payload["context_size"] = ctxSize
	}
	w.emit(protocol.EventUsageMetrics, turn.turnID, "", payload)
}

func (w *openCodeWorker) recordSessionID(sid string) {
	sid = strings.TrimSpace(sid)
	if sid == "" {
		return
	}
	w.mu.Lock()
	changed := w.opencodeSessionID != sid
	w.opencodeSessionID = sid
	w.threadPlaceholder = sid
	w.pendingForkFrom = ""
	w.mu.Unlock()
	if changed {
		w.emit("session.thread_updated", "", "", map[string]any{
			"thread_id": sid,
		})
	}
}

func (w *openCodeWorker) ResolveApproval(ctx context.Context, approvalID, decision, steerText string) error {
	return w.ResolveApprovalWithAnswers(ctx, approvalID, decision, steerText, nil)
}

func (w *openCodeWorker) deletePendingApproval(approvalID string) {
	w.apprMu.Lock()
	delete(w.pendingApprovals, approvalID)
	w.apprMu.Unlock()
}

func (w *openCodeWorker) notifyApprovalResolved(approvalID, turnID, decision, resolvedBy string) {
	if w.cb.OnApprovalResolved != nil {
		w.cb.OnApprovalResolved(approvalID, decision, resolvedBy)
	}
	w.emit(protocol.EventApprovalResolved, turnID, "", map[string]any{
		"approval_id": approvalID,
		"decision":    decision,
		"resolved_by": resolvedBy,
	})
}

func (w *openCodeWorker) notifyPendingApprovalResolved(p *openCodePendingApproval, decision, resolvedBy string) {
	p.notifyOnce.Do(func() {
		w.notifyApprovalResolved(p.approvalID, p.turnID, decision, resolvedBy)
	})
}

func (w *openCodeWorker) CancelPendingApprovals(turnID, reason string) {
	if strings.TrimSpace(reason) == "" {
		reason = "cancelled"
	}
	var targets []*openCodePendingApproval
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
		if p.deliver(openCodeApprovalOutcome{decision: "cancel", cancelled: true, resolvedBy: reason}) {
			w.notifyPendingApprovalResolved(p, "cancel", reason)
		}
	}
}

func (w *openCodeWorker) ResolveApprovalWithAnswers(ctx context.Context, approvalID, decision, steerText string, answers map[string][]string) error {
	return w.ResolveApprovalWithAnswersBy(ctx, approvalID, decision, steerText, answers, "user")
}

func (w *openCodeWorker) ResolveApprovalWithAnswersBy(_ context.Context, approvalID, decision, steerText string, answers map[string][]string, resolvedBy string) error {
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
		return fmt.Errorf("approval %q not pending", approvalID)
	}
	delivered := pending.deliver(openCodeApprovalOutcome{
		decision:   decision,
		steerText:  steerText,
		answers:    answers,
		resolvedBy: resolvedBy,
	})
	if !delivered {
		return fmt.Errorf("approval %q already resolved", approvalID)
	}
	w.notifyPendingApprovalResolved(pending, decision, resolvedBy)
	return nil
}

func (w *openCodeWorker) StartCompact(ctx context.Context) (string, bool, error) {
	w.mu.Lock()
	sid := w.opencodeSessionID
	w.mu.Unlock()
	if sid == "" {
		return "", false, errors.New("no active OpenCode session to compact")
	}
	turn, err := w.startTurnInternal(ctx, TurnRequest{
		Prompt:         "/compact",
		ApprovalPolicy: "plan",
	}, openCodeTurnOptions{
		ephemeralPolicy: true,
		isCompact:       true,
		timeout:         5 * time.Minute,
	})
	if err != nil {
		return "", false, err
	}
	return turn.turnID, true, nil
}

func (w *openCodeWorker) CompactThread(ctx context.Context) error {
	w.mu.Lock()
	sid := w.opencodeSessionID
	w.mu.Unlock()
	if sid == "" {
		return errors.New("no active OpenCode session to compact")
	}
	turn, err := w.startTurnInternal(ctx, TurnRequest{
		Prompt:         "/compact",
		ApprovalPolicy: "plan",
	}, openCodeTurnOptions{
		ephemeralPolicy: true,
		timeout:         5 * time.Minute,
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
	isErr := turn.isError
	errMsg := turn.errMsg
	exitErr := turn.exitErr
	w.mu.Unlock()
	if isErr {
		return errors.New(errMsg)
	}
	return exitErr
}

func (w *openCodeWorker) StartReview(ctx context.Context, instructions, baseBranch string) (string, error) {
	return w.StartReviewWithTarget(ctx, instructions, baseBranch, "")
}

func (w *openCodeWorker) StartReviewWithTarget(ctx context.Context, instructions, baseBranch, commitSHA string) (string, error) {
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
	}, openCodeTurnOptions{
		ephemeralPolicy: true,
	})
	if err != nil {
		return "", err
	}
	return turn.turnID, nil
}

func (w *openCodeWorker) RunShellCommand(ctx context.Context, command string, timeoutMs int64) error {
	_, err := w.runShellCommandExec(ctx, command, timeoutMs)
	return err
}

func (w *openCodeWorker) RunShellCommandDetailed(ctx context.Context, command string, timeoutMs int64) (ShellCommandResult, error) {
	res, err := w.runShellCommandExec(ctx, command, timeoutMs)
	if err != nil {
		if _, isExit := err.(*exec.ExitError); isExit {
			return res, nil
		}
	}
	return res, err
}

func (w *openCodeWorker) runShellCommandExec(ctx context.Context, command string, timeoutMs int64) (ShellCommandResult, error) {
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
	if wd := w.effectiveWorkDir(); wd != "" {
		cmd.Dir = wd
	}
	baseEnv := ScrubSubprocessEnv(os.Environ())
	cmd.Env = replaceOrAppendPath(baseEnv, openCodeAugmentedPath(baseEnv))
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
	output, truncated := truncateRunes(outBuf.String(), opencodeMaxToolOutRunes)
	stdoutStr, _ := truncateRunes(stdoutBuf.String(), opencodeMaxToolOutRunes)
	stderrStr, _ := truncateRunes(stderrBuf.String(), opencodeMaxToolOutRunes)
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

func (w *openCodeWorker) ListMCPStatus(_ context.Context) ([]map[string]any, error) {
	servers := buildOpenCodeMCPServersMap(w.cfg)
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
					cfgAny, ok := servers[name]
					if !ok {
						cfgAny, ok = servers[sanitizeTOMLKey(name)]
					}
					if ok {
						if cfgMap, ok := cfgAny.(map[string]any); ok {
							if u := firstString(cfgMap, "url"); u != "" {
								cp["url"] = u
							}
						}
					}
				}
			}
			out = append(out, cp)
		}
		return out, nil
	}
	return buildInitialOpenCodeMCPStatuses(w.cfg), nil
}

func (w *openCodeWorker) ReloadMCPServers(_ context.Context) error {
	w.fileMu.Lock()
	cfgPath, err := WriteOpenCodeRuntimeFiles(w.cfg, w.opencodeHome, w.cfg.ModelID, w.cfg.ApprovalPolicy)
	w.fileMu.Unlock()
	if err != nil {
		return err
	}
	w.mu.Lock()
	w.configPath = cfgPath
	w.mcpStatuses = buildInitialOpenCodeMCPStatuses(w.cfg)
	w.reloadPending = true
	w.mu.Unlock()
	return nil
}

func (w *openCodeWorker) InterruptTurn(_ context.Context, turnID string) error {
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
	runCmd := turn.runCmd
	sid := w.opencodeSessionID
	w.mu.Unlock()

	turn.closeDone()

	if runCmd == nil && sid != "" {
		w.acpMu.Lock()
		client := w.acp
		w.acpMu.Unlock()
		if client != nil {
			_ = client.notify("session/cancel", map[string]any{"sessionId": sid})
		}
	}
	if cancel != nil {
		cancel()
	}
	if runCmd != nil && runCmd.Process != nil {
		_ = sandbox.KillProcessGroup(runCmd.Process.Pid, 1000*time.Millisecond)
	}
	if emitID != "" {
		w.emit(protocol.EventTurnInterrupted, emitID, "", map[string]any{"reason": "user_interrupt"})
	}
	return nil
}

func (w *openCodeWorker) clearActiveTurn(turn *openCodeTurnState) {
	w.mu.Lock()
	if w.activeTurn == turn {
		w.activeTurn = nil
	}
	w.mu.Unlock()
}

func (w *openCodeWorker) PID() int {
	w.mu.Lock()
	turn := w.activeTurn
	w.mu.Unlock()
	if turn != nil && turn.runCmd != nil && turn.runCmd.Process != nil {
		return turn.runCmd.Process.Pid
	}
	w.acpMu.Lock()
	defer w.acpMu.Unlock()
	if w.acp != nil && w.acp.cmd != nil && w.acp.cmd.Process != nil {
		return w.acp.cmd.Process.Pid
	}
	return 0
}

func (w *openCodeWorker) stopACPLocked() {
	if w.acp == nil {
		return
	}
	client := w.acp
	w.acp = nil
	w.terminateACPClient(client)
}

func (w *openCodeWorker) terminateACPClient(client *openCodeACPClient) {
	if client == nil {
		return
	}
	client.closeStdin()
	if client.cmd != nil && client.cmd.Process != nil {
		_ = sandbox.KillProcessGroup(client.cmd.Process.Pid, 1000*time.Millisecond)
	}
	select {
	case <-client.done:
	case <-time.After(1500 * time.Millisecond):
	}
	// Stop the private `opencode serve --service` if OpenCode created service.json in our isolated stateDir.
	if w.opencodeBin != "" && w.stateDir != "" {
		svcFile := filepath.Join(w.stateDir, "opencode", "service.json")
		if _, err := os.Stat(svcFile); err == nil {
			sctx, scancel := context.WithTimeout(context.Background(), 3*time.Second)
			stopCmd := exec.CommandContext(sctx, w.opencodeBin, "service", "stop")
			stopCmd.Env = BuildOpenCodeSubprocessEnv(w.cfg, w.opencodeHome, w.stateDir)
			_ = stopCmd.Run()
			scancel()
		}
	}
}

func (w *openCodeWorker) Close() error {
	w.mu.Lock()
	w.closed = true
	w.mu.Unlock()
	w.CancelPendingApprovals("", "worker_closed")
	err := w.InterruptTurn(context.Background(), "")
	w.acpMu.Lock()
	w.stopACPLocked()
	w.acpMu.Unlock()
	if w.ownedTempDir && w.opencodeHome != "" {
		_ = os.RemoveAll(w.opencodeHome)
	}
	return err
}

func (w *openCodeWorker) emit(evType, turnID, itemID string, payload map[string]any) {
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

func openCodeArgsPreview(input map[string]any) string {
	if len(input) == 0 {
		return ""
	}
	s := compactJSONPreview(input, 240)
	if s == "null" || s == "{}" {
		return ""
	}
	return s
}

func classifyOpenCodeTool(name, acpKind, rawTitle string, input map[string]any, workspacePath string) (kind, title, argsPreview, riskLevel string) {
	ln := strings.ToLower(strings.TrimSpace(name))
	switch {
	case ln == "question" || ln == "ask_user" || ln == "user_input" || ln == "askuserquestion" || ln == "ask_user_question":
		return "user_input", firstNonEmpty(rawTitle, name, "user_input"), openCodeArgsPreview(input), string(sandbox.RiskL1)
	case ln == "todowrite":
		return "plan", firstNonEmpty(rawTitle, name, "todowrite"), openCodeArgsPreview(input), string(sandbox.RiskL0)
	case ln == "subagent" || ln == "task":
		return "agent", firstNonEmpty(firstString(input, "description", "name", "prompt"), rawTitle, name, "Sub-Agent"), firstNonEmpty(firstString(input, "description", "prompt"), openCodeArgsPreview(input)), string(sandbox.RiskL1)
	case ln == "skill":
		sn := firstString(input, "name", "skill")
		t := "skill"
		if sn != "" {
			t = "skill " + sn
		}
		return "skill", firstNonEmpty(rawTitle, t), firstNonEmpty(sn, openCodeArgsPreview(input)), string(sandbox.RiskL0)
	case ln == "execute" && firstString(input, "command", "cmd") == "":
		return "tool", firstNonEmpty(rawTitle, name, "execute"), openCodeArgsPreview(input), string(sandbox.RiskL1)
	case ln == "shell" || ln == "bash" || acpKind == "execute":
		cmd := firstString(input, "command", "cmd")
		t := firstNonEmpty(rawTitle, cmd, name, "shell")
		risk := sandbox.ClassifyCommand(firstNonEmpty(cmd, rawTitle), workspacePath)
		return "shell", t, firstNonEmpty(cmd, t), string(risk.Level)
	case ln == "write" || ln == "edit" || ln == "patch" || ln == "multiedit" || ln == "apply_patch" || acpKind == "edit":
		fp := firstString(input, "path", "filePath", "file_path")
		t := firstNonEmpty(name, "edit")
		if fp != "" {
			t = t + " " + fp
		} else if rawTitle != "" {
			t = rawTitle
		}
		return "file_edit", t, firstNonEmpty(fp, t), string(sandbox.RiskL1)
	case ln == "read" || acpKind == "read":
		fp := firstString(input, "path", "filePath", "file_path")
		t := "read"
		if fp != "" {
			t = "read " + fp
		}
		return "file_read", t, fp, string(sandbox.RiskL0)
	case ln == "glob" || ln == "ls":
		pat := firstString(input, "pattern", "path")
		return "list_files", firstNonEmpty(rawTitle, name+" "+pat), pat, string(sandbox.RiskL0)
	case ln == "grep" || acpKind == "search":
		pat := firstString(input, "pattern", "query", "path")
		return "search", firstNonEmpty(rawTitle, name+" "+pat), pat, string(sandbox.RiskL0)
	case ln == "websearch":
		q := firstString(input, "query")
		return "web_search", firstNonEmpty(rawTitle, "websearch "+q), q, string(sandbox.RiskL0)
	case ln == "webfetch" || acpKind == "fetch":
		u := firstString(input, "url")
		return "web_fetch", firstNonEmpty(rawTitle, "webfetch "+u), u, string(sandbox.RiskL0)
	default:
		if strings.Contains(ln, "mewhub_web") || isMewHubWebMCPTool(ln) {
			return "mcp", firstNonEmpty(rawTitle, name), openCodeArgsPreview(input), string(sandbox.RiskL0)
		}
		if strings.Contains(ln, "mcp") {
			return "mcp", firstNonEmpty(rawTitle, name), openCodeArgsPreview(input), string(sandbox.RiskL2)
		}
		if strings.Contains(ln, "external_directory") || strings.Contains(ln, "permission") {
			return "permission_escalation", firstNonEmpty(rawTitle, name), openCodeArgsPreview(input), string(sandbox.RiskL2)
		}
		return "tool", firstNonEmpty(rawTitle, name, "tool"), openCodeArgsPreview(input), string(sandbox.RiskL1)
	}
}

func extractOpenCodeDiffEntries(toolName string, input map[string]any, contentAny, rawOutputAny any, workspacePath string) []map[string]any {
	var out []map[string]any

	// 1. Prefer structured ACP diff content items: {"type":"diff","path":...,"oldText":...,"newText":...}.
	if list, ok := contentAny.([]any); ok {
		for _, el := range list {
			m, ok := el.(map[string]any)
			if !ok || firstString(m, "type") != "diff" {
				continue
			}
			fp := firstString(m, "path", "file")
			if fp == "" {
				continue
			}
			hdrPath := diffHeaderPath(fp)
			oldStr, _ := m["oldText"].(string)
			newStr, _ := m["newText"].(string)
			status := "M"
			if m["oldText"] == nil {
				status = "A"
			}
			hunk, add, del := formatSimpleHunk(oldStr, newStr)
			if hunk == "" {
				continue
			}
			oldHdr := "a/" + hdrPath
			if status == "A" {
				oldHdr = "/dev/null"
			}
			rawDiff := fmt.Sprintf("--- %s\n+++ b/%s\n%s", oldHdr, hdrPath, hunk)
			out = append(out, map[string]any{
				"path":      fp,
				"status":    status,
				"additions": add,
				"deletions": del,
				"raw_diff":  rawDiff,
				"diff":      rawDiff,
			})
		}
		if len(out) > 0 {
			return out
		}
	}

	// 2. Check OpenCode metadata.files (patch/additions/deletions/status) from rawOutput or state.metadata.
	if files := findNestedFilesSlice(rawOutputAny); len(files) > 0 {
		for _, f := range files {
			fp := firstString(f, "file", "path")
			patch := firstString(f, "patch", "diff")
			if fp == "" || patch == "" {
				continue
			}
			status := strings.ToUpper(firstString(f, "status"))
			switch status {
			case "ADDED", "CREATED", "ADD", "A":
				status = "A"
			case "DELETED", "REMOVED", "DELETE", "D":
				status = "D"
			default:
				status = "M"
			}
			out = append(out, map[string]any{
				"path":      fp,
				"status":    status,
				"additions": int64FromMap(f, "additions"),
				"deletions": int64FromMap(f, "deletions"),
				"raw_diff":  patch,
				"diff":      patch,
			})
		}
		if len(out) > 0 {
			return out
		}
	}

	// 3. Fallback: derive unified diff preview(s) from tool input on write/edit/multiedit/patch.
	return buildOpenCodeDiffEntriesFromInput(toolName, input, workspacePath)
}

func findNestedFilesSlice(v any) []map[string]any {
	m, ok := v.(map[string]any)
	if !ok || m == nil {
		return nil
	}
	for _, key := range []string{"files"} {
		if rawList, ok := m[key].([]any); ok && len(rawList) > 0 {
			var res []map[string]any
			for _, el := range rawList {
				if fm, ok := el.(map[string]any); ok {
					res = append(res, fm)
				}
			}
			if len(res) > 0 {
				return res
			}
		}
	}
	if meta, ok := m["metadata"].(map[string]any); ok {
		return findNestedFilesSlice(meta)
	}
	return nil
}

func buildOpenCodeDiffFromInput(toolName string, input map[string]any) map[string]any {
	entries := buildOpenCodeDiffEntriesFromInput(toolName, input, "")
	if len(entries) == 0 {
		return nil
	}
	return entries[0]
}

func buildOpenCodeDiffEntriesFromInput(toolName string, input map[string]any, workspacePath string) []map[string]any {
	if input == nil {
		return nil
	}
	ln := strings.ToLower(strings.TrimSpace(toolName))
	fp := firstString(input, "path", "filePath", "file_path")
	hdrPath := diffHeaderPath(fp)
	switch ln {
	case "write":
		if fp == "" {
			return nil
		}
		content, _ := input["content"].(string)
		hunk, add, _ := formatSimpleHunk("", content)
		if hunk == "" {
			return nil
		}
		status := "A"
		statPath := fp
		if !filepath.IsAbs(statPath) && strings.TrimSpace(workspacePath) != "" {
			statPath = filepath.Join(workspacePath, statPath)
		}
		if _, err := os.Stat(statPath); err == nil {
			status = "M"
		}
		rawDiff := fmt.Sprintf("--- /dev/null\n+++ b/%s\n%s", hdrPath, hunk)
		return []map[string]any{{
			"path":      fp,
			"status":    status,
			"additions": add,
			"deletions": 0,
			"raw_diff":  rawDiff,
			"diff":      rawDiff,
		}}
	case "edit":
		if fp == "" {
			return nil
		}
		oldStr := firstString(input, "oldString", "old_string")
		newStr := firstString(input, "newString", "new_string")
		hunk, add, del := formatSimpleHunk(oldStr, newStr)
		if hunk == "" {
			return nil
		}
		rawDiff := fmt.Sprintf("--- a/%s\n+++ b/%s\n%s", hdrPath, hdrPath, hunk)
		return []map[string]any{{
			"path":      fp,
			"status":    "M",
			"additions": add,
			"deletions": del,
			"raw_diff":  rawDiff,
			"diff":      rawDiff,
		}}
	case "multiedit":
		edits, _ := input["edits"].([]any)
		if len(edits) == 0 {
			return nil
		}
		if fp == "" {
			fp = "multiedit"
			hdrPath = fp
		}
		var diff strings.Builder
		fmt.Fprintf(&diff, "--- a/%s\n+++ b/%s\n", hdrPath, hdrPath)
		addTotal, delTotal := 0, 0
		for _, e := range edits {
			em, ok := e.(map[string]any)
			if !ok {
				continue
			}
			oldStr := firstString(em, "oldString", "old_string")
			newStr := firstString(em, "newString", "new_string")
			hunk, add, del := formatSimpleHunk(oldStr, newStr)
			diff.WriteString(hunk)
			addTotal += add
			delTotal += del
		}
		if addTotal == 0 && delTotal == 0 {
			return nil
		}
		rawDiff := diff.String()
		return []map[string]any{{
			"path":      fp,
			"status":    "M",
			"additions": addTotal,
			"deletions": delTotal,
			"raw_diff":  rawDiff,
			"diff":      rawDiff,
		}}
	case "patch", "apply_patch":
		patch := firstString(input, "patchText", "patch_text", "patch", "diff", "content")
		if patch == "" {
			return nil
		}
		if parsed := parseOpenCodePatchText(patch); len(parsed) > 0 {
			return parsed
		}
		if fp == "" {
			fp = "patch"
		}
		add, del := 0, 0
		for _, line := range strings.Split(strings.ReplaceAll(patch, "\r\n", "\n"), "\n") {
			if strings.HasPrefix(line, "+") && !strings.HasPrefix(line, "+++") {
				add++
			} else if strings.HasPrefix(line, "-") && !strings.HasPrefix(line, "---") {
				del++
			}
		}
		return []map[string]any{{
			"path":      fp,
			"status":    "M",
			"additions": add,
			"deletions": del,
			"raw_diff":  patch,
			"diff":      patch,
		}}
	default:
		return nil
	}
}

func parseOpenCodePatchText(patchText string) []map[string]any {
	norm := strings.ReplaceAll(patchText, "\r\n", "\n")
	if !strings.Contains(norm, "*** Update File:") && !strings.Contains(norm, "*** Add File:") && !strings.Contains(norm, "*** Delete File:") {
		return nil
	}
	var (
		out      []map[string]any
		curPath  string
		curStat  string
		body     []string
		hasEntry bool
	)
	flush := func() {
		if !hasEntry || curPath == "" {
			curPath, curStat, body, hasEntry = "", "", nil, false
			return
		}
		hdrPath := diffHeaderPath(curPath)
		add, del := 0, 0
		hasDiffHdr := false
		for _, line := range body {
			if strings.HasPrefix(line, "--- ") || strings.HasPrefix(line, "+++ ") {
				hasDiffHdr = true
			} else if strings.HasPrefix(line, "+") {
				add++
			} else if strings.HasPrefix(line, "-") {
				del++
			}
		}
		var b strings.Builder
		if !hasDiffHdr {
			switch curStat {
			case "A":
				fmt.Fprintf(&b, "--- /dev/null\n+++ b/%s\n", hdrPath)
				if len(body) > 0 && !strings.HasPrefix(body[0], "@@") {
					fmt.Fprintf(&b, "@@ -0,0 +1,%d @@\n", add)
				}
			case "D":
				fmt.Fprintf(&b, "--- a/%s\n+++ /dev/null\n", hdrPath)
				if len(body) > 0 && !strings.HasPrefix(body[0], "@@") {
					fmt.Fprintf(&b, "@@ -1,%d +0,0 @@\n", del)
				}
			default:
				fmt.Fprintf(&b, "--- a/%s\n+++ b/%s\n", hdrPath, hdrPath)
			}
		}
		for _, line := range body {
			b.WriteString(line)
			b.WriteByte('\n')
		}
		rawDiff := b.String()
		out = append(out, map[string]any{
			"path":      curPath,
			"status":    curStat,
			"additions": add,
			"deletions": del,
			"raw_diff":  rawDiff,
			"diff":      rawDiff,
		})
		curPath, curStat, body, hasEntry = "", "", nil, false
	}

	for _, line := range strings.Split(norm, "\n") {
		switch {
		case strings.HasPrefix(line, "*** Begin Patch"):
			continue
		case strings.HasPrefix(line, "*** End Patch"):
			flush()
		case strings.HasPrefix(line, "*** Update File:"):
			flush()
			curPath = strings.TrimSpace(strings.TrimPrefix(line, "*** Update File:"))
			curStat = "M"
			hasEntry = true
		case strings.HasPrefix(line, "*** Add File:"):
			flush()
			curPath = strings.TrimSpace(strings.TrimPrefix(line, "*** Add File:"))
			curStat = "A"
			hasEntry = true
		case strings.HasPrefix(line, "*** Delete File:"):
			flush()
			curPath = strings.TrimSpace(strings.TrimPrefix(line, "*** Delete File:"))
			curStat = "D"
			hasEntry = true
		case strings.HasPrefix(line, "*** Move to:"):
			if hasEntry {
				if mp := strings.TrimSpace(strings.TrimPrefix(line, "*** Move to:")); mp != "" {
					curPath = mp
				}
			}
		case strings.HasPrefix(line, "*** End of File"):
			continue
		default:
			if hasEntry {
				body = append(body, line)
			}
		}
	}
	flush()
	return out
}

func extractACPContentText(v any) string {
	switch c := v.(type) {
	case map[string]any:
		return firstString(c, "text")
	case string:
		return c
	default:
		return ""
	}
}

func extractACPContentListText(v any) string {
	list, ok := v.([]any)
	if !ok {
		return extractACPContentText(v)
	}
	var parts []string
	for _, el := range list {
		m, ok := el.(map[string]any)
		if !ok {
			continue
		}
		if firstString(m, "type") == "content" {
			if inner, ok := m["content"].(map[string]any); ok {
				if txt := firstString(inner, "text"); txt != "" {
					parts = append(parts, txt)
				}
			}
		} else if txt := firstString(m, "text"); txt != "" {
			parts = append(parts, txt)
		}
	}
	return strings.Join(parts, "\n")
}

func buildOpenCodeACPPromptBlocks(prompt string, images []string) []map[string]any {
	blocks := make([]map[string]any, 0, len(images)+1)
	for _, img := range images {
		if blk := buildOpenCodeACPImageBlock(img); blk != nil {
			blocks = append(blocks, blk)
		}
	}
	blocks = append(blocks, map[string]any{
		"type": "text",
		"text": prompt,
	})
	return blocks
}

func buildOpenCodeACPImageBlock(raw string) map[string]any {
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
		mimeType := strings.TrimSpace(strings.TrimSuffix(meta, ";base64"))
		if mimeType == "" {
			mimeType = "image/png"
		}
		data := strings.TrimSpace(s[comma+1:])
		if data == "" {
			return nil
		}
		return map[string]any{
			"type":     "image",
			"mimeType": mimeType,
			"data":     data,
		}
	}
	if !strings.ContainsAny(s, "\r\n") {
		if info, err := os.Stat(s); err == nil && !info.IsDir() && info.Size() <= 20*1024*1024 {
			if data, err := os.ReadFile(s); err == nil {
				mimeType := http.DetectContentType(data)
				if !strings.HasPrefix(mimeType, "image/") {
					mimeType = "image/png"
				}
				return map[string]any{
					"type":     "image",
					"mimeType": mimeType,
					"data":     base64.StdEncoding.EncodeToString(data),
				}
			}
		}
	}
	mimeType := "image/png"
	switch {
	case strings.HasPrefix(s, "/9j/"):
		mimeType = "image/jpeg"
	case strings.HasPrefix(s, "R0lGOD"):
		mimeType = "image/gif"
	case strings.HasPrefix(s, "UklGR"):
		mimeType = "image/webp"
	}
	return map[string]any{
		"type":     "image",
		"mimeType": mimeType,
		"data":     s,
	}
}

func materializeImageFile(raw, tempDir string) (path string, isTemp bool) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", false
	}
	if !strings.HasPrefix(s, "data:") && !strings.ContainsAny(s, "\r\n") {
		if info, err := os.Stat(s); err == nil && !info.IsDir() {
			return s, false
		}
	}
	blk := buildOpenCodeACPImageBlock(s)
	if blk == nil {
		return "", false
	}
	dataB64, _ := blk["data"].(string)
	mimeType, _ := blk["mimeType"].(string)
	rawBytes, err := base64.StdEncoding.DecodeString(dataB64)
	if err != nil || len(rawBytes) == 0 {
		return "", false
	}
	ext := ".png"
	switch mimeType {
	case "image/jpeg":
		ext = ".jpg"
	case "image/gif":
		ext = ".gif"
	case "image/webp":
		ext = ".webp"
	}
	if err := os.MkdirAll(tempDir, 0o700); err != nil {
		return "", false
	}
	dest := filepath.Join(tempDir, "img-"+uuid.NewString()+ext)
	if err := os.WriteFile(dest, rawBytes, 0o600); err != nil {
		return "", false
	}
	return dest, true
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if s := strings.TrimSpace(v); s != "" {
			return s
		}
	}
	return ""
}

func extractOpenCodeCLISessionTitle(ev map[string]any, evType string) string {
	if title := strings.TrimSpace(firstString(ev, "sessionTitle", "session_title")); title != "" {
		return title
	}
	switch evType {
	case "session_info_update", "session_info", "session.updated", "session_updated":
		if title := strings.TrimSpace(firstString(ev, "title")); title != "" {
			return title
		}
	}
	if sessObj, ok := ev["session"].(map[string]any); ok {
		if title := strings.TrimSpace(firstString(sessObj, "title")); title != "" {
			return title
		}
	}
	if evType == "" || strings.HasPrefix(evType, "session") {
		if infoObj, ok := ev["info"].(map[string]any); ok {
			if title := strings.TrimSpace(firstString(infoObj, "title")); title != "" {
				return title
			}
		}
	}
	return ""
}
