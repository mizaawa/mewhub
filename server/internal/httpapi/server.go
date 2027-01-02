package httpapi

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/google/uuid"

	"github.com/mizaawa/mewhub/server/internal/auth"
	"github.com/mizaawa/mewhub/server/internal/bridge"
	"github.com/mizaawa/mewhub/server/internal/config"
	"github.com/mizaawa/mewhub/server/internal/engine"
	"github.com/mizaawa/mewhub/server/internal/metrics"
	"github.com/mizaawa/mewhub/server/internal/notify"
	"github.com/mizaawa/mewhub/server/internal/protocol"
	"github.com/mizaawa/mewhub/server/internal/sandbox"
	"github.com/mizaawa/mewhub/server/internal/updater"
	"github.com/mizaawa/mewhub/server/internal/vault"
	"github.com/mizaawa/mewhub/server/internal/workspace"
)

// Options configures a fully wired MewHub Work Daemon HTTP API server.
type Options struct {
	Config          *config.ServerConfig
	ConfigPath      string
	Paths           config.Paths
	Auth            *auth.Manager
	Store           *protocol.Store
	Hub             *protocol.Hub
	Vault           *vault.Store
	Tokens          *vault.TokenManager
	Bridge          *bridge.Proxy
	ProxyAddr       string
	Updater         *updater.Manager
	Engines         *engine.Registry
	Notifier        *notify.Dispatcher
	Previews        *workspace.PreviewManager
	SandboxProbe    sandbox.ProbeResult
	PackVersion     string
	CodexVersion    string
	AgentKind       string
	DefaultEngineID string
	ClaudeVersion   string
	OpenCodeVersion string
}

// NoProjectWorkspaceID is the reserved virtual workspace ID for scratch sessions without a project.
const NoProjectWorkspaceID = "_none"

type workerLaunchSig struct {
	providerID      string
	modelID         string
	approvalPolicy  string
	sandboxClass    string
	sandboxNetwork  bool
	executionTier   string
	reasoningEffort string
	sessionToken    string
}

// Server is the complete HTTP/WSS/SSE control plane for mewhubd.
type Server struct {
	cfg             *config.ServerConfig
	cfgPath         string
	cfgMu           sync.Mutex
	paths           config.Paths
	auth            *auth.Manager
	store           *protocol.Store
	hub             *protocol.Hub
	transport       *protocol.Transport
	vault           *vault.Store
	tokens          *vault.TokenManager
	bridge          *bridge.Proxy
	proxyAddr       string
	updater         *updater.Manager
	engines         *engine.Registry
	notifier        *notify.Dispatcher
	previews        *workspace.PreviewManager
	gitRuntime      *workspace.GitRuntimeManager
	metrics         *metrics.Collector
	sandboxProbe    sandbox.ProbeResult
	loopBreaker     *sandbox.LoopBreaker
	killSwitch      *sandbox.KillSwitch
	packVersion     string
	codexVersion    string
	agentKind       string
	defaultEngineID string
	claudeVersion   string
	openCodeVersion string

	draining atomic.Bool

	apprPolicyMu sync.Mutex

	workMu                 sync.Mutex
	workers                map[string]engine.Worker
	workerSigs             map[string]workerLaunchSig // sessionID -> launch signature used when worker started
	activeTurns            map[string]string          // sessionID -> active turnID
	pendingSteerHandoff    map[string]string          // sessionID -> turnID being interrupted for steer handoff
	emittedTurnStarted     map[string]string          // sessionID -> turnID already emitted by startTurnReserved
	compactTurns           map[string]string          // sessionID -> active compact turnID awaiting context_compacted notice
	compactNoticeSeen      map[string]bool            // turnID -> true once context_compacted notice emitted for turn
	lastTurnCheckpoint     map[string]string          // sessionID -> most recent shadow checkpoint ID created for turn
	approvalMap            map[string]string          // approvalID -> sessionID
	interactiveApprovals   map[string]bool            // approvalID -> true for user_input / question / url elicitation
	autoResolveSeen        map[string]bool            // approvalID -> worker emitted EventApprovalResolved during ResolveApproval
	resolvedApprovalEvents map[string]bool            // bounded dedup set of approvalIDs that already emitted EventApprovalResolved
	resolvedApprovalOrder  []string                   // FIFO eviction order for resolvedApprovalEvents
	bridgeTurnUsage        map[string]bool            // sessionID -> bridge recorded usage in current turn
	lastTurnPrompt         map[string]string          // sessionID -> latest user prompt text
	titleInFlight          map[string]bool            // sessionID -> background title request active
	backfillInFlight       bool
	titleCtx               context.Context
	titleCancel            context.CancelFunc
	titleWg                sync.WaitGroup
	shuttingDown           bool
	dispatchWg             sync.WaitGroup

	agentsMu     sync.Mutex
	agents       map[string]map[string]*protocol.AgentRecord // sessionID -> agentID -> record
	agentCancels map[string]context.CancelFunc               // sessionID\x00agentID -> cancel

	storageCacheMu         sync.Mutex
	storageOverviewCache   []byte
	storageOverviewCacheAt time.Time

	skillsMu sync.Mutex

	mux *http.ServeMux
}

// NewServer constructs and routes the HTTP/WSS/SSE Server.
func NewServer(opts Options) *Server {
	if opts.Previews == nil {
		opts.Previews = workspace.NewPreviewManager(opts.Config.ListenPort)
	}
	if opts.ProxyAddr != "" {
		if _, pStr, ok := strings.Cut(opts.ProxyAddr, ":"); ok {
			if p, err := strconv.Atoi(pStr); err == nil {
				opts.Previews.BlockPort(p)
			}
		}
	}
	if opts.Notifier == nil {
		opts.Notifier = notify.NewDispatcher(opts.Config.NodeName, opts.Config.Webhooks, opts.Hub.IsAcked)
	}
	agentKind := resolveServerAgentKind(opts)
	defaultEngineID := strings.TrimSpace(opts.DefaultEngineID)
	if defaultEngineID == "" && opts.Config != nil {
		defaultEngineID = strings.TrimSpace(opts.Config.DefaultEngine)
	}
	if defaultEngineID == "" {
		defaultEngineID = config.DefaultEngineForAgentKind(agentKind)
	}
	claudeVersion := strings.TrimSpace(opts.ClaudeVersion)
	openCodeVersion := strings.TrimSpace(opts.OpenCodeVersion)
	effectiveCodexVersion := strings.TrimSpace(opts.CodexVersion)
	if agentKind != config.AgentKindCodex {
		effectiveCodexVersion = ""
	}
	if opts.Engines == nil {
		opts.Engines = engine.NewRegistry()
		switch agentKind {
		case config.AgentKindClaude:
			opts.Engines.Register(&engine.ClaudeCodeAdapter{MewHubHome: opts.Paths.HomeDir})
		case config.AgentKindOpenCode:
			opts.Engines.Register(&engine.OpenCodeAdapter{MewHubHome: opts.Paths.HomeDir})
		default:
			opts.Engines.Register(&engine.CodexAppServerAdapter{})
			opts.Engines.Register(&engine.CodexExecAdapter{})
		}
		opts.Engines.Register(&engine.ShellAdapter{})
		opts.Engines.Register(&engine.MockAdapter{})
	}
	if opts.PackVersion == "" {
		opts.PackVersion = "2.10.3"
	}

	collector := metrics.NewCollector(metrics.Options{
		DataDir:      opts.Paths.DataDir,
		PackVersion:  opts.PackVersion,
		CodexVersion: effectiveCodexVersion,
	})
	titleCtx, titleCancel := context.WithCancel(context.Background())

	s := &Server{
		cfg:                    opts.Config,
		cfgPath:                opts.ConfigPath,
		paths:                  opts.Paths,
		auth:                   opts.Auth,
		store:                  opts.Store,
		hub:                    opts.Hub,
		vault:                  opts.Vault,
		tokens:                 opts.Tokens,
		bridge:                 opts.Bridge,
		proxyAddr:              opts.ProxyAddr,
		updater:                opts.Updater,
		engines:                opts.Engines,
		notifier:               opts.Notifier,
		previews:               opts.Previews,
		metrics:                collector,
		sandboxProbe:           opts.SandboxProbe,
		loopBreaker:            sandbox.NewLoopBreaker(4, 60*time.Second),
		packVersion:            opts.PackVersion,
		codexVersion:           effectiveCodexVersion,
		agentKind:              agentKind,
		defaultEngineID:        defaultEngineID,
		claudeVersion:          claudeVersion,
		openCodeVersion:        openCodeVersion,
		workers:                make(map[string]engine.Worker),
		workerSigs:             make(map[string]workerLaunchSig),
		activeTurns:            make(map[string]string),
		pendingSteerHandoff:    make(map[string]string),
		emittedTurnStarted:     make(map[string]string),
		compactTurns:           make(map[string]string),
		compactNoticeSeen:      make(map[string]bool),
		lastTurnCheckpoint:     make(map[string]string),
		approvalMap:            make(map[string]string),
		interactiveApprovals:   make(map[string]bool),
		resolvedApprovalEvents: make(map[string]bool),
		bridgeTurnUsage:        make(map[string]bool),
		lastTurnPrompt:         make(map[string]string),
		titleInFlight:          make(map[string]bool),
		titleCtx:               titleCtx,
		titleCancel:            titleCancel,
		agents:                 make(map[string]map[string]*protocol.AgentRecord),
		agentCancels:           make(map[string]context.CancelFunc),
		mux:                    http.NewServeMux(),
	}

	s.killSwitch = sandbox.NewKillSwitch(sandbox.KillCallbacks{
		RevokeSessionToken: func(sid string) {
			if s.tokens != nil {
				s.tokens.RevokeSession(sid)
			}
		},
		RevokeAllTokens: func() {
			if s.tokens != nil {
				s.tokens.RevokeAll()
			}
		},
		InterruptSession: s.interruptSession,
		HardKillSession:  s.hardKillSession,
		HardKillAll:      s.hardKillAll,
		OnPanic: func(ctx context.Context) error {
			_, _ = s.hub.Publish(protocol.NodeSessionID, "", "", protocol.EventSystemNotice, map[string]any{
				"severity": "fatal",
				"code":     "panic_kill_switch",
				"message":  "Node panic kill switch triggered; all sessions halted and tokens revoked",
			})
			return nil
		},
	})

	s.transport = protocol.NewTransport(s.hub, s.dispatchRPC)
	if s.updater != nil {
		s.updater.SetPolicy(updater.UpdatePolicy{
			AutoCheckEnabled:   s.cfg.AutoUpdateCheck,
			AutoApplyEnabled:   s.cfg.AutoUpdateApply,
			CheckIntervalHours: config.ClampUpdateIntervalHours(s.cfg.AutoUpdateIntervalHours),
			Channel:            s.cfg.UpdateChannel,
			MirrorPrefix:       s.cfg.MirrorPrefix,
		})
		s.updater.SetOnUpdateAvailable(func(st updater.PackStatus) {
			s.PublishUpdaterStatus("pack.update_available", st)
		})
		s.updater.SetOnStatusChanged(func(st updater.PackStatus) {
			s.PublishUpdaterStatus(protocol.EventPackStatusChanged, st)
		})
		if st := s.updater.Status(); st.AgentKind == "" {
			cliVer := s.codexVersion
			switch s.agentKind {
			case config.AgentKindClaude:
				cliVer = s.claudeVersion
			case config.AgentKindOpenCode:
				cliVer = s.openCodeVersion
			}
			s.updater.SetAgentRuntimeInfo(s.agentKind, cliVer, s.claudeVersion)
		} else if st.AgentKind == config.AgentKindOpenCode && st.OpenCodeVersion == "" && s.openCodeVersion != "" {
			s.updater.SetOpenCodeVersion(s.openCodeVersion)
		}
	}
	if opts.Paths.RuntimesDir != "" {
		s.gitRuntime = workspace.NewGitRuntimeManager(filepath.Join(opts.Paths.RuntimesDir, "_git"))
	}
	s.registerRoutes()
	s.normalizeLegacySessionWorkspaces()
	s.recoverOrphanedSessionStates()
	s.pruneStaleEmptySessions(titleGenStaleEmpty)
	s.materializeVaultSkills()
	s.syncGitRuntime()
	s.maybeBackfillMissingTitles()
	return s
}

func (s *Server) recoverOrphanedSessionStates() {
	if s.store == nil {
		return
	}
	sessions, err := s.store.ListSessions(false)
	if err != nil {
		return
	}
	for _, sess := range sessions {
		switch sess.State {
		case protocol.SessionStateRunning, protocol.SessionStateWaitingApproval, protocol.SessionStateWaitingInput, protocol.SessionStateDraining:
			_ = s.store.UpdateSessionState(sess.SessionID, protocol.SessionStateIdle, "")
			_ = s.store.UpdateSessionActiveAgents(sess.SessionID, 0)
			if s.hub != nil {
				_, _ = s.hub.Publish(sess.SessionID, "", "", protocol.EventSessionStateChanged, map[string]any{
					"state":  protocol.SessionStateIdle,
					"reason": "recovered_after_restart",
				})
				_, _ = s.hub.Publish(sess.SessionID, "", "", protocol.EventSystemNotice, map[string]any{
					"severity": "info",
					"code":     "session_recovered_after_restart",
					"message":  "Previous turn was interrupted by a daemon restart; session reset to idle.",
				})
			}
		case protocol.SessionStateIdle, protocol.SessionStateError:
			if sess.ActiveAgentCount > 0 {
				_ = s.store.UpdateSessionActiveAgents(sess.SessionID, 0)
			}
		}
	}
}

// HasActiveTurns reports whether any session currently has an active turn running.
func (s *Server) HasActiveTurns() bool {
	s.workMu.Lock()
	defer s.workMu.Unlock()
	return len(s.activeTurns) > 0
}

// Handler returns the root http.Handler.
func (s *Server) Handler() http.Handler {
	dotDownload := s.requireAuth(s.handleWorkspaceFileDownload)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet && r.URL.Path == "/api/v1/workspaces/./download" {
			dotDownload(w, r)
			return
		}
		s.mux.ServeHTTP(w, r)
	})
}

// Shutdown cleanly closes all running engine workers, stops metrics collection, and flushes the Hub.
func (s *Server) Shutdown(ctx context.Context) {
	s.draining.Store(true)
	s.workMu.Lock()
	s.shuttingDown = true
	cancelTitle := s.titleCancel
	s.workMu.Unlock()
	if cancelTitle != nil {
		cancelTitle()
	}
	if s.metrics != nil {
		s.metrics.Close()
	}
	_ = s.hardKillAll(ctx)
	s.dispatchWg.Wait()
	s.titleWg.Wait()
	s.hub.Close()
}

// Drain transitions the node into draining mode, notifies clients, and waits for active turns to finish.
func (s *Server) Drain(ctx context.Context) error {
	s.draining.Store(true)

	sessions, _ := s.store.ListSessions(false)
	for _, sess := range sessions {
		if sess.State == protocol.SessionStateRunning || sess.State == protocol.SessionStateWaitingApproval || sess.State == protocol.SessionStateWaitingInput {
			_ = s.store.UpdateSessionState(sess.SessionID, protocol.SessionStateDraining, "")
			_, _ = s.hub.Publish(sess.SessionID, "", "", protocol.EventSessionStateChanged, map[string]any{
				"state":  protocol.SessionStateDraining,
				"reason": "node_draining",
			})
			s.publishSessionUpdated(sess.SessionID)
		}
	}

	ticker := time.NewTicker(100 * time.Millisecond)
	defer ticker.Stop()
	for {
		s.workMu.Lock()
		active := len(s.activeTurns)
		s.workMu.Unlock()
		if active == 0 {
			return nil
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-ticker.C:
		}
	}
}

// PublishUsageEvent forwards bridge.UsageEvent into the owning session's event stream and persists totals.
func (s *Server) PublishUsageEvent(ev bridge.UsageEvent) {
	if ev.SessionID == "" || strings.HasPrefix(ev.SessionID, "_title_") {
		return
	}
	if ev.InputTokens > 0 || ev.OutputTokens > 0 || ev.EstimatedUSD > 0 {
		s.workMu.Lock()
		if s.bridgeTurnUsage == nil {
			s.bridgeTurnUsage = make(map[string]bool)
		}
		s.bridgeTurnUsage[ev.SessionID] = true
		s.workMu.Unlock()
	}
	if s.store != nil {
		_ = s.store.AddSessionUsage(ev.SessionID, ev.InputTokens, ev.OutputTokens, ev.EstimatedUSD)
	}
	_, _ = s.hub.Publish(ev.SessionID, "", "", protocol.EventUsageMetrics, map[string]any{
		"source":           "bridge",
		"provider_id":      ev.ProviderID,
		"model_id":         ev.ModelID,
		"input_tokens":     ev.InputTokens,
		"cached_tokens":    ev.CachedTokens,
		"output_tokens":    ev.OutputTokens,
		"reasoning_tokens": ev.ReasoningTokens,
		"estimated_usd":    ev.EstimatedUSD,
	})
	s.publishSessionUpdated(ev.SessionID)
}

// PublishUpdaterProgress broadcasts updater.ProgressEvent to all connected clients on _node.
func (s *Server) PublishUpdaterProgress(ev updater.ProgressEvent) {
	_, _ = s.hub.Publish(protocol.NodeSessionID, "", "", protocol.EventPackUpdateProgress, map[string]any{
		"stage":    ev.Stage,
		"progress": ev.Progress,
		"message":  ev.Message,
		"version":  ev.Version,
		"error":    ev.Error,
	})
}

// PublishUpdaterStatus broadcasts a pack status event (e.g. pack.updated,
// pack.status_changed, pack.update_available) on _node.
func (s *Server) PublishUpdaterStatus(eventType string, st updater.PackStatus) {
	if s.hub == nil {
		return
	}
	_, _ = s.hub.Publish(protocol.NodeSessionID, "", "", eventType, map[string]any{
		"pack_status": st,
	})
}

// AnnounceStartupPackState publishes pack.updated on _node when the daemon boots
// into a freshly upgraded release, and watches tentative state briefly so clients
// receive pack.status_changed as soon as mewhub-watchdog confirms the release.
func (s *Server) AnnounceStartupPackState(ctx context.Context) {
	if s.updater == nil {
		return
	}
	st := s.updater.Status()
	isFreshUpgrade := st.State == "tentative" ||
		st.Tentative ||
		(st.State != "rolled_back" && st.PreviousVersion != "" && st.PreviousVersion != st.CurrentVersion && st.CurrentVersion == s.packVersion)
	if isFreshUpgrade {
		s.PublishUpdaterStatus(protocol.EventPackUpdated, st)
	}
	if st.Tentative || st.State == "tentative" {
		s.watchTentativeConfirmation(ctx, 1*time.Second, 30*time.Second)
	}
}

func (s *Server) watchTentativeConfirmation(ctx context.Context, pollInterval, maxWait time.Duration) {
	if pollInterval <= 0 {
		pollInterval = 1 * time.Second
	}
	if maxWait <= 0 {
		maxWait = 30 * time.Second
	}
	go func() {
		ticker := time.NewTicker(pollInterval)
		defer ticker.Stop()
		timer := time.NewTimer(maxWait)
		defer timer.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-timer.C:
				return
			case <-ticker.C:
				next := s.updater.Status()
				if !next.Tentative && next.State != "tentative" {
					return
				}
			}
		}
	}()
}

func resolveServerAgentKind(opts Options) string {
	if strings.TrimSpace(opts.AgentKind) != "" {
		return config.NormalizeAgentKind(opts.AgentKind)
	}
	if opts.Config != nil && strings.TrimSpace(opts.Config.AgentKind) != "" {
		return config.NormalizeAgentKind(opts.Config.AgentKind)
	}
	if strings.EqualFold(strings.TrimSpace(opts.DefaultEngineID), engine.EngineClaudeCode) ||
		(opts.Config != nil && strings.EqualFold(strings.TrimSpace(opts.Config.DefaultEngine), engine.EngineClaudeCode)) {
		return config.AgentKindClaude
	}
	if strings.EqualFold(strings.TrimSpace(opts.DefaultEngineID), engine.EngineOpenCode) ||
		(opts.Config != nil && strings.EqualFold(strings.TrimSpace(opts.Config.DefaultEngine), engine.EngineOpenCode)) {
		return config.AgentKindOpenCode
	}
	if opts.Engines != nil {
		_, hasClaude := opts.Engines.Get(engine.EngineClaudeCode)
		_, hasOpenCode := opts.Engines.Get(engine.EngineOpenCode)
		_, hasCodex := opts.Engines.Get(engine.EngineCodexAppServer)
		if hasClaude && !hasCodex && !hasOpenCode {
			return config.AgentKindClaude
		}
		if hasOpenCode && !hasCodex && !hasClaude {
			return config.AgentKindOpenCode
		}
	}
	return config.AgentKindCodex
}

func (s *Server) activeAgentCLIVersion(packSt updater.PackStatus) string {
	if v := strings.TrimSpace(packSt.AgentCLIVersion); v != "" {
		return v
	}
	switch s.agentKind {
	case config.AgentKindClaude:
		return firstNonEmpty(packSt.ClaudeVersion, s.claudeVersion)
	case config.AgentKindOpenCode:
		return firstNonEmpty(packSt.OpenCodeVersion, s.openCodeVersion)
	default:
		return firstNonEmpty(packSt.CodexVersion, s.codexVersion)
	}
}

func (s *Server) fallbackPackStatus(policy updater.UpdatePolicy) updater.PackStatus {
	cliVer := s.codexVersion
	codexVer := s.codexVersion
	switch s.agentKind {
	case config.AgentKindClaude:
		cliVer = s.claudeVersion
		codexVer = ""
	case config.AgentKindOpenCode:
		cliVer = s.openCodeVersion
		codexVer = ""
	}
	return updater.PackStatus{
		CurrentVersion:  s.packVersion,
		CodexVersion:    codexVer,
		AgentKind:       s.agentKind,
		ClaudeVersion:   s.claudeVersion,
		OpenCodeVersion: s.openCodeVersion,
		AgentCLIVersion: cliVer,
		Channel:         policy.Channel,
		ProtocolVersion: protocol.ProtocolVersion,
		State:           "confirmed",
		Policy:          policy,
	}
}

func (s *Server) collectSkillsDirs(workspaceID, workPath string) []string {
	seen := make(map[string]struct{})
	var dirs []string
	add := func(dir string) {
		dir = strings.TrimSpace(dir)
		if dir == "" {
			return
		}
		cleaned := filepath.Clean(dir)
		if _, dup := seen[cleaned]; dup {
			return
		}
		seen[cleaned] = struct{}{}
		dirs = append(dirs, cleaned)
	}

	// Lowest priority first because syncClaudeSkillCommands overwrites on collision:
	// ~/.codex/skills < workspace skills < custom/vault SkillsDir.
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		add(filepath.Join(home, ".codex", "skills"))
	}

	wsID := strings.TrimSpace(workspaceID)
	if wsID == NoProjectWorkspaceID || wsID == "." {
		wsID = ""
	}
	addWorkspaceDirs := func(wp string) {
		wp = strings.TrimSpace(wp)
		if wp == "" {
			return
		}
		add(filepath.Join(wp, "skills"))
		add(filepath.Join(wp, ".codex", "skills"))
		add(filepath.Join(wp, ".agents", "skills"))
	}
	if wsID != "" {
		if ws, err := s.resolveWorkspace(wsID); err == nil {
			addWorkspaceDirs(ws.Path)
		}
		if workPath != "" {
			addWorkspaceDirs(workPath)
		}
	} else {
		s.cfgMu.Lock()
		wsList := append([]string(nil), workspacePathsLocked(s)...)
		s.cfgMu.Unlock()
		for _, wp := range wsList {
			addWorkspaceDirs(wp)
		}
	}

	add(s.paths.SkillsDir)
	return dirs
}

// CapabilitiesPayload constructs the node capabilities snapshot shared by connect and /api/v1/node/capabilities.
func (s *Server) CapabilitiesPayload() map[string]any {
	var vaultSum vault.VaultSummary
	if s.vault != nil {
		vaultSum = s.vault.Summary()
	}
	var packSt updater.PackStatus
	if s.updater != nil {
		packSt = s.updater.Status()
		if packSt.AgentKind == "" {
			packSt.AgentKind = s.agentKind
		}
		if packSt.ClaudeVersion == "" {
			packSt.ClaudeVersion = s.claudeVersion
		}
		if packSt.OpenCodeVersion == "" {
			packSt.OpenCodeVersion = s.openCodeVersion
		}
		if packSt.AgentCLIVersion == "" {
			packSt.AgentCLIVersion = s.activeAgentCLIVersion(packSt)
		}
	} else {
		packSt = s.fallbackPackStatus(s.fallbackUpdatePolicy())
	}
	if s.agentKind != config.AgentKindCodex {
		packSt.CodexVersion = ""
	}

	s.cfgMu.Lock()
	wsCopy := append([]config.WorkspaceConfig(nil), s.cfg.Workspaces...)
	sandboxNet := s.cfg.EffectiveSandboxNetwork()
	s.cfgMu.Unlock()

	enrichCtx, enrichCancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	enrichedWS := make([]workspaceResponse, 0, len(wsCopy))
	for _, ws := range wsCopy {
		enrichedWS = append(enrichedWS, enrichWorkspace(enrichCtx, ws))
	}
	enrichCancel()

	claudeVer := firstNonEmpty(packSt.ClaudeVersion, s.claudeVersion)
	openCodeVer := firstNonEmpty(packSt.OpenCodeVersion, s.openCodeVersion)
	agentCLIVer := s.activeAgentCLIVersion(packSt)
	features := []string{
		"e2ee_sync_v1",
		"dpop_ed25519",
		"responses_bridge_v1",
		"offline_pack_upload",
		"graceful_drain",
		"shadow_git_snapshot",
		"preview_proxy_ws",
		"ultra_multi_agent",
		"full_bypass_policy",
		"skills_crud_v1",
		"github_git_ops_v1",
		"cloud_git_config_v1",
		"node_metrics_v1",
		"storage_mgmt_v1",
		"auto_update_v1",
		"file_download_v1",
		"cloud_read_state_v1",
		"agent_transcript_v1",
		"codex_full_parity_v1",
	}
	_, hasCodex := s.engines.Get(engine.EngineCodexAppServer)
	if s.agentKind == config.AgentKindCodex || hasCodex {
		features = append(features, "codex_slash_v1")
	}
	_, hasClaude := s.engines.Get(engine.EngineClaudeCode)
	if s.agentKind == config.AgentKindClaude || hasClaude {
		features = append(features, "claude_code_v1")
	}
	_, hasOpenCode := s.engines.Get(engine.EngineOpenCode)
	if s.agentKind == config.AgentKindOpenCode || hasOpenCode {
		features = append(features, "opencode_v1")
	}

	return map[string]any{
		"node_id":                 s.cfg.NodeID,
		"node_name":               s.cfg.NodeName,
		"protocol_version":        protocol.ProtocolVersion,
		"pack_version":            packSt.CurrentVersion,
		"agent_kind":              s.agentKind,
		"default_engine_id":       s.defaultEngineID,
		"codex_version":           packSt.CodexVersion,
		"claude_version":          claudeVer,
		"opencode_version":        openCodeVer,
		"agent_cli_version":       agentCLIVer,
		"available_pack_version":  packSt.AvailableVersion,
		"security_tier":           string(s.sandboxProbe.Tier),
		"sandbox_probe":           s.sandboxProbe,
		"vault_mode":              s.cfg.VaultMode,
		"vault":                   vaultSum,
		"pack_status":             packSt,
		"low_memory_mode":         s.cfg.LowMemoryMode,
		"default_approval_policy": s.cfg.DefaultApprovalPolicy,
		"sandbox_network":         sandboxNet,
		"engines":                 s.engines.ListCapabilities(),
		"workspaces":              enrichedWS,
		"draining":                s.draining.Load(),
		"features":                features,
	}
}

func (s *Server) registerRoutes() {
	// Public health, readiness, auth connect, and ephemeral web preview tunnel.
	s.mux.HandleFunc("GET /healthz", s.handleHealthz)
	s.mux.HandleFunc("GET /readyz", s.handleReadyz)
	s.mux.HandleFunc("POST /api/v1/auth/connect", s.handleAuthConnect)
	s.mux.HandleFunc("POST /api/v1/auth/refresh", s.handleAuthRefresh)
	s.mux.Handle("/p/", s.previews)

	// Authenticated routes (Bearer + X-MewHub-DPoP).
	s.mux.HandleFunc("GET /api/v1/node/capabilities", s.requireAuth(s.handleCapabilities))
	s.mux.HandleFunc("PUT /api/v1/node/config", s.requireAuth(s.handleUpdateNodeConfig))
	s.mux.HandleFunc("PATCH /api/v1/node/config", s.requireAuth(s.handleUpdateNodeConfig))
	s.mux.HandleFunc("GET /api/v1/node/metrics", s.requireAuth(s.handleNodeMetrics))
	s.mux.HandleFunc("GET /api/v1/node/git", s.requireAuth(s.handleGetNodeGitConfig))
	s.mux.HandleFunc("PUT /api/v1/node/git", s.requireAuth(s.handlePutNodeGitConfig))
	s.mux.HandleFunc("DELETE /api/v1/node/git", s.requireAuth(s.handleDeleteNodeGitConfig))
	s.mux.HandleFunc("POST /api/v1/node/git/check", s.requireAuth(s.handleCheckNodeGitConfig))
	s.mux.HandleFunc("POST /api/v1/node/git/install", s.requireAuth(s.handleInstallNodeGit))
	s.mux.HandleFunc("GET /api/v1/capabilities", s.requireAuth(s.handleCapabilities))
	s.mux.HandleFunc("GET /api/v1/devices", s.requireAuth(s.handleListDevices))
	s.mux.HandleFunc("DELETE /api/v1/devices/{device_id}", s.requireAuth(s.handleRevokeDevice))

	// Storage overview, scratch cache browser, workspace cleaning, and pruning.
	s.mux.HandleFunc("GET /api/v1/storage/overview", s.requireAuth(s.handleStorageOverview))
	s.mux.HandleFunc("GET /api/v1/storage/scratch", s.requireAuth(s.handleListScratch))
	s.mux.HandleFunc("GET /api/v1/storage/scratch/file", s.requireAuth(s.handleReadScratchFile))
	s.mux.HandleFunc("GET /api/v1/storage/scratch/download", s.requireAuth(s.handleScratchFileDownload))
	s.mux.HandleFunc("DELETE /api/v1/storage/scratch", s.requireAuth(s.handleDeleteScratch))
	s.mux.HandleFunc("POST /api/v1/storage/workspaces/{wid}/clean", s.requireAuth(s.handleCleanWorkspace))
	s.mux.HandleFunc("POST /api/v1/storage/prune", s.requireAuth(s.handleStoragePrune))

	// Realtime channels.
	s.mux.HandleFunc("GET /api/v1/ws", s.requireAuth(s.handleWS))
	s.mux.HandleFunc("GET /api/v1/events/sse", s.requireAuth(s.handleSSE))
	s.mux.HandleFunc("POST /api/v1/rpc", s.requireAuth(s.handleRPC))

	// Sessions, multi-agent orchestration, approvals, and blobs.
	s.mux.HandleFunc("GET /api/v1/agents", s.requireAuth(s.handleListAllAgents))
	s.mux.HandleFunc("GET /api/v1/sessions", s.requireAuth(s.handleListSessions))
	s.mux.HandleFunc("POST /api/v1/sessions", s.requireAuth(s.handleCreateSession))
	s.mux.HandleFunc("POST /api/v1/sessions/bulk-delete", s.requireAuth(s.handleBulkDeleteSessions))
	s.mux.HandleFunc("GET /api/v1/sessions/{sid}", s.requireAuth(s.handleGetSession))
	s.mux.HandleFunc("PATCH /api/v1/sessions/{sid}", s.requireAuth(s.handleUpdateSession))
	s.mux.HandleFunc("DELETE /api/v1/sessions/{sid}", s.requireAuth(s.handleArchiveSession))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/read", s.requireAuth(s.handleMarkSessionRead))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/unarchive", s.requireAuth(s.handleUnarchiveSession))
	s.mux.HandleFunc("GET /api/v1/sessions/{sid}/events", s.requireAuth(s.handleSessionEvents))
	s.mux.HandleFunc("GET /api/v1/sessions/{sid}/agents", s.requireAuth(s.handleListSessionAgents))
	s.mux.HandleFunc("GET /api/v1/sessions/{sid}/agents/{aid}", s.requireAuth(s.handleGetSessionAgent))
	s.mux.HandleFunc("GET /api/v1/sessions/{sid}/agents/{aid}/events", s.requireAuth(s.handleGetSessionAgentEvents))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/agents", s.requireAuth(s.handleSpawnSessionAgent))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/agents/{aid}/cancel", s.requireAuth(s.handleCancelSessionAgent))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/attachments", s.requireAuth(s.handleUploadSessionAttachment))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/turns", s.requireAuth(s.handleStartTurnREST))
	s.mux.HandleFunc("GET /api/v1/sessions/{sid}/queue", s.requireAuth(s.handleListQueueREST))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/queue", s.requireAuth(s.handleEnqueueQueueREST))
	s.mux.HandleFunc("PATCH /api/v1/sessions/{sid}/queue/{qid}", s.requireAuth(s.handleEditQueueREST))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/queue/{qid}/pop", s.requireAuth(s.handlePopQueueREST))
	s.mux.HandleFunc("DELETE /api/v1/sessions/{sid}/queue/{qid}", s.requireAuth(s.handleDeleteQueueREST))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/queue/{qid}/steer", s.requireAuth(s.handleSteerQueueREST))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/steer", s.requireAuth(s.handleSteerREST))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/interrupt", s.requireAuth(s.handleInterruptREST))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/fork", s.requireAuth(s.handleForkREST))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/compact", s.requireAuth(s.handleCompactSession))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/review", s.requireAuth(s.handleReviewSession))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/revert", s.requireAuth(s.handleRevertSession))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/shell", s.requireAuth(s.handleSessionShell))
	s.mux.HandleFunc("GET /api/v1/sessions/{sid}/mcp", s.requireAuth(s.handleSessionMCPStatus))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/mcp/reload", s.requireAuth(s.handleSessionMCPReload))
	s.mux.HandleFunc("GET /api/v1/sessions/{sid}/terminals", s.requireAuth(s.handleListBackgroundTerminals))
	s.mux.HandleFunc("DELETE /api/v1/sessions/{sid}/terminals/{pid}", s.requireAuth(s.handleTerminateBackgroundTerminal))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/terminals/clean", s.requireAuth(s.handleCleanBackgroundTerminals))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/kill", s.requireAuth(s.handleKillSessionREST))
	s.mux.HandleFunc("POST /api/v1/sessions/{sid}/budget/topup", s.requireAuth(s.handleBudgetTopUp))
	s.mux.HandleFunc("POST /api/v1/approvals/{aid}/respond", s.requireAuth(s.handleApprovalRespondREST))
	s.mux.HandleFunc("GET /api/v1/blobs/{hash}", s.requireAuth(s.handleReadBlob))

	// Skills discovery & CRUD.
	s.mux.HandleFunc("GET /api/v1/skills", s.requireAuth(s.handleListSkills))
	s.mux.HandleFunc("GET /api/v1/skills/{$}", s.requireAuth(s.handleListSkills))
	s.mux.HandleFunc("POST /api/v1/skills", s.requireAuth(s.handleCreateSkill))
	s.mux.HandleFunc("PUT /api/v1/skills/{slug}", s.requireAuth(s.handleUpdateSkill))
	s.mux.HandleFunc("DELETE /api/v1/skills/{slug}", s.requireAuth(s.handleDeleteSkill))

	// E2EE Vault Sync.
	s.mux.HandleFunc("GET /api/v1/sync/status", s.requireAuth(s.handleSyncStatus))
	s.mux.HandleFunc("POST /api/v1/sync/snapshot", s.requireAuth(s.handleSyncSnapshot))
	s.mux.HandleFunc("POST /api/v1/sync/delta", s.requireAuth(s.handleSyncDelta))
	s.mux.HandleFunc("POST /api/v1/sync/revoke", s.requireAuth(s.handleSyncRevoke))
	s.mux.HandleFunc("GET /api/v1/sync/conflicts", s.requireAuth(s.handleListConflicts))
	s.mux.HandleFunc("POST /api/v1/sync/conflicts/resolve", s.requireAuth(s.handleResolveConflict))
	s.mux.HandleFunc("POST /api/v1/sync/conflicts/{entity_id}/resolve", s.requireAuth(s.handleResolveConflict))

	// Workspaces, Files, Git, GitHub PRs, Previews.
	s.mux.HandleFunc("GET /api/v1/fs/dirs", s.requireAuth(s.handleListRemoteDirs))
	s.mux.HandleFunc("GET /api/v1/workspaces", s.requireAuth(s.handleListWorkspaces))
	s.mux.HandleFunc("POST /api/v1/workspaces", s.requireAuth(s.handleAddWorkspace))
	s.mux.HandleFunc("POST /api/v1/workspaces/adopt", s.requireAuth(s.handleAdoptWorkspace))
	s.mux.HandleFunc("POST /api/v1/workspaces/purge-orphan", s.requireAuth(s.handlePurgeOrphanWorkspace))
	s.mux.HandleFunc("PATCH /api/v1/workspaces/{wid}", s.requireAuth(s.handleUpdateWorkspace))
	s.mux.HandleFunc("PUT /api/v1/workspaces/{wid}", s.requireAuth(s.handleUpdateWorkspace))
	s.mux.HandleFunc("DELETE /api/v1/workspaces/{wid}", s.requireAuth(s.handleDeleteWorkspace))
	s.mux.HandleFunc("GET /api/v1/workspaces/{wid}/tree", s.requireAuth(s.handleWorkspaceTree))
	s.mux.HandleFunc("GET /api/v1/workspaces/{wid}/file", s.requireAuth(s.handleWorkspaceFileRead))
	s.mux.HandleFunc("GET /api/v1/workspaces/download", s.requireAuth(s.handleWorkspaceFileDownload))
	s.mux.HandleFunc("GET /api/v1/workspaces/{wid}/download", s.requireAuth(s.handleWorkspaceFileDownload))
	s.mux.HandleFunc("PUT /api/v1/workspaces/{wid}/file", s.requireAuth(s.handleWorkspaceFileWrite))
	s.mux.HandleFunc("POST /api/v1/workspaces/{wid}/uploads", s.requireAuth(s.handleWorkspaceUpload))
	s.mux.HandleFunc("POST /api/v1/workspaces/{wid}/git/init", s.requireAuth(s.handleWorkspaceGitInit))
	s.mux.HandleFunc("GET /api/v1/workspaces/{wid}/git/status", s.requireAuth(s.handleWorkspaceGitStatus))
	s.mux.HandleFunc("GET /api/v1/workspaces/{wid}/git/diff", s.requireAuth(s.handleWorkspaceGitDiff))
	s.mux.HandleFunc("GET /api/v1/workspaces/{wid}/git/log", s.requireAuth(s.handleWorkspaceGitLog))
	s.mux.HandleFunc("POST /api/v1/workspaces/{wid}/git/stage", s.requireAuth(s.handleWorkspaceGitStage))
	s.mux.HandleFunc("POST /api/v1/workspaces/{wid}/git/commit", s.requireAuth(s.handleWorkspaceGitCommit))
	s.mux.HandleFunc("POST /api/v1/workspaces/{wid}/git/push", s.requireAuth(s.handleWorkspaceGitPush))
	s.mux.HandleFunc("POST /api/v1/workspaces/{wid}/git/pull", s.requireAuth(s.handleWorkspaceGitPull))
	s.mux.HandleFunc("GET /api/v1/workspaces/{wid}/git/branches", s.requireAuth(s.handleWorkspaceGitBranches))
	s.mux.HandleFunc("POST /api/v1/workspaces/{wid}/git/checkout", s.requireAuth(s.handleWorkspaceGitCheckout))
	s.mux.HandleFunc("POST /api/v1/workspaces/{wid}/git/sync", s.requireAuth(s.handleWorkspaceGitSync))
	s.mux.HandleFunc("POST /api/v1/workspaces/{wid}/git/checkpoint", s.requireAuth(s.handleWorkspaceCheckpoint))
	s.mux.HandleFunc("POST /api/v1/workspaces/{wid}/git/rollback", s.requireAuth(s.handleWorkspaceRollback))
	s.mux.HandleFunc("POST /api/v1/workspaces/{wid}/git/revert-hunk", s.requireAuth(s.handleWorkspaceRevertHunk))
	s.mux.HandleFunc("POST /api/v1/workspaces/{wid}/github/pr", s.requireAuth(s.handleWorkspaceGitHubPR))
	s.mux.HandleFunc("GET /api/v1/workspaces/{wid}/previews", s.requireAuth(s.handleListPreviews))
	s.mux.HandleFunc("POST /api/v1/workspaces/{wid}/previews", s.requireAuth(s.handleRegisterPreview))
	s.mux.HandleFunc("DELETE /api/v1/workspaces/{wid}/previews/{pid}", s.requireAuth(s.handleDeletePreview))

	// Notifications.
	s.mux.HandleFunc("GET /api/v1/notify/config", s.requireAuth(s.handleGetNotifyConfig))
	s.mux.HandleFunc("PUT /api/v1/notify/config", s.requireAuth(s.handlePutNotifyConfig))
	s.mux.HandleFunc("POST /api/v1/notify/test", s.requireAuth(s.handleNotifyTest))

	// WorkPack updates, drain, wipe, kill switch.
	s.mux.HandleFunc("GET /api/v1/pack/status", s.requireAuth(s.handlePackStatus))
	s.mux.HandleFunc("GET /api/v1/admin/pack/status", s.requireAuth(s.handlePackStatus))
	s.mux.HandleFunc("GET /api/v1/admin/update-policy", s.requireAuth(s.handleGetUpdatePolicy))
	s.mux.HandleFunc("PUT /api/v1/admin/update-policy", s.requireAuth(s.handlePutUpdatePolicy))
	s.mux.HandleFunc("POST /api/v1/admin/upgrade/check", s.requireAuth(s.handleAdminUpgradeCheck))
	s.mux.HandleFunc("POST /api/v1/admin/upgrade", s.requireAuth(s.handleAdminUpgrade))
	s.mux.HandleFunc("PUT /api/v1/admin/upgrade/upload", s.requireAuth(s.handleAdminUpgradeUpload))
	s.mux.HandleFunc("POST /api/v1/admin/upgrade/upload", s.requireAuth(s.handleAdminUpgradeUpload))
	s.mux.HandleFunc("POST /api/v1/admin/rollback", s.requireAuth(s.handleAdminRollback))
	s.mux.HandleFunc("POST /api/v1/admin/drain", s.requireAuth(s.handleAdminDrain))
	s.mux.HandleFunc("POST /api/v1/admin/wipe", s.requireAuth(s.handleAdminWipe))
	s.mux.HandleFunc("POST /api/v1/admin/kill-switch", s.requireAuth(s.handleAdminKillSwitch))
}

type authedHandler func(w http.ResponseWriter, r *http.Request, dev *auth.Device)

func (s *Server) requireAuth(next authedHandler) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		dev, err := s.auth.VerifyRequest(r)
		if err != nil {
			status := http.StatusUnauthorized
			if errors.Is(err, auth.ErrDeviceRevoked) {
				status = http.StatusForbidden
			}
			writeError(w, status, err.Error())
			return
		}
		next(w, r, dev)
	}
}

func (s *Server) dispatchRPC(ctx context.Context, deviceID string, frame protocol.ClientFrame) (any, error) {
	switch frame.Method {
	case "session.create":
		var p struct {
			WorkspaceID     string `json:"workspace_id"`
			Title           string `json:"title"`
			EngineID        string `json:"engine_id"`
			ModelRef        string `json:"model_ref"`
			ApprovalPolicy  string `json:"approval_policy"`
			ReasoningEffort string `json:"reasoning_effort"`
			ExecutionTier   string `json:"execution_tier"`
			Pinned          bool   `json:"pinned"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil {
			return nil, fmt.Errorf("invalid session.create params: %w", err)
		}
		return s.createSessionWithOpts(p.WorkspaceID, p.Title, p.EngineID, p.ModelRef, p.ApprovalPolicy, p.ReasoningEffort, p.ExecutionTier, p.Pinned)

	case "session.list":
		return s.store.ListSessions(false)

	case "session.update":
		var p struct {
			SessionID       string  `json:"session_id"`
			Title           *string `json:"title"`
			ModelRef        *string `json:"model_ref"`
			ApprovalPolicy  *string `json:"approval_policy"`
			ReasoningEffort *string `json:"reasoning_effort"`
			ExecutionTier   *string `json:"execution_tier"`
			Pinned          *bool   `json:"pinned"`
			Archived        *bool   `json:"archived"`
			WorkspaceID     *string `json:"workspace_id"`
			GitBranch       *string `json:"git_branch"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.SessionID == "" {
			return nil, errors.New("session_id is required")
		}
		return s.updateSessionFields(p.SessionID, protocol.SessionUpdate{
			Title:           p.Title,
			ModelRef:        p.ModelRef,
			ApprovalPolicy:  p.ApprovalPolicy,
			ReasoningEffort: p.ReasoningEffort,
			ExecutionTier:   p.ExecutionTier,
			Pinned:          p.Pinned,
			Archived:        p.Archived,
			WorkspaceID:     p.WorkspaceID,
			GitBranch:       p.GitBranch,
		})

	case "session.archive":
		var p struct {
			SessionID string `json:"session_id"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.SessionID == "" {
			return nil, errors.New("session_id is required")
		}
		_ = s.hardKillSession(ctx, p.SessionID)
		if err := s.store.ArchiveSession(p.SessionID); err != nil {
			return nil, err
		}
		_, _ = s.hub.Publish(protocol.NodeSessionID, "", "", protocol.EventSessionArchived, map[string]any{
			"session_id": p.SessionID,
		})
		return map[string]any{"archived": true, "session_id": p.SessionID}, nil

	case "session.fork":
		var p struct {
			SessionID         string `json:"session_id"`
			Title             string `json:"title"`
			CreateGitWorktree bool   `json:"create_git_worktree"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.SessionID == "" {
			return nil, errors.New("session_id is required")
		}
		return s.forkSession(ctx, p.SessionID, p.Title, p.CreateGitWorktree)

	case "turn.start":
		var p struct {
			SessionID       string   `json:"session_id"`
			Text            string   `json:"text"`
			Prompt          string   `json:"prompt"`
			Images          []string `json:"images"`
			Attachments     []string `json:"attachments"`
			ModelID         string   `json:"model_id"`
			ModelRef        string   `json:"model_ref"`
			ReasoningEffort string   `json:"reasoning_effort"`
			ExecutionTier   string   `json:"execution_tier"`
			ApprovalPolicy  string   `json:"approval_policy"`
			ClientMsgID     string   `json:"client_msg_id"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.SessionID == "" {
			return nil, errors.New("session_id is required")
		}
		prompt := p.Prompt
		if prompt == "" {
			prompt = p.Text
		}
		modelRef := p.ModelRef
		if modelRef == "" {
			modelRef = p.ModelID
		}
		clientMsgID := frame.ClientMsgID
		if clientMsgID == "" {
			clientMsgID = p.ClientMsgID
		}
		images := mergeUniqueStrings(p.Images, p.Attachments)
		return s.startTurnOrEnqueue(ctx, p.SessionID, prompt, images, modelRef, p.ReasoningEffort, p.ExecutionTier, p.ApprovalPolicy, clientMsgID)

	case "turn.steer":
		var p struct {
			SessionID   string `json:"session_id"`
			TurnID      string `json:"turn_id"`
			Text        string `json:"text"`
			Instruction string `json:"instruction"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.SessionID == "" {
			return nil, errors.New("session_id is required")
		}
		return s.steerSessionWithMode(ctx, p.SessionID, p.TurnID, firstNonEmpty(p.Text, p.Instruction))

	case "queue.list":
		var p struct {
			SessionID string `json:"session_id"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.SessionID == "" {
			return nil, errors.New("session_id is required")
		}
		if _, err := s.store.GetSession(p.SessionID); err != nil {
			return nil, err
		}
		items, err := s.store.ListQueuedMessages(p.SessionID)
		if err != nil {
			return nil, err
		}
		return map[string]any{
			"session_id":   p.SessionID,
			"items":        items,
			"queued_count": len(items),
		}, nil

	case "queue.enqueue":
		var p struct {
			SessionID       string   `json:"session_id"`
			Text            string   `json:"text"`
			Prompt          string   `json:"prompt"`
			Images          []string `json:"images"`
			Attachments     []string `json:"attachments"`
			ModelID         string   `json:"model_id"`
			ModelRef        string   `json:"model_ref"`
			ReasoningEffort string   `json:"reasoning_effort"`
			ExecutionTier   string   `json:"execution_tier"`
			ApprovalPolicy  string   `json:"approval_policy"`
			ClientMsgID     string   `json:"client_msg_id"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.SessionID == "" {
			return nil, errors.New("session_id is required")
		}
		prompt := p.Prompt
		if prompt == "" {
			prompt = p.Text
		}
		modelRef := p.ModelRef
		if modelRef == "" {
			modelRef = p.ModelID
		}
		clientMsgID := frame.ClientMsgID
		if clientMsgID == "" {
			clientMsgID = p.ClientMsgID
		}
		images := mergeUniqueStrings(p.Images, p.Attachments)
		item, items, err := s.enqueueSessionMessage(p.SessionID, prompt, images, modelRef, p.ReasoningEffort, p.ExecutionTier, p.ApprovalPolicy, clientMsgID)
		if err != nil {
			return nil, err
		}
		return map[string]any{
			"queued":     true,
			"session_id": p.SessionID,
			"queue_item": item,
			"items":      items,
		}, nil

	case "queue.edit":
		var p struct {
			SessionID       string    `json:"session_id"`
			QueueID         string    `json:"queue_id"`
			Prompt          *string   `json:"prompt"`
			Text            *string   `json:"text"`
			Images          *[]string `json:"images"`
			Attachments     *[]string `json:"attachments"`
			ModelRef        *string   `json:"model_ref"`
			ModelID         *string   `json:"model_id"`
			ReasoningEffort *string   `json:"reasoning_effort"`
			ExecutionTier   *string   `json:"execution_tier"`
			ApprovalPolicy  *string   `json:"approval_policy"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.SessionID == "" || p.QueueID == "" {
			return nil, errors.New("session_id and queue_id are required")
		}
		promptPtr := p.Prompt
		if promptPtr == nil {
			promptPtr = p.Text
		}
		imagesPtr := p.Images
		if imagesPtr == nil {
			imagesPtr = p.Attachments
		}
		modelRefPtr := p.ModelRef
		if modelRefPtr == nil {
			modelRefPtr = p.ModelID
		}
		item, items, err := s.editQueuedMessage(p.SessionID, p.QueueID, protocol.QueuePatch{
			Prompt:          promptPtr,
			Images:          imagesPtr,
			ModelRef:        modelRefPtr,
			ReasoningEffort: p.ReasoningEffort,
			ExecutionTier:   p.ExecutionTier,
			ApprovalPolicy:  p.ApprovalPolicy,
		})
		if err != nil {
			return nil, err
		}
		return map[string]any{
			"session_id": p.SessionID,
			"queue_item": item,
			"items":      items,
		}, nil

	case "queue.pop":
		var p struct {
			SessionID string `json:"session_id"`
			QueueID   string `json:"queue_id"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.SessionID == "" || p.QueueID == "" {
			return nil, errors.New("session_id and queue_id are required")
		}
		item, items, err := s.popQueuedMessage(p.SessionID, p.QueueID)
		if err != nil {
			return nil, err
		}
		return map[string]any{
			"session_id": p.SessionID,
			"queue_item": item,
			"items":      items,
		}, nil

	case "queue.delete":
		var p struct {
			SessionID string `json:"session_id"`
			QueueID   string `json:"queue_id"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.SessionID == "" || p.QueueID == "" {
			return nil, errors.New("session_id and queue_id are required")
		}
		item, items, err := s.deleteQueuedMessage(p.SessionID, p.QueueID)
		if err != nil {
			return nil, err
		}
		return map[string]any{
			"ok":         true,
			"deleted":    true,
			"session_id": p.SessionID,
			"queue_id":   p.QueueID,
			"queue_item": item,
			"items":      items,
		}, nil

	case "queue.steer":
		var p struct {
			SessionID string `json:"session_id"`
			QueueID   string `json:"queue_id"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.SessionID == "" || p.QueueID == "" {
			return nil, errors.New("session_id and queue_id are required")
		}
		return s.steerQueuedMessage(ctx, p.SessionID, p.QueueID)

	case "turn.interrupt":
		var p struct {
			SessionID string `json:"session_id"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.SessionID == "" {
			return nil, errors.New("session_id is required")
		}
		return map[string]any{"ok": true}, s.interruptSession(ctx, p.SessionID)

	case "agent.list":
		var p struct {
			SessionID string `json:"session_id"`
		}
		_ = json.Unmarshal(frame.Params, &p)
		if p.SessionID != "" {
			sess, err := s.store.GetSession(p.SessionID)
			if err != nil {
				return nil, err
			}
			agents, active, total := s.listSessionAgents(p.SessionID)
			return map[string]any{
				"agents":         agents,
				"active_count":   active,
				"total_count":    total,
				"execution_tier": engine.NormalizeExecutionTier(sess.ExecutionTier),
			}, nil
		}
		agents := s.listAllAgents()
		active := 0
		for _, a := range agents {
			if isActiveAgentStatus(a.Status) {
				active++
			}
		}
		return map[string]any{"agents": agents, "active_count": active, "total_count": len(agents)}, nil

	case "agent.spawn":
		var p struct {
			SessionID       string `json:"session_id"`
			Name            string `json:"name"`
			Role            string `json:"role"`
			Prompt          string `json:"prompt"`
			ModelRef        string `json:"model_ref"`
			ReasoningEffort string `json:"reasoning_effort"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.SessionID == "" {
			return nil, errors.New("session_id is required")
		}
		rec, err := s.spawnHelperAgent(p.SessionID, p.Name, p.Role, p.Prompt, p.ModelRef, p.ReasoningEffort)
		if err != nil {
			return nil, err
		}
		return map[string]any{"agent": rec}, nil

	case "agent.cancel":
		var p struct {
			SessionID string `json:"session_id"`
			AgentID   string `json:"agent_id"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.SessionID == "" || p.AgentID == "" {
			return nil, errors.New("session_id and agent_id are required")
		}
		rec, err := s.cancelAgent(p.SessionID, p.AgentID)
		if err != nil {
			return nil, err
		}
		return map[string]any{"ok": true, "agent": rec}, nil

	case "approval.respond":
		var p struct {
			ApprovalID  string              `json:"approval_id"`
			SessionID   string              `json:"session_id"`
			Decision    string              `json:"decision"`
			SteerText   string              `json:"steer_text"`
			Feedback    string              `json:"feedback"`
			RulePattern string              `json:"rule_pattern"`
			Answers     map[string][]string `json:"answers"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.ApprovalID == "" {
			return nil, errors.New("approval_id is required")
		}
		return map[string]any{"ok": true}, s.respondApprovalFull(ctx, p.ApprovalID, p.SessionID, p.Decision, firstNonEmpty(p.SteerText, p.Feedback), deviceID, p.Answers, p.RulePattern)

	case "control.kill_switch":
		var p struct {
			Level     string `json:"level"`
			SessionID string `json:"session_id"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil {
			return nil, errors.New("invalid kill_switch params")
		}
		level := sandbox.KillLevel(strings.ToLower(strings.TrimSpace(p.Level)))
		if level == "" {
			level = sandbox.KillSoft
		}
		return map[string]any{"ok": true, "level": level}, s.killSwitch.Trigger(ctx, level, p.SessionID)

	case "node.metrics":
		return s.nodeMetricsSnapshot(), nil

	case "session.compact":
		var p struct {
			SessionID string `json:"session_id"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.SessionID == "" {
			return nil, errors.New("session_id is required")
		}
		return s.compactSession(ctx, p.SessionID)

	case "session.review":
		var p struct {
			SessionID    string `json:"session_id"`
			Instructions string `json:"instructions"`
			BaseBranch   string `json:"base_branch"`
			CommitSHA    string `json:"commit_sha"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.SessionID == "" {
			return nil, errors.New("session_id is required")
		}
		return s.reviewSessionWithTarget(ctx, p.SessionID, p.Instructions, p.BaseBranch, p.CommitSHA)

	case "session.revert":
		var p struct {
			SessionID    string `json:"session_id"`
			BeforeTurnID string `json:"before_turn_id"`
			RevertFiles  bool   `json:"revert_files"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.SessionID == "" {
			return nil, errors.New("session_id is required")
		}
		return s.revertSession(ctx, p.SessionID, p.BeforeTurnID, p.RevertFiles)

	case "session.shell":
		var p struct {
			SessionID string `json:"session_id"`
			Command   string `json:"command"`
			TimeoutMs int64  `json:"timeout_ms"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.SessionID == "" {
			return nil, errors.New("session_id is required")
		}
		return s.runSessionShell(ctx, p.SessionID, p.Command, p.TimeoutMs)

	case "terminal.input":
		var p struct {
			SessionID string `json:"session_id"`
			Data      string `json:"data"`
			Input     string `json:"input"`
			Command   string `json:"command"`
			Text      string `json:"text"`
		}
		if err := json.Unmarshal(frame.Params, &p); err != nil || p.SessionID == "" {
			return nil, errors.New("session_id is required")
		}
		cmd := firstNonEmpty(p.Data, p.Input, p.Command, p.Text)
		cmd = strings.TrimRight(cmd, "\r\n")
		if strings.TrimSpace(cmd) == "" {
			return map[string]any{"ok": true}, nil
		}
		if _, err := s.runSessionShell(ctx, p.SessionID, cmd, 60000); err != nil {
			return nil, err
		}
		return map[string]any{"ok": true}, nil

	case "terminal.resize":
		return map[string]any{"ok": true}, nil

	default:
		return nil, fmt.Errorf("unknown rpc method: %s", frame.Method)
	}
}

func (s *Server) createSession(workspaceID, title, engineID, modelRef, approvalPolicy string) (*protocol.Session, error) {
	return s.createSessionWithOpts(workspaceID, title, engineID, modelRef, approvalPolicy, "", "", false)
}

func (s *Server) createSessionWithOpts(workspaceID, title, engineID, modelRef, approvalPolicy, reasoningEffort, executionTier string, pinned bool) (*protocol.Session, error) {
	s.pruneStaleEmptySessions(titleGenStaleEmpty)
	ws, err := s.resolveWorkspace(workspaceID)
	if err != nil {
		return nil, err
	}
	if engineID == "" {
		engineID = ws.DefaultEngine
	}
	if engineID == "" && s.defaultEngineID != "" {
		if ad, ok := s.engines.Get(s.defaultEngineID); ok && ad.Capabilities().Available {
			engineID = s.defaultEngineID
		}
	}
	if engineID == "" {
		for _, cap := range s.engines.ListCapabilities() {
			if cap.Available && cap.ID != engine.EngineMock {
				engineID = cap.ID
				break
			}
		}
	}
	if engineID == "" {
		if s.defaultEngineID != "" {
			engineID = s.defaultEngineID
		} else {
			engineID = engine.EngineCodexAppServer
		}
	}
	if approvalPolicy == "" {
		approvalPolicy = ws.ApprovalPolicy
	}
	if approvalPolicy == "" {
		approvalPolicy = s.cfg.DefaultApprovalPolicy
	}
	approvalPolicy = engine.NormalizeApprovalPolicy(approvalPolicy)
	rawEffortExplicit := strings.TrimSpace(reasoningEffort) != ""
	tierExplicitUltra := strings.EqualFold(strings.TrimSpace(executionTier), "ultra")
	reasoningEffort = normalizeSessionEffort(reasoningEffort)
	executionTier = engine.NormalizeExecutionTier(executionTier)
	if isOrthogonalTierEngine(engineID) {
		if engine.IsUltraEffort(reasoningEffort) {
			executionTier = "ultra"
			reasoningEffort = "high"
		}
	} else {
		if engine.IsUltraEffort(reasoningEffort) {
			executionTier = "ultra"
		} else if rawEffortExplicit && isStandardEffortLevel(reasoningEffort) && !tierExplicitUltra {
			executionTier = "standard"
		}
	}
	isScratch := ws.ID == NoProjectWorkspaceID
	sessWorkspaceName := ws.Name
	sessWorkspacePath := ws.Path
	if isScratch {
		sessWorkspaceName = ""
		sessWorkspacePath = ""
	}
	metaJSON := "{}"
	if strings.TrimSpace(title) != "" && !protocol.IsPlaceholderSessionTitle(title) {
		if encoded, mErr := json.Marshal(sessionMeta{TitleSource: "user"}); mErr == nil {
			metaJSON = string(encoded)
		}
	}
	if title == "" {
		if isScratch {
			title = "Scratch session"
		} else {
			title = "Work session in " + ws.Name
		}
	}

	var branch string
	if !isScratch {
		if st, stErr := workspace.GitStatus(context.Background(), ws.Path); stErr == nil && st.IsGitRepo {
			branch = st.Branch
		}
	}

	sess, err := s.store.CreateSession(protocol.Session{
		WorkspaceID:     ws.ID,
		WorkspaceName:   sessWorkspaceName,
		WorkspacePath:   sessWorkspacePath,
		GitBranch:       branch,
		Title:           title,
		EngineID:        engineID,
		State:           protocol.SessionStateIdle,
		ModelRef:        modelRef,
		ApprovalPolicy:  approvalPolicy,
		ReasoningEffort: reasoningEffort,
		ExecutionTier:   executionTier,
		Pinned:          pinned,
		MetaJSON:        metaJSON,
	})
	if err != nil {
		return nil, err
	}
	// Do not append session.state_changed to the new session's own stream here:
	// keeping last_seq == 0 lets clients and PATCH /sessions/{sid} treat a fresh
	// session as empty and rebindable. EventSessionCreated on _node carries initial state.
	_, _ = s.hub.Publish(protocol.NodeSessionID, "", "", protocol.EventSessionCreated, map[string]any{
		"session": sess,
	})
	return sess, nil
}

func (s *Server) updateSession(sessionID string, title, modelRef, approvalPolicy *string) (*protocol.Session, error) {
	return s.updateSessionFields(sessionID, protocol.SessionUpdate{
		Title:          title,
		ModelRef:       modelRef,
		ApprovalPolicy: approvalPolicy,
	})
}

// ErrSessionNotRebindable is returned when attempting to change workspace_id on a non-empty or non-idle session.
var ErrSessionNotRebindable = errors.New("workspace can only be changed on an empty idle session")

func (s *Server) updateSessionFields(sessionID string, opts protocol.SessionUpdate) (*protocol.Session, error) {
	var loadedSess *protocol.Session
	externalTitleUpdate := opts.Title != nil && !protocol.IsPlaceholderSessionTitle(*opts.Title)
	if opts.WorkspaceID != nil {
		sess, err := s.store.GetSession(sessionID)
		if err != nil {
			return nil, err
		}
		loadedSess = sess
		if sess.HasHistory || sess.State != protocol.SessionStateIdle {
			return nil, ErrSessionNotRebindable
		}
		ws, err := s.resolveWorkspace(*opts.WorkspaceID)
		if err != nil {
			return nil, err
		}
		isScratch := ws.ID == NoProjectWorkspaceID
		targetID := ws.ID
		targetName := ws.Name
		targetPath := ws.Path
		var branch string
		if isScratch {
			targetName = ""
			targetPath = ""
		} else if st, stErr := workspace.GitStatus(context.Background(), ws.Path); stErr == nil && st != nil && st.IsGitRepo {
			if branches, bErr := workspace.GitBranches(context.Background(), ws.Path); bErr == nil && len(branches) > 0 {
				branch = st.Branch
			}
		}
		opts.WorkspaceID = &targetID
		opts.WorkspaceName = &targetName
		opts.WorkspacePath = &targetPath
		if opts.GitBranch == nil {
			opts.GitBranch = &branch
		}
		if opts.Title == nil && protocol.IsPlaceholderSessionTitle(sess.Title) {
			nextTitle := "Work session in " + ws.Name
			if isScratch {
				nextTitle = "Scratch session"
			}
			opts.Title = &nextTitle
		}
	}
	if externalTitleUpdate {
		if loadedSess == nil {
			if sess, sErr := s.store.GetSession(sessionID); sErr == nil {
				loadedSess = sess
			}
		}
		baseMeta := ""
		if opts.MetaJSON != nil {
			baseMeta = *opts.MetaJSON
		} else if loadedSess != nil {
			baseMeta = loadedSess.MetaJSON
		}
		meta := parseSessionMeta(baseMeta)
		meta.TitleSource = "user"
		if encoded, mErr := json.Marshal(meta); mErr == nil {
			str := string(encoded)
			opts.MetaJSON = &str
		}
	}
	if opts.ModelRef != nil && strings.TrimSpace(*opts.ModelRef) != "" {
		pID, mID := s.resolveProviderAndModel(*opts.ModelRef)
		if pID != "" && mID != "" {
			normalized := pID + "/" + mID
			opts.ModelRef = &normalized
		}
	}
	var updatedPolicy string
	hasPolicyUpdate := false
	if opts.ApprovalPolicy != nil {
		updatedPolicy = engine.NormalizeApprovalPolicy(*opts.ApprovalPolicy)
		opts.ApprovalPolicy = &updatedPolicy
		hasPolicyUpdate = true
	}
	tierExplicitUltra := opts.ExecutionTier != nil && strings.EqualFold(strings.TrimSpace(*opts.ExecutionTier), "ultra")
	if opts.ExecutionTier != nil {
		t := engine.NormalizeExecutionTier(*opts.ExecutionTier)
		opts.ExecutionTier = &t
	}
	if opts.ReasoningEffort != nil {
		e := normalizeSessionEffort(*opts.ReasoningEffort)
		orthogonal := false
		if loadedSess != nil {
			orthogonal = isOrthogonalTierEngine(loadedSess.EngineID)
		} else if sess, sErr := s.store.GetSession(sessionID); sErr == nil && sess != nil {
			orthogonal = isOrthogonalTierEngine(sess.EngineID)
		}
		if orthogonal {
			if engine.IsUltraEffort(e) {
				e = "high"
				t := "ultra"
				opts.ExecutionTier = &t
			}
			opts.ReasoningEffort = &e
		} else {
			opts.ReasoningEffort = &e
			if engine.IsUltraEffort(e) {
				t := "ultra"
				opts.ExecutionTier = &t
			} else if isStandardEffortLevel(e) && !tierExplicitUltra {
				t := "standard"
				opts.ExecutionTier = &t
			}
		}
	}
	hasModelUpdate := opts.ModelRef != nil && strings.TrimSpace(*opts.ModelRef) != ""
	hasEffortUpdate := opts.ReasoningEffort != nil
	hasTierUpdate := opts.ExecutionTier != nil

	var updated *protocol.Session
	var err error
	var pendingSnapshot []protocol.PendingApproval
	if hasPolicyUpdate {
		s.apprPolicyMu.Lock()
		updated, err = s.store.UpdateSessionFields(sessionID, opts)
		if err != nil {
			s.apprPolicyMu.Unlock()
			return nil, err
		}
		// 1. Propagate live to active engine worker.
		s.workMu.Lock()
		w := s.workers[sessionID]
		s.workMu.Unlock()
		if apw, ok := w.(engine.ApprovalPolicyWorker); ok {
			apw.SetApprovalPolicy(updatedPolicy)
		}
		if pending, pErr := s.store.ListPendingApprovals(sessionID); pErr == nil {
			pendingSnapshot = pending
		}
		s.apprPolicyMu.Unlock()
	} else {
		updated, err = s.store.UpdateSessionFields(sessionID, opts)
		if err != nil {
			return nil, err
		}
	}

	// 2. Sync queued items whose explicit selection differs from the new live session settings.
	if hasPolicyUpdate || hasModelUpdate || hasEffortUpdate || hasTierUpdate {
		if items, qErr := s.store.ListQueuedMessages(sessionID); qErr == nil {
			changed := false
			for _, qm := range items {
				var patch protocol.QueuePatch
				needsPatch := false
				if hasPolicyUpdate && strings.TrimSpace(qm.ApprovalPolicy) != "" && engine.NormalizeApprovalPolicy(qm.ApprovalPolicy) != updatedPolicy {
					p := updatedPolicy
					patch.ApprovalPolicy = &p
					needsPatch = true
				}
				if hasModelUpdate && strings.TrimSpace(qm.ModelRef) != "" {
					targetModel := s.normalizeQueueModelRef(*opts.ModelRef)
					if s.normalizeQueueModelRef(qm.ModelRef) != targetModel {
						m := targetModel
						patch.ModelRef = &m
						needsPatch = true
					}
				}
				if hasEffortUpdate && strings.TrimSpace(qm.ReasoningEffort) != "" {
					targetEffort := *opts.ReasoningEffort
					if normalizeSessionEffort(qm.ReasoningEffort) != targetEffort {
						e := targetEffort
						patch.ReasoningEffort = &e
						needsPatch = true
					}
				}
				if hasTierUpdate && strings.TrimSpace(qm.ExecutionTier) != "" {
					targetTier := *opts.ExecutionTier
					if engine.NormalizeExecutionTier(qm.ExecutionTier) != targetTier {
						t := targetTier
						patch.ExecutionTier = &t
						needsPatch = true
					}
				}
				if needsPatch {
					if _, uErr := s.store.UpdateQueuedMessage(sessionID, qm.QueueID, patch); uErr == nil {
						changed = true
					}
				}
			}
			if changed {
				if updatedItems, lErr := s.store.ListQueuedMessages(sessionID); lErr == nil {
					s.publishQueueUpdated(sessionID, "edited", "", updatedItems)
				}
			}
		}
	}

	if hasPolicyUpdate {
		// 3. Auto-resolve currently pending approvals matching the new policy.
		for _, pa := range pendingSnapshot {
			s.workMu.Lock()
			isInteractive := s.interactiveApprovals[pa.ApprovalID]
			s.workMu.Unlock()
			if pa.Status != "pending" || pa.Kind == "user_input" || len(pa.Questions) > 0 || isInteractive {
				continue
			}
			riskLvl := sandbox.RiskLevel(pa.RiskLevel)
			if sandbox.ShouldAutoApprove(updatedPolicy, riskLvl) {
				autoDec := "allow_once"
				if sandbox.IsFullBypassPolicy(updatedPolicy) {
					autoDec = "allow_session"
				}
				_ = s.respondApproval(context.Background(), pa.ApprovalID, sessionID, autoDec, "", "policy_auto")
			} else if updatedPolicy == "plan" && riskLvl != sandbox.RiskL0 {
				_ = s.respondApproval(context.Background(), pa.ApprovalID, sessionID, "deny", "Plan mode enabled", "policy_plan")
			}
		}
		if refreshed, rErr := s.store.GetSession(sessionID); rErr == nil && refreshed != nil {
			updated = refreshed
		}
		// Ensure waiting_approval exits cleanly even if a stored approval row was already stale.
		if updated != nil && updated.State == protocol.SessionStateWaitingApproval {
			hasPendingApproval := false
			if remaining, pErr := s.store.ListPendingApprovals(sessionID); pErr == nil {
				for _, pa := range remaining {
					if pa.Status == "pending" && pa.Kind != "user_input" {
						hasPendingApproval = true
						break
					}
				}
			}
			if !hasPendingApproval {
				s.recomputeSessionApprovalState(sessionID)
				if refreshed, rErr := s.store.GetSession(sessionID); rErr == nil && refreshed != nil {
					updated = refreshed
				}
			}
		}
	}
	if opts.Archived != nil && *opts.Archived {
		_, _ = s.hub.Publish(protocol.NodeSessionID, "", "", protocol.EventSessionArchived, map[string]any{
			"session_id": sessionID,
		})
	} else {
		_, _ = s.hub.Publish(protocol.NodeSessionID, "", "", protocol.EventSessionUpdated, map[string]any{
			"session": updated,
		})
	}
	return updated, nil
}

func (s *Server) publishSessionUpdated(sessionID string) {
	if updated, err := s.store.GetSession(sessionID); err == nil && updated != nil && !updated.Archived {
		_, _ = s.hub.Publish(protocol.NodeSessionID, "", "", protocol.EventSessionUpdated, map[string]any{
			"session": updated,
		})
	}
}

func (s *Server) ensureWorker(ctx context.Context, sess *protocol.Session, modelRefOverride, reasoningEffortOverride, executionTierOverride, approvalPolicyOverride string) (engine.Worker, error) {
	return s.ensureWorkerForTurn(ctx, sess, "", modelRefOverride, reasoningEffortOverride, executionTierOverride, approvalPolicyOverride)
}

func (s *Server) ensureWorkerForTurn(ctx context.Context, sess *protocol.Session, startingTurnID, modelRefOverride, reasoningEffortOverride, executionTierOverride, approvalPolicyOverride string) (engine.Worker, error) {
	effectiveRef := strings.TrimSpace(modelRefOverride)
	if effectiveRef == "" {
		effectiveRef = sess.ModelRef
	}
	providerID, modelID := s.resolveProviderAndModel(effectiveRef)

	effectivePolicy := engine.NormalizeApprovalPolicy(firstNonEmpty(approvalPolicyOverride, sess.ApprovalPolicy))
	effectiveTier := engine.NormalizeExecutionTier(firstNonEmpty(executionTierOverride, sess.ExecutionTier))
	rawEffort := strings.ToLower(strings.TrimSpace(reasoningEffortOverride))
	if rawEffort == "" {
		rawEffort = strings.ToLower(strings.TrimSpace(sess.ReasoningEffort))
	}
	if engine.IsUltraEffort(rawEffort) {
		effectiveTier = "ultra"
		if isOrthogonalTierEngine(sess.EngineID) {
			rawEffort = "high"
		}
	}
	normalizedEffort := engine.MapCodexReasoningEffort(rawEffort)
	sandboxClass := engine.NormalizeCodexSandboxMode(effectivePolicy, "")
	s.cfgMu.Lock()
	cfgSandboxNet := s.cfg.EffectiveSandboxNetwork()
	s.cfgMu.Unlock()
	sandboxNet := cfgSandboxNet || sandbox.IsFullBypassPolicy(effectivePolicy)

	wantSig := workerLaunchSig{
		providerID:      providerID,
		modelID:         modelID,
		approvalPolicy:  effectivePolicy,
		sandboxClass:    sandboxClass,
		sandboxNetwork:  sandboxNet,
		executionTier:   effectiveTier,
		reasoningEffort: normalizedEffort,
	}

	s.workMu.Lock()
	existing, hasExisting := s.workers[sess.SessionID]
	prevSig := s.workerSigs[sess.SessionID]
	sameProvider := providerID == "" || prevSig.providerID == "" || prevSig.providerID == providerID
	sameModel := wantSig.modelID == "" || prevSig.modelID == wantSig.modelID
	sameConfig := sameModel &&
		prevSig.approvalPolicy == wantSig.approvalPolicy &&
		prevSig.sandboxClass == wantSig.sandboxClass &&
		prevSig.sandboxNetwork == wantSig.sandboxNetwork &&
		prevSig.executionTier == wantSig.executionTier &&
		prevSig.reasoningEffort == wantSig.reasoningEffort
	tokenValid := true
	if s.tokens != nil {
		tokenValid = false
		if prevSig.sessionToken != "" {
			if scope, ok := s.tokens.Validate(prevSig.sessionToken); ok && time.Until(scope.ExpiresAt) >= 10*time.Minute {
				resolvedProv := providerID
				if s.vault != nil && providerID != "" {
					resolvedProv = s.vault.ResolveProviderID(providerID)
				}
				providerAllowed := providerID == "" || len(scope.AllowedProviders) == 0
				if !providerAllowed {
					for _, ap := range scope.AllowedProviders {
						if ap == providerID || ap == resolvedProv || (s.vault != nil && s.vault.ResolveProviderID(ap) == resolvedProv) {
							providerAllowed = true
							break
						}
					}
				}
				if providerAllowed {
					tokenValid = true
				}
			}
		}
	}
	curActive := s.activeTurns[sess.SessionID]
	hasActiveTurn := curActive != "" && (startingTurnID == "" || curActive != startingTurnID)
	if hasExisting && sameProvider && sameConfig && tokenValid {
		s.workMu.Unlock()
		return existing, nil
	}
	// Never tear down or close a worker that is actively executing another turn.
	if hasExisting && hasActiveTurn {
		s.workMu.Unlock()
		return existing, nil
	}
	if hasExisting {
		delete(s.workers, sess.SessionID)
		delete(s.workerSigs, sess.SessionID)
	}
	s.workMu.Unlock()

	if hasExisting && existing != nil {
		s.expireSessionPendingApprovalsWithWorker(sess.SessionID, existing, "", "worker_restarted")
		_ = existing.Close()
	}

	ws, err := s.resolveWorkspace(sess.WorkspaceID)
	if err != nil {
		return nil, err
	}
	workPath := ws.Path
	if sess.WorktreePath != "" {
		workPath = sess.WorktreePath
	}

	adapter, ok := s.engines.Get(sess.EngineID)
	if !ok {
		return nil, fmt.Errorf("unknown engine %q", sess.EngineID)
	}

	var sessionToken string
	if s.tokens != nil {
		var allowed []string
		if providerID != "" {
			allowed = []string{providerID}
		}
		tok, err := s.tokens.Mint(vault.TokenScope{
			SessionID:        sess.SessionID,
			WorkspaceID:      sess.WorkspaceID,
			AllowedProviders: allowed,
			Budget:           vault.BudgetPolicy{},
			ExpiresAt:        time.Now().Add(2 * time.Hour),
		})
		if err != nil {
			return nil, fmt.Errorf("mint session token: %w", err)
		}
		sessionToken = tok
	}
	wantSig.sessionToken = sessionToken

	var mcps []engine.MCPProxyTarget
	seenMCPIDs := make(map[string]struct{})
	webExplicitlyDisabled := false
	if s.vault != nil && s.proxyAddr != "" {
		for _, m := range s.vault.ListMCPs() {
			if m.ID == "mewhub_web" && !m.Enabled {
				webExplicitlyDisabled = true
			}
			if m.Enabled {
				mcps = append(mcps, engine.MCPProxyTarget{
					ID:   m.ID,
					Name: m.Name,
					URL:  fmt.Sprintf("http://%s/mcp/%s", s.proxyAddr, m.ID),
				})
				seenMCPIDs[m.ID] = struct{}{}
			}
		}
	}
	if s.proxyAddr != "" && !webExplicitlyDisabled {
		if _, dup := seenMCPIDs["mewhub_web"]; !dup {
			mcps = append(mcps, engine.MCPProxyTarget{
				ID:   "mewhub_web",
				Name: "MewHub Web & Research",
				URL:  fmt.Sprintf("http://%s/mcp/mewhub_web", s.proxyAddr),
			})
		}
	}

	codexHome := filepath.Join(s.paths.RuntimesDir, sess.SessionID, "codex_home")
	s.syncSkillsToCodexHome(codexHome, sess.WorkspaceID)

	var codexBin string
	if sess.EngineID != engine.EngineClaudeCode && sess.EngineID != engine.EngineOpenCode {
		cand := filepath.Join(s.paths.CurrentLink, "bin", "codex")
		if _, err := os.Stat(cand); err == nil {
			codexBin = cand
		}
	}

	lcfg := engine.LaunchConfig{
		SessionID:        sess.SessionID,
		WorkspaceID:      sess.WorkspaceID,
		WorkspacePath:    workPath,
		CodexHome:        codexHome,
		CodexBinary:      codexBin,
		ProxyAddr:        s.proxyAddr,
		ProviderID:       providerID,
		ModelID:          modelID,
		ReasoningEffort:  rawEffort,
		ExecutionTier:    effectiveTier,
		SessionToken:     sessionToken,
		ApprovalPolicy:   effectivePolicy,
		SandboxMode:      sandboxClass,
		SandboxNetwork:   sandboxNet,
		MCPServers:       mcps,
		SkillsDirs:       s.collectSkillsDirs(sess.WorkspaceID, workPath),
		ApprovalTimeout:  time.Duration(s.cfg.ApprovalTimeoutSec) * time.Second,
		IdleSleepTimeout: time.Duration(s.cfg.IdleSleepSec) * time.Second,
		GitEnv:           s.currentGitSubprocessEnv(),
	}

	worker, err := adapter.StartWorker(ctx, lcfg, engine.Callbacks{
		OnEvent: func(ev engine.Event) {
			s.handleEngineEvent(sess.SessionID, ev)
		},
		OnApprovalRequest: func(req engine.ApprovalNotice) {
			s.handleEngineApprovalRequest(req)
		},
		OnApprovalResolved: func(approvalID, decision, resolvedBy string) {
			_ = s.store.ResolveApproval(approvalID, "resolved", decision, resolvedBy)
			s.workMu.Lock()
			delete(s.approvalMap, approvalID)
			delete(s.interactiveApprovals, approvalID)
			s.workMu.Unlock()
		},
		OnTitleUpdated: func(title string) {
			s.applyEngineTitleUpdate(sess.SessionID, title)
		},
	})
	if err != nil {
		return nil, err
	}

	meta := parseSessionMeta(sess.MetaJSON)
	if meta.ForkFromThreadID != "" && (sess.ThreadID == "" || isPlaceholderThreadID(sess.ThreadID)) {
		if tid, fErr := worker.ForkThread(ctx, meta.ForkFromThreadID); fErr == nil && tid != "" {
			sess.ThreadID = tid
			_ = s.store.UpdateSessionState(sess.SessionID, sess.State, tid)
			if !isPlaceholderThreadID(tid) {
				s.clearSessionForkOrigin(sess.SessionID)
			}
		}
	} else if sess.ThreadID != "" {
		_ = worker.ResumeThread(ctx, sess.ThreadID)
	} else {
		if tid, err := worker.StartThread(ctx); err == nil && tid != "" {
			sess.ThreadID = tid
			_ = s.store.UpdateSessionState(sess.SessionID, sess.State, tid)
		}
	}

	s.workMu.Lock()
	s.workers[sess.SessionID] = worker
	s.workerSigs[sess.SessionID] = wantSig
	s.workMu.Unlock()
	return worker, nil
}

func (s *Server) startTurn(ctx context.Context, sessionID, prompt string, images []string, modelRef, reasoningEffort, approvalPolicy, clientMsgID string) (map[string]any, error) {
	return s.startTurnWithTier(ctx, sessionID, prompt, images, modelRef, reasoningEffort, "", approvalPolicy, clientMsgID)
}

func (s *Server) publishQueueUpdated(sessionID, action, queueID string, items []protocol.QueuedMessage) {
	if s.hub == nil {
		return
	}
	if items == nil {
		items = []protocol.QueuedMessage{}
	}
	payload := map[string]any{
		"session_id": sessionID,
		"action":     action,
		"items":      items,
		"count":      len(items),
	}
	if queueID != "" {
		payload["queue_id"] = queueID
	}
	_, _ = s.hub.Publish(sessionID, "", "", protocol.EventQueueUpdated, payload)
}

func (s *Server) normalizeQueueModelRef(ref string) string {
	ref = strings.TrimSpace(ref)
	if ref == "" {
		return ""
	}
	pID, mID := s.resolveProviderAndModel(ref)
	if pID != "" && mID != "" {
		return pID + "/" + mID
	}
	return ref
}

func (s *Server) enqueueSessionMessage(sessionID, prompt string, images []string, modelRef, reasoningEffort, executionTier, approvalPolicy, clientMsgID string) (*protocol.QueuedMessage, []protocol.QueuedMessage, error) {
	sess, err := s.store.GetSession(sessionID)
	if err != nil {
		return nil, nil, err
	}
	if strings.TrimSpace(prompt) == "" && len(images) == 0 {
		return nil, nil, errors.New("prompt or images is required")
	}
	if sess.State == protocol.SessionStateIdle {
		s.workMu.Lock()
		idleNoTurn := s.activeTurns[sessionID] == ""
		if idleNoTurn {
			if s.lastTurnPrompt == nil {
				s.lastTurnPrompt = make(map[string]string)
			}
			s.lastTurnPrompt[sessionID] = prompt
		}
		s.workMu.Unlock()
		if idleNoTurn {
			s.maybeApplyFallbackPromptTitle(sess, prompt)
		}
	}
	normModel := s.normalizeQueueModelRef(modelRef)
	normEffort := ""
	if strings.TrimSpace(reasoningEffort) != "" {
		normEffort = normalizeSessionEffort(reasoningEffort)
	}
	normTier := ""
	if strings.TrimSpace(executionTier) != "" {
		normTier = engine.NormalizeExecutionTier(executionTier)
	}
	item, err := s.store.EnqueueMessage(protocol.QueuedMessage{
		SessionID:       sessionID,
		ClientMsgID:     strings.TrimSpace(clientMsgID),
		Prompt:          prompt,
		Images:          images,
		ModelRef:        normModel,
		ReasoningEffort: normEffort,
		ExecutionTier:   normTier,
		ApprovalPolicy:  strings.TrimSpace(approvalPolicy),
	})
	if err != nil {
		return nil, nil, err
	}
	items, err := s.store.ListQueuedMessages(sessionID)
	if err != nil {
		items = []protocol.QueuedMessage{*item}
	}
	s.publishQueueUpdated(sessionID, "enqueued", item.QueueID, items)
	s.publishSessionUpdated(sessionID)
	return item, items, nil
}

func (s *Server) editQueuedMessage(sessionID, queueID string, patch protocol.QueuePatch) (*protocol.QueuedMessage, []protocol.QueuedMessage, error) {
	existing, err := s.store.GetQueuedMessage(sessionID, queueID)
	if err != nil {
		return nil, nil, err
	}
	finalPrompt := existing.Prompt
	if patch.Prompt != nil {
		finalPrompt = *patch.Prompt
	}
	finalImages := existing.Images
	if patch.Images != nil {
		finalImages = *patch.Images
	}
	if strings.TrimSpace(finalPrompt) == "" && len(finalImages) == 0 {
		return nil, nil, errors.New("prompt or images is required")
	}
	if patch.ModelRef != nil {
		norm := s.normalizeQueueModelRef(*patch.ModelRef)
		patch.ModelRef = &norm
	}
	if patch.ReasoningEffort != nil && strings.TrimSpace(*patch.ReasoningEffort) != "" {
		norm := normalizeSessionEffort(*patch.ReasoningEffort)
		patch.ReasoningEffort = &norm
	}
	if patch.ExecutionTier != nil && strings.TrimSpace(*patch.ExecutionTier) != "" {
		norm := engine.NormalizeExecutionTier(*patch.ExecutionTier)
		patch.ExecutionTier = &norm
	}
	if patch.ApprovalPolicy != nil {
		norm := strings.TrimSpace(*patch.ApprovalPolicy)
		patch.ApprovalPolicy = &norm
	}
	updated, err := s.store.UpdateQueuedMessage(sessionID, queueID, patch)
	if err != nil {
		return nil, nil, err
	}
	items, err := s.store.ListQueuedMessages(sessionID)
	if err != nil {
		items = []protocol.QueuedMessage{*updated}
	}
	s.publishQueueUpdated(sessionID, "edited", updated.QueueID, items)
	s.publishSessionUpdated(sessionID)
	return updated, items, nil
}

func (s *Server) popQueuedMessage(sessionID, queueID string) (*protocol.QueuedMessage, []protocol.QueuedMessage, error) {
	popped, remaining, err := s.store.DeleteQueuedMessage(sessionID, queueID)
	if err != nil {
		return nil, nil, err
	}
	s.publishQueueUpdated(sessionID, "popped", queueID, remaining)
	s.publishSessionUpdated(sessionID)
	return popped, remaining, nil
}

func (s *Server) deleteQueuedMessage(sessionID, queueID string) (*protocol.QueuedMessage, []protocol.QueuedMessage, error) {
	deleted, remaining, err := s.store.DeleteQueuedMessage(sessionID, queueID)
	if err != nil {
		return nil, nil, err
	}
	s.publishQueueUpdated(sessionID, "deleted", queueID, remaining)
	s.publishSessionUpdated(sessionID)
	return deleted, remaining, nil
}

func (s *Server) steerQueuedMessage(ctx context.Context, sessionID, queueID string) (map[string]any, error) {
	item, remaining, err := s.store.DeleteQueuedMessage(sessionID, queueID)
	if err != nil {
		return nil, err
	}
	s.publishQueueUpdated(sessionID, "steered", queueID, remaining)
	s.publishSessionUpdated(sessionID)

	res, err := s.steerOrResumeSession(ctx, sessionID, "", item.Prompt, item.Images, item.ModelRef, item.ReasoningEffort, item.ExecutionTier, item.ApprovalPolicy, item.ClientMsgID, true)
	if err != nil {
		if _, rErr := s.store.RequeueMessageFront(*item); rErr == nil {
			restored, _ := s.store.ListQueuedMessages(sessionID)
			s.publishQueueUpdated(sessionID, "enqueued", item.QueueID, restored)
			s.publishSessionUpdated(sessionID)
		}
		return nil, err
	}

	out := map[string]any{
		"ok":         true,
		"steered":    true,
		"session_id": sessionID,
		"queue_id":   queueID,
		"items":      remaining,
		"mode":       res["mode"],
	}
	if tid, ok := res["turn_id"]; ok && tid != nil {
		out["turn_id"] = tid
	}
	if itid, ok := res["interrupted_turn_id"]; ok && itid != nil {
		out["interrupted_turn_id"] = itid
	}
	return out, nil
}

func (s *Server) tryDispatchNextQueuedTurn(sessionID string) {
	if s.draining.Load() {
		return
	}
	if s.store != nil {
		if cnt, err := s.store.CountQueuedMessages(sessionID); err != nil || cnt == 0 {
			return
		}
	}
	s.workMu.Lock()
	if s.draining.Load() || s.shuttingDown || s.activeTurns[sessionID] != "" || s.pendingSteerHandoff[sessionID] != "" {
		s.workMu.Unlock()
		return
	}
	reservedTurnID := "trn_" + uuid.NewString()
	s.activeTurns[sessionID] = reservedTurnID
	s.workMu.Unlock()

	next, remaining, err := s.store.PopNextQueuedMessage(sessionID)
	if err != nil || next == nil {
		s.workMu.Lock()
		if s.activeTurns[sessionID] == reservedTurnID {
			delete(s.activeTurns, sessionID)
		}
		s.workMu.Unlock()
		return
	}

	s.publishQueueUpdated(sessionID, "dispatched", next.QueueID, remaining)
	s.publishSessionUpdated(sessionID)

	s.workMu.Lock()
	if s.shuttingDown || s.draining.Load() {
		if s.activeTurns[sessionID] == reservedTurnID {
			delete(s.activeTurns, sessionID)
		}
		s.workMu.Unlock()
		if _, rErr := s.store.RequeueMessageFront(*next); rErr == nil {
			items, _ := s.store.ListQueuedMessages(sessionID)
			s.publishQueueUpdated(sessionID, "enqueued", next.QueueID, items)
			s.publishSessionUpdated(sessionID)
		}
		return
	}
	s.dispatchWg.Add(1)
	s.workMu.Unlock()

	go func(item protocol.QueuedMessage, turnID string) {
		defer s.dispatchWg.Done()
		_, err := s.startTurnWithInput(context.Background(), turnID, item, "")
		if err != nil {
			s.workMu.Lock()
			if s.activeTurns[item.SessionID] == turnID {
				delete(s.activeTurns, item.SessionID)
			}
			s.workMu.Unlock()
			if _, rErr := s.store.RequeueMessageFront(item); rErr == nil {
				items, _ := s.store.ListQueuedMessages(item.SessionID)
				s.publishQueueUpdated(item.SessionID, "enqueued", item.QueueID, items)
				s.publishSessionUpdated(item.SessionID)
			}
			_, _ = s.hub.Publish(item.SessionID, "", "", protocol.EventSystemNotice, map[string]any{
				"severity": "warning",
				"code":     "queue_dispatch_failed",
				"message":  fmt.Sprintf("Failed to dispatch queued message %s: %v", item.QueueID, err),
			})
		}
	}(*next, reservedTurnID)
}

func (s *Server) startTurnOrEnqueue(ctx context.Context, sessionID, prompt string, images []string, modelRef, reasoningEffort, executionTier, approvalPolicy, clientMsgID string) (map[string]any, error) {
	if s.draining.Load() {
		return nil, errors.New("node is draining for upgrade; new turns temporarily paused")
	}
	if _, err := s.store.GetSession(sessionID); err != nil {
		return nil, err
	}

	s.workMu.Lock()
	busy := s.activeTurns[sessionID] != "" || s.pendingSteerHandoff[sessionID] != ""
	if !busy {
		reservedTurnID := "trn_" + uuid.NewString()
		s.activeTurns[sessionID] = reservedTurnID
		s.workMu.Unlock()
		res, err := s.startTurnReserved(ctx, reservedTurnID, sessionID, prompt, images, modelRef, reasoningEffort, executionTier, approvalPolicy, clientMsgID)
		if err != nil {
			s.workMu.Lock()
			if s.activeTurns[sessionID] == reservedTurnID {
				delete(s.activeTurns, sessionID)
			}
			s.workMu.Unlock()
			return nil, err
		}
		return res, nil
	}
	s.workMu.Unlock()

	item, items, err := s.enqueueSessionMessage(sessionID, prompt, images, modelRef, reasoningEffort, executionTier, approvalPolicy, clientMsgID)
	if err != nil {
		return nil, err
	}
	return map[string]any{
		"queued":     true,
		"queue_item": item,
		"items":      items,
		"session_id": sessionID,
	}, nil
}

func (s *Server) startTurnWithTier(ctx context.Context, sessionID, prompt string, images []string, modelRef, reasoningEffort, executionTier, approvalPolicy, clientMsgID string) (map[string]any, error) {
	if s.draining.Load() {
		return nil, errors.New("node is draining for upgrade; new turns temporarily paused")
	}
	turnID := "trn_" + uuid.NewString()
	s.workMu.Lock()
	s.activeTurns[sessionID] = turnID
	s.workMu.Unlock()
	res, err := s.startTurnReserved(ctx, turnID, sessionID, prompt, images, modelRef, reasoningEffort, executionTier, approvalPolicy, clientMsgID)
	if err != nil {
		s.workMu.Lock()
		if s.activeTurns[sessionID] == turnID {
			delete(s.activeTurns, sessionID)
		}
		s.workMu.Unlock()
		return nil, err
	}
	return res, nil
}

func (s *Server) startTurnReserved(ctx context.Context, turnID, sessionID, prompt string, images []string, modelRef, reasoningEffort, executionTier, approvalPolicy, clientMsgID string) (map[string]any, error) {
	return s.startTurnWithInput(ctx, turnID, protocol.QueuedMessage{
		SessionID: sessionID, Prompt: prompt, Images: images, ModelRef: modelRef,
		ReasoningEffort: reasoningEffort, ExecutionTier: executionTier, ApprovalPolicy: approvalPolicy, ClientMsgID: clientMsgID,
	}, "")
}

// Preserve the reservation across native-to-model fallback. The command was
// already recorded, so the internal instructions must not become another bubble.
func (s *Server) commandFallback(ctx context.Context, sessionID, placeholder, command, input string) (map[string]any, error) {
	s.workMu.Lock()
	if s.activeTurns[sessionID] != placeholder {
		s.workMu.Unlock()
		return nil, ErrTurnAlreadyActive
	}
	turnID := "trn_" + uuid.NewString()
	s.activeTurns[sessionID] = turnID
	delete(s.emittedTurnStarted, sessionID)
	s.workMu.Unlock()
	res, err := s.startTurnWithInput(ctx, turnID, protocol.QueuedMessage{SessionID: sessionID, Prompt: command}, input)
	if err != nil {
		s.releaseCommand(sessionID, turnID)
	}
	return res, err
}

func (s *Server) startTurnWithInput(ctx context.Context, turnID string, msg protocol.QueuedMessage, workerPrompt string) (map[string]any, error) {
	sessionID, prompt, images := msg.SessionID, msg.Prompt, msg.Images
	modelRef, reasoningEffort, executionTier := msg.ModelRef, msg.ReasoningEffort, msg.ExecutionTier
	approvalPolicy, clientMsgID := msg.ApprovalPolicy, msg.ClientMsgID
	if s.draining.Load() {
		return nil, errors.New("node is draining for upgrade; new turns temporarily paused")
	}
	sess, err := s.store.GetSession(sessionID)
	if err != nil {
		return nil, err
	}

	effectiveRef := strings.TrimSpace(modelRef)
	if effectiveRef == "" {
		effectiveRef = sess.ModelRef
	}
	providerID, modelID := s.resolveProviderAndModel(effectiveRef)
	resolvedRef := effectiveRef
	if providerID != "" && modelID != "" {
		resolvedRef = providerID + "/" + modelID
	}

	effectivePolicy := engine.NormalizeApprovalPolicy(firstNonEmpty(approvalPolicy, sess.ApprovalPolicy))
	effortExplicit := strings.TrimSpace(reasoningEffort) != ""
	tierExplicit := strings.TrimSpace(executionTier) != ""
	tierExplicitUltra := strings.EqualFold(strings.TrimSpace(executionTier), "ultra")
	effectiveEffort := normalizeSessionEffort(reasoningEffort)
	if !effortExplicit {
		effectiveEffort = normalizeSessionEffort(sess.ReasoningEffort)
	}
	effectiveTier := engine.NormalizeExecutionTier(firstNonEmpty(executionTier, sess.ExecutionTier))
	if isOrthogonalTierEngine(sess.EngineID) {
		if engine.IsUltraEffort(effectiveEffort) {
			if effortExplicit || !tierExplicit {
				effectiveTier = "ultra"
			}
			effectiveEffort = "high"
		}
	} else {
		if effortExplicit {
			if engine.IsUltraEffort(effectiveEffort) {
				effectiveTier = "ultra"
			} else if isStandardEffortLevel(effectiveEffort) && !tierExplicitUltra {
				effectiveTier = "standard"
			}
		} else if engine.IsUltraEffort(effectiveEffort) && !tierExplicit {
			effectiveTier = "ultra"
		}
	}

	s.workMu.Lock()
	if s.lastTurnPrompt == nil {
		s.lastTurnPrompt = make(map[string]string)
	}
	s.lastTurnPrompt[sessionID] = prompt
	s.workMu.Unlock()

	var upd protocol.SessionUpdate
	metaChanged := false
	meta := parseSessionMeta(sess.MetaJSON)
	if shouldSetFallbackPromptTitle(sess.Title, meta.TitleSource, prompt) {
		if autoTitle := autoTitleFromPrompt(prompt); autoTitle != "" && autoTitle != sess.Title {
			upd.Title = &autoTitle
			meta.TitleSource = "prompt"
			if encoded, mErr := json.Marshal(meta); mErr == nil {
				str := string(encoded)
				upd.MetaJSON = &str
			}
			metaChanged = true
		}
	}
	if resolvedRef != "" && resolvedRef != sess.ModelRef {
		upd.ModelRef = &resolvedRef
		metaChanged = true
	}
	if strings.TrimSpace(approvalPolicy) != "" && effectivePolicy != sess.ApprovalPolicy {
		upd.ApprovalPolicy = &effectivePolicy
		metaChanged = true
	}
	if effortExplicit && effectiveEffort != sess.ReasoningEffort {
		upd.ReasoningEffort = &effectiveEffort
		metaChanged = true
	}
	if effectiveTier != sess.ExecutionTier {
		upd.ExecutionTier = &effectiveTier
		metaChanged = true
	}
	if metaChanged {
		if updated, err := s.store.UpdateSessionFields(sessionID, upd); err == nil && updated != nil {
			sess = updated
			_, _ = s.hub.Publish(protocol.NodeSessionID, "", "", protocol.EventSessionUpdated, map[string]any{
				"session": updated,
			})
		}
	}

	if turnID == "" {
		turnID = "trn_" + uuid.NewString()
	}

	var workPath string
	var createdCheckpointID string
	if ws, err := s.resolveWorkspace(sess.WorkspaceID); err == nil {
		workPath = ws.Path
		if sess.WorktreePath != "" {
			workPath = sess.WorktreePath
		}
		if st, stErr := workspace.GitStatus(ctx, workPath); stErr == nil && st.IsGitRepo && st.Branch != "" && st.Branch != sess.GitBranch {
			br := st.Branch
			if updated, uErr := s.store.UpdateSessionFields(sessionID, protocol.SessionUpdate{GitBranch: &br}); uErr == nil && updated != nil {
				sess = updated
			}
		}
		if cp, err := workspace.CreateShadowCheckpoint(ctx, workPath, turnID); err == nil {
			createdCheckpointID = cp.TurnID
			s.workMu.Lock()
			s.lastTurnCheckpoint[sessionID] = cp.TurnID
			s.workMu.Unlock()
			s.recordTurnCheckpoint(sessionID, turnID, cp.TurnID)
			s.recordSessionBaseTree(sessionID, cp.TurnID, cp.TreeOID)
			_, _ = s.hub.Publish(sessionID, turnID, "", protocol.EventCheckpointCreated, map[string]any{
				"checkpoint_id": cp.TurnID,
				"turn_id":       cp.TurnID,
				"ref_name":      cp.RefName,
				"tree_oid":      cp.TreeOID,
			})
		}
	}

	worker, err := s.ensureWorkerForTurn(ctx, sess, turnID, resolvedRef, effectiveEffort, effectiveTier, effectivePolicy)
	if err != nil {
		return nil, err
	}

	_ = s.store.UpdateSessionState(sessionID, protocol.SessionStateRunning, "")
	_, _ = s.store.MarkSessionRead(sessionID, 0)
	if prev := previewSnippet(prompt); prev != "" {
		_ = s.store.UpdateSessionLastPreview(sessionID, prev)
	}
	_, _ = s.hub.Publish(sessionID, turnID, "", protocol.EventSessionStateChanged, map[string]any{
		"state":   protocol.SessionStateRunning,
		"turn_id": turnID,
	})
	s.publishSessionUpdated(sessionID)

	attachments := images
	if attachments == nil {
		attachments = []string{}
	}
	s.workMu.Lock()
	s.emittedTurnStarted[sessionID] = turnID
	s.activeTurns[sessionID] = turnID
	s.workMu.Unlock()
	// Always send the lifecycle event. Commands already have a user entry.
	started := map[string]any{
		"attachments":      attachments,
		"client_msg_id":    clientMsgID,
		"model_ref":        resolvedRef,
		"reasoning_effort": effectiveEffort,
		"execution_tier":   effectiveTier,
	}
	if workerPrompt == "" {
		started["prompt"], started["text"] = prompt, prompt
		workerPrompt = engine.WorkPrompt(sess.EngineID, effectivePolicy, prompt)
	}
	_, _ = s.hub.Publish(sessionID, turnID, "", protocol.EventTurnStarted, started)

	actualTurnID, err := worker.StartTurn(ctx, engine.TurnRequest{
		TurnID:          turnID,
		Prompt:          workerPrompt,
		Images:          images,
		ModelID:         modelID,
		ReasoningEffort: effectiveEffort,
		ExecutionTier:   effectiveTier,
		ApprovalPolicy:  effectivePolicy,
		ClientMsgID:     clientMsgID,
	})
	if err != nil {
		s.workMu.Lock()
		if s.activeTurns[sessionID] == turnID {
			delete(s.activeTurns, sessionID)
		}
		if s.emittedTurnStarted[sessionID] == turnID {
			delete(s.emittedTurnStarted, sessionID)
		}
		s.workMu.Unlock()
		s.finishTurnAgents(sessionID, turnID, false, err.Error())
		_ = s.store.UpdateSessionState(sessionID, protocol.SessionStateError, "")
		s.reconcileIdleSessionActiveAgents(sessionID)
		_, _ = s.hub.Publish(sessionID, turnID, "", protocol.EventSessionStateChanged, map[string]any{
			"state": protocol.SessionStateError,
		})
		s.publishSessionUpdated(sessionID)
		return nil, err
	}
	if actualTurnID == "" {
		actualTurnID = turnID
	}
	if actualTurnID != turnID {
		s.workMu.Lock()
		if s.activeTurns[sessionID] == turnID {
			s.activeTurns[sessionID] = actualTurnID
		}
		s.workMu.Unlock()
		if createdCheckpointID != "" {
			s.recordTurnCheckpoint(sessionID, actualTurnID, createdCheckpointID)
		}
	}

	return map[string]any{
		"session_id":       sessionID,
		"turn_id":          actualTurnID,
		"state":            protocol.SessionStateRunning,
		"reasoning_effort": effectiveEffort,
		"execution_tier":   effectiveTier,
	}, nil
}

func (s *Server) steerSession(ctx context.Context, sessionID, turnID, text string) error {
	_, err := s.steerSessionWithMode(ctx, sessionID, turnID, text)
	return err
}

func (s *Server) steerSessionWithMode(ctx context.Context, sessionID, turnID, text string) (map[string]any, error) {
	return s.steerOrResumeSession(ctx, sessionID, turnID, text, nil, "", "", "", "", "", false)
}

func isTurnAlreadyFinishedError(err error) bool {
	if err == nil {
		return false
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "no active turn") ||
		strings.Contains(msg, "not running") ||
		strings.Contains(msg, "already completed") ||
		strings.Contains(msg, "already finished") ||
		strings.Contains(msg, "turn finished") ||
		strings.Contains(msg, "unknown turn") ||
		strings.Contains(msg, "turn not found")
}

func (s *Server) steerOrResumeSession(ctx context.Context, sessionID, turnID, text string, images []string, modelRef, reasoningEffort, executionTier, approvalPolicy, clientMsgID string, startIfIdle bool) (map[string]any, error) {
	s.workMu.Lock()
	w, hasWorker := s.workers[sessionID]
	activeTurnID := turnID
	if activeTurnID == "" {
		activeTurnID = s.activeTurns[sessionID]
	}
	s.workMu.Unlock()

	if !hasWorker || w == nil {
		if startIfIdle {
			res, err := s.startTurnWithTier(ctx, sessionID, text, images, modelRef, reasoningEffort, executionTier, approvalPolicy, clientMsgID)
			if err != nil {
				return nil, err
			}
			return map[string]any{
				"ok":         true,
				"steered":    true,
				"mode":       "started",
				"session_id": sessionID,
				"turn_id":    res["turn_id"],
			}, nil
		}
		return nil, errors.New("no active worker for session")
	}

	supportsNativeSteer := false
	if ad, ok := s.engines.Get(w.EngineID()); ok && ad.Capabilities().MidTurnSteer {
		supportsNativeSteer = true
	}

	if activeTurnID == "" {
		if startIfIdle {
			res, err := s.startTurnWithTier(ctx, sessionID, text, images, modelRef, reasoningEffort, executionTier, approvalPolicy, clientMsgID)
			if err != nil {
				return nil, err
			}
			return map[string]any{
				"ok":         true,
				"steered":    true,
				"mode":       "started",
				"session_id": sessionID,
				"turn_id":    res["turn_id"],
			}, nil
		}
		if supportsNativeSteer {
			if err := w.SteerTurn(ctx, turnID, text); err != nil {
				return nil, err
			}
			return map[string]any{
				"ok":         true,
				"steered":    true,
				"mode":       "native",
				"session_id": sessionID,
				"turn_id":    turnID,
			}, nil
		}
		return nil, errors.New("no active turn to steer")
	}

	if supportsNativeSteer {
		err := w.SteerTurn(ctx, activeTurnID, text)
		if err == nil {
			return map[string]any{
				"ok":         true,
				"steered":    true,
				"mode":       "native",
				"session_id": sessionID,
				"turn_id":    activeTurnID,
			}, nil
		}
		s.workMu.Lock()
		turnEnded := s.activeTurns[sessionID] == "" || s.activeTurns[sessionID] != activeTurnID
		if turnEnded || isTurnAlreadyFinishedError(err) {
			if s.activeTurns[sessionID] == activeTurnID {
				delete(s.activeTurns, sessionID)
			}
			s.workMu.Unlock()
			res, startErr := s.startTurnWithTier(ctx, sessionID, text, images, modelRef, reasoningEffort, executionTier, approvalPolicy, clientMsgID)
			if startErr != nil {
				return nil, startErr
			}
			return map[string]any{
				"ok":         true,
				"steered":    true,
				"mode":       "started",
				"session_id": sessionID,
				"turn_id":    res["turn_id"],
			}, nil
		}
		s.workMu.Unlock()
		return nil, err
	}

	// Server-coordinated interrupt-and-resume steer for engines without native MidTurnSteer
	// (e.g. claude-code, opencode, codex-exec, shell).
	s.workMu.Lock()
	s.pendingSteerHandoff[sessionID] = activeTurnID
	s.workMu.Unlock()

	if intErr := w.InterruptTurn(ctx, activeTurnID); intErr != nil {
		s.workMu.Lock()
		stillActive := s.activeTurns[sessionID] == activeTurnID
		if stillActive {
			if s.pendingSteerHandoff[sessionID] == activeTurnID {
				delete(s.pendingSteerHandoff, sessionID)
			}
			s.workMu.Unlock()
			return nil, intErr
		}
		s.workMu.Unlock()
	}

	s.workMu.Lock()
	if s.activeTurns[sessionID] == activeTurnID {
		delete(s.activeTurns, sessionID)
	}
	s.workMu.Unlock()

	_, _ = s.hub.Publish(sessionID, activeTurnID, "", protocol.EventTurnSteered, map[string]any{
		"text":    text,
		"mode":    "interrupt_resume",
		"turn_id": activeTurnID,
	})

	res, err := s.startTurnWithTier(ctx, sessionID, text, images, modelRef, reasoningEffort, executionTier, approvalPolicy, clientMsgID)
	s.workMu.Lock()
	if s.pendingSteerHandoff[sessionID] == activeTurnID {
		delete(s.pendingSteerHandoff, sessionID)
	}
	s.workMu.Unlock()
	if err != nil {
		return nil, err
	}

	return map[string]any{
		"ok":                  true,
		"steered":             true,
		"mode":                "interrupt_resume",
		"session_id":          sessionID,
		"turn_id":             res["turn_id"],
		"interrupted_turn_id": activeTurnID,
	}, nil
}

func (s *Server) interruptSession(ctx context.Context, sessionID string) error {
	s.workMu.Lock()
	w, ok := s.workers[sessionID]
	turnID := s.activeTurns[sessionID]
	delete(s.activeTurns, sessionID)
	delete(s.pendingSteerHandoff, sessionID)
	s.workMu.Unlock()
	s.expireSessionPendingApprovalsWithWorker(sessionID, w, "", "turn_interrupted")
	if !ok {
		return nil
	}
	err := w.InterruptTurn(ctx, turnID)
	s.finishTurnAgents(sessionID, turnID, false, "Interrupted")
	_ = s.store.UpdateSessionState(sessionID, protocol.SessionStateIdle, "")
	s.reconcileIdleSessionActiveAgents(sessionID)
	_, _ = s.hub.Publish(sessionID, turnID, "", protocol.EventSessionStateChanged, map[string]any{
		"state": protocol.SessionStateIdle,
	})
	s.publishSessionUpdated(sessionID)
	return err
}

func (s *Server) hardKillSession(_ context.Context, sessionID string) error {
	s.workMu.Lock()
	w, ok := s.workers[sessionID]
	delete(s.workers, sessionID)
	delete(s.workerSigs, sessionID)
	delete(s.activeTurns, sessionID)
	delete(s.pendingSteerHandoff, sessionID)
	delete(s.emittedTurnStarted, sessionID)
	s.workMu.Unlock()

	s.agentsMu.Lock()
	prefix := sessionID + "\x00"
	for k, cancel := range s.agentCancels {
		if strings.HasPrefix(k, prefix) {
			cancel()
			delete(s.agentCancels, k)
		}
	}
	s.agentsMu.Unlock()

	s.expireSessionPendingApprovalsWithWorker(sessionID, w, "", "kill_switch")
	if ok && w != nil {
		if pid := w.PID(); pid > 0 {
			_ = sandbox.KillProcessGroup(pid, 1500*time.Millisecond)
		}
		_ = w.Close()
	}
	_ = s.store.UpdateSessionState(sessionID, protocol.SessionStateIdle, "")
	_, _ = s.hub.Publish(sessionID, "", "", protocol.EventSessionStateChanged, map[string]any{
		"state":  protocol.SessionStateIdle,
		"reason": "hard_kill",
	})
	s.publishSessionUpdated(sessionID)
	return nil
}

func (s *Server) hardKillAll(ctx context.Context) error {
	s.workMu.Lock()
	sids := make([]string, 0, len(s.workers))
	for sid := range s.workers {
		sids = append(sids, sid)
	}
	s.workMu.Unlock()
	for _, sid := range sids {
		_ = s.hardKillSession(ctx, sid)
	}
	return nil
}

func (s *Server) forkSession(ctx context.Context, sourceSessionID, title string, createWorktree bool) (*protocol.Session, error) {
	src, err := s.store.GetSession(sourceSessionID)
	if err != nil {
		return nil, err
	}
	if title == "" {
		title = src.Title + " (Fork)"
	}

	var worktreePath string
	if createWorktree {
		if ws, err := s.resolveWorkspace(src.WorkspaceID); err == nil {
			branch := "mewhub-fork-" + uuid.NewString()[:8]
			wtDir := filepath.Join(ws.Path, ".mewhub-worktrees", branch)
			if err := workspace.CreateWorktree(ctx, ws.Path, wtDir, branch); err == nil {
				worktreePath = wtDir
			}
		}
	}

	var forkedThreadID string
	metaJSON := "{}"
	isMutatingForkEngine := src.EngineID == engine.EngineClaudeCode || src.EngineID == engine.EngineOpenCode
	if isMutatingForkEngine {
		// NEVER call ForkThread on the live parent worker for Claude Code or OpenCode:
		// both mutate pendingForkFrom/session IDs on the receiver. Instead, store the
		// source thread ID in child metadata and copy transcripts into the child runtime dir.
		srcMeta := parseSessionMeta(src.MetaJSON)
		forkFrom := ""
		if src.ThreadID != "" && !isPlaceholderThreadID(src.ThreadID) {
			forkFrom = src.ThreadID
		} else if srcMeta.ForkFromThreadID != "" {
			forkFrom = srcMeta.ForkFromThreadID
		}
		if forkFrom != "" {
			if src.EngineID == engine.EngineClaudeCode {
				forkedThreadID = "claude_fork_" + uuid.NewString()
			} else {
				forkedThreadID = "ses_pending_" + uuid.NewString()
			}
			childMeta := sessionMeta{
				ForkFromThreadID:  forkFrom,
				ForkFromSessionID: src.SessionID,
			}
			if raw, mErr := json.Marshal(childMeta); mErr == nil {
				metaJSON = string(raw)
			}
		}
	} else {
		s.workMu.Lock()
		srcWorker := s.workers[sourceSessionID]
		s.workMu.Unlock()
		if srcWorker != nil && src.ThreadID != "" {
			if tid, err := srcWorker.ForkThread(ctx, src.ThreadID); err == nil {
				forkedThreadID = tid
			}
		}
	}

	forked, err := s.store.CreateSession(protocol.Session{
		WorkspaceID:     src.WorkspaceID,
		WorkspaceName:   src.WorkspaceName,
		WorkspacePath:   src.WorkspacePath,
		GitBranch:       src.GitBranch,
		Title:           title,
		EngineID:        src.EngineID,
		ThreadID:        forkedThreadID,
		State:           protocol.SessionStateIdle,
		ModelRef:        src.ModelRef,
		ApprovalPolicy:  src.ApprovalPolicy,
		ReasoningEffort: src.ReasoningEffort,
		ExecutionTier:   src.ExecutionTier,
		WorktreePath:    worktreePath,
		MetaJSON:        metaJSON,
	})
	if err != nil {
		return nil, err
	}
	if isMutatingForkEngine && s.paths.RuntimesDir != "" {
		switch src.EngineID {
		case engine.EngineClaudeCode:
			srcProjects := filepath.Join(s.paths.RuntimesDir, src.SessionID, "codex_home", "claude_home", "projects")
			dstProjects := filepath.Join(s.paths.RuntimesDir, forked.SessionID, "codex_home", "claude_home", "projects")
			_ = copyDirRecursive(srcProjects, dstProjects)
		case engine.EngineOpenCode:
			srcData := filepath.Join(s.paths.RuntimesDir, src.SessionID, "codex_home", "opencode_home", "data")
			dstData := filepath.Join(s.paths.RuntimesDir, forked.SessionID, "codex_home", "opencode_home", "data")
			_ = copyDirRecursive(srcData, dstData)
		}
	}
	_, _ = s.hub.Publish(protocol.NodeSessionID, "", "", protocol.EventSessionCreated, map[string]any{
		"session": forked,
	})
	return forked, nil
}

// ErrTurnAlreadyActive is returned with HTTP 409 when an operation cannot run while a turn is active.
var ErrTurnAlreadyActive = statusError{
	code: http.StatusConflict,
	msg:  "a turn is already running in this session; wait for it to finish or interrupt it first",
}

type statusError struct {
	code int
	msg  string
}

func (e statusError) Error() string   { return e.msg }
func (e statusError) HTTPStatus() int { return e.code }

func isReservedPlaceholderTurnID(turnID string) bool {
	return strings.HasPrefix(turnID, "trn_compact_") || strings.HasPrefix(turnID, "trn_review_")
}

// A native command may complete without a model turn. Record the command
// separately, before any native callbacks, and suppress the worker's echo.
func (s *Server) reserveCommand(sessionID, name, args string) (engine.Worker, string, error) {
	s.workMu.Lock()
	if s.activeTurns[sessionID] != "" || s.pendingSteerHandoff[sessionID] != "" {
		s.workMu.Unlock()
		return nil, "", ErrTurnAlreadyActive
	}
	placeholder := "trn_" + name + "_" + uuid.NewString()
	s.activeTurns[sessionID] = placeholder
	s.emittedTurnStarted[sessionID] = placeholder
	w := s.workers[sessionID]
	s.workMu.Unlock()

	text := strings.TrimSpace("/" + name + " " + args)
	_, _ = s.hub.Publish(sessionID, placeholder, "", protocol.EventTurnCommand, map[string]any{"text": text})
	return w, placeholder, nil
}

func (s *Server) releaseCommand(sessionID, placeholder string) {
	s.workMu.Lock()
	defer s.workMu.Unlock()
	if s.activeTurns[sessionID] == placeholder {
		delete(s.activeTurns, sessionID)
	}
	if s.emittedTurnStarted[sessionID] == placeholder {
		delete(s.emittedTurnStarted, sessionID)
	}
	if s.compactTurns[sessionID] == placeholder {
		delete(s.compactTurns, sessionID)
	}
}

func compactNativeNoticeMessage(engineID string) string {
	switch engineID {
	case engine.EngineClaudeCode:
		return "Context compacted natively via Claude Code."
	case engine.EngineOpenCode:
		return "Context compacted natively via OpenCode."
	default:
		return "Context compacted natively via Codex app-server."
	}
}

func (s *Server) markCompactNoticeSeenLocked(turnIDs ...string) {
	if len(s.compactNoticeSeen) > 1024 {
		s.compactNoticeSeen = make(map[string]bool)
	}
	for _, id := range turnIDs {
		if id != "" {
			s.compactNoticeSeen[id] = true
		}
	}
}

func (s *Server) compactSession(ctx context.Context, sessionID string) (map[string]any, error) {
	sess, err := s.store.GetSession(sessionID)
	if err != nil {
		return nil, err
	}
	w, placeholder, err := s.reserveCommand(sessionID, "compact", "")
	if err != nil {
		return nil, err
	}
	if w == nil {
		w, err = s.ensureWorkerForTurn(ctx, sess, placeholder, "", "", "", "")
		if err != nil {
			s.releaseCommand(sessionID, placeholder)
			return nil, err
		}
	}

	msg := compactNativeNoticeMessage(sess.EngineID)

	if acw, ok := w.(engine.AsyncCompactableWorker); ok {
		s.workMu.Lock()
		s.compactTurns[sessionID] = placeholder
		s.workMu.Unlock()

		turnID, async, err := acw.StartCompact(ctx)
		if err == nil {
			if async {
				s.workMu.Lock()
				cur := s.activeTurns[sessionID]
				if cur == "" {
					alreadyNoticed := s.compactNoticeSeen[placeholder] || (turnID != "" && s.compactNoticeSeen[turnID])
					if s.compactTurns[sessionID] == placeholder || (turnID != "" && s.compactTurns[sessionID] == turnID) {
						delete(s.compactTurns, sessionID)
					}
					if !alreadyNoticed {
						s.markCompactNoticeSeenLocked(placeholder, turnID)
					}
					s.workMu.Unlock()
					if !alreadyNoticed {
						_, _ = s.hub.Publish(sessionID, turnID, "", protocol.EventSystemNotice, map[string]any{
							"severity": "info",
							"code":     "context_compacted",
							"message":  msg,
						})
					}
					return map[string]any{"ok": true, "mode": "native", "async": false, "turn_id": turnID}, nil
				}
				if cur == placeholder && turnID != "" {
					s.activeTurns[sessionID] = turnID
				}
				activeTurnID := s.activeTurns[sessionID]
				if activeTurnID != "" {
					s.compactTurns[sessionID] = activeTurnID
				}
				s.workMu.Unlock()
				_ = s.store.UpdateSessionState(sessionID, protocol.SessionStateRunning, "")
				_, _ = s.hub.Publish(sessionID, activeTurnID, "", protocol.EventSessionStateChanged, map[string]any{
					"state":   protocol.SessionStateRunning,
					"turn_id": activeTurnID,
					"mode":    "compact",
				})
				s.publishSessionUpdated(sessionID)
				return map[string]any{"ok": true, "mode": "native", "async": true, "turn_id": activeTurnID}, nil
			}
			s.workMu.Lock()
			alreadyNoticed := s.compactNoticeSeen[placeholder] || (turnID != "" && s.compactNoticeSeen[turnID])
			if s.compactTurns[sessionID] == placeholder || (turnID != "" && s.compactTurns[sessionID] == turnID) {
				delete(s.compactTurns, sessionID)
			}
			if !alreadyNoticed {
				s.markCompactNoticeSeenLocked(placeholder, turnID)
			}
			s.workMu.Unlock()
			s.releaseCommand(sessionID, placeholder)
			if !alreadyNoticed {
				_, _ = s.hub.Publish(sessionID, "", "", protocol.EventSystemNotice, map[string]any{
					"severity": "info",
					"code":     "context_compacted",
					"message":  msg,
				})
			}
			return map[string]any{"ok": true, "mode": "native", "async": false}, nil
		}
		s.workMu.Lock()
		if s.compactTurns[sessionID] == placeholder {
			delete(s.compactTurns, sessionID)
		}
		s.workMu.Unlock()
		if ctx != nil && ctx.Err() != nil {
			s.releaseCommand(sessionID, placeholder)
			return nil, ctx.Err()
		}
	} else if cw, ok := w.(engine.CompactableWorker); ok {
		err := cw.CompactThread(ctx)
		if err == nil {
			s.releaseCommand(sessionID, placeholder)
			_, _ = s.hub.Publish(sessionID, "", "", protocol.EventSystemNotice, map[string]any{
				"severity": "info",
				"code":     "context_compacted",
				"message":  msg,
			})
			return map[string]any{"ok": true, "mode": "native"}, nil
		}
		if ctx != nil && ctx.Err() != nil {
			s.releaseCommand(sessionID, placeholder)
			return nil, ctx.Err()
		}
	}

	if ctx != nil && ctx.Err() != nil {
		s.releaseCommand(sessionID, placeholder)
		return nil, ctx.Err()
	}

	const compactPrompt = "Summarize the conversation so far concisely into a compact handoff context: goals, decisions made, files modified, current status, and open next steps."
	res, err := s.commandFallback(ctx, sessionID, placeholder, "/compact", compactPrompt)
	if err != nil {
		s.releaseCommand(sessionID, placeholder)
		return nil, err
	}
	return map[string]any{
		"ok":      true,
		"mode":    "turn_fallback",
		"turn_id": res["turn_id"],
	}, nil
}

func (s *Server) reviewSession(ctx context.Context, sessionID, instructions, baseBranch string) (map[string]any, error) {
	return s.reviewSessionWithTarget(ctx, sessionID, instructions, baseBranch, "")
}

func (s *Server) reviewSessionWithTarget(ctx context.Context, sessionID, instructions, baseBranch, commitSHA string) (map[string]any, error) {
	if _, err := s.store.GetSession(sessionID); err != nil {
		return nil, err
	}
	instructions = strings.TrimSpace(instructions)
	baseBranch = strings.TrimSpace(baseBranch)
	commitSHA = strings.TrimSpace(commitSHA)

	w, placeholder, err := s.reserveCommand(sessionID, "review", instructions)
	if err != nil {
		return nil, err
	}

	var (
		nativeTurnID string
		nativeOK     bool
	)
	if rtw, ok := w.(engine.ReviewTargetWorker); ok {
		if turnID, err := rtw.StartReviewWithTarget(ctx, instructions, baseBranch, commitSHA); err == nil {
			nativeTurnID = turnID
			nativeOK = true
		}
	} else if commitSHA == "" {
		if rw, ok := w.(engine.ReviewableWorker); ok {
			if turnID, err := rw.StartReview(ctx, instructions, baseBranch); err == nil {
				nativeTurnID = turnID
				nativeOK = true
			}
		}
	}
	if nativeOK {
		s.workMu.Lock()
		cur := s.activeTurns[sessionID]
		if cur == "" {
			s.workMu.Unlock()
			return map[string]any{
				"ok":      true,
				"mode":    "native",
				"turn_id": nativeTurnID,
			}, nil
		}
		if cur == placeholder && nativeTurnID != "" {
			s.activeTurns[sessionID] = nativeTurnID
		}
		activeTurnID := s.activeTurns[sessionID]
		s.workMu.Unlock()
		_ = s.store.UpdateSessionState(sessionID, protocol.SessionStateRunning, "")
		_, _ = s.hub.Publish(sessionID, activeTurnID, "", protocol.EventSessionStateChanged, map[string]any{
			"state":   protocol.SessionStateRunning,
			"turn_id": activeTurnID,
			"mode":    "review",
		})
		s.publishSessionUpdated(sessionID)
		return map[string]any{
			"ok":      true,
			"mode":    "native",
			"turn_id": activeTurnID,
		}, nil
	}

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

	res, err := s.commandFallback(ctx, sessionID, placeholder, strings.TrimSpace("/review "+instructions), prompt.String())
	if err != nil {
		return nil, err
	}
	return map[string]any{
		"ok":      true,
		"mode":    "turn_fallback",
		"turn_id": res["turn_id"],
	}, nil
}

func (s *Server) respondApproval(ctx context.Context, approvalID, sessionID, decision, steerText, deviceID string) error {
	return s.respondApprovalFull(ctx, approvalID, sessionID, decision, steerText, deviceID, nil, "")
}

func (s *Server) respondApprovalWithAnswers(ctx context.Context, approvalID, sessionID, decision, steerText, deviceID string, answers map[string][]string) error {
	return s.respondApprovalFull(ctx, approvalID, sessionID, decision, steerText, deviceID, answers, "")
}

type interactiveApprovalByWorker interface {
	ResolveApprovalWithAnswersBy(ctx context.Context, approvalID, decision, steerText string, answers map[string][]string, resolvedBy string) error
}

const maxResolvedApprovalEvents = 1024

func isURLElicitationRequest(method string, params map[string]any) bool {
	if method != "mcpServer/elicitation/request" || params == nil {
		return false
	}
	return strings.EqualFold(strings.TrimSpace(strFromAny(params["mode"])), "url")
}

func (s *Server) markApprovalResolvedEventLocked(approvalID string) bool {
	if approvalID == "" {
		return true
	}
	if s.resolvedApprovalEvents == nil {
		s.resolvedApprovalEvents = make(map[string]bool)
	}
	if s.resolvedApprovalEvents[approvalID] {
		return false
	}
	for len(s.resolvedApprovalOrder) >= maxResolvedApprovalEvents {
		oldest := s.resolvedApprovalOrder[0]
		s.resolvedApprovalOrder = s.resolvedApprovalOrder[1:]
		delete(s.resolvedApprovalEvents, oldest)
	}
	s.resolvedApprovalEvents[approvalID] = true
	s.resolvedApprovalOrder = append(s.resolvedApprovalOrder, approvalID)
	return true
}

func isStaleApprovalError(err error) bool {
	if err == nil {
		return false
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "not pending") ||
		strings.Contains(msg, "already resolved") ||
		strings.Contains(msg, "closed") ||
		strings.Contains(msg, "stdin unavailable")
}

func (s *Server) expireSessionPendingApprovals(sessionID, turnID, reason string) {
	s.workMu.Lock()
	w := s.workers[sessionID]
	s.workMu.Unlock()
	s.expireSessionPendingApprovalsWithWorker(sessionID, w, turnID, reason)
}

func (s *Server) expireSessionPendingApprovalsWithWorker(sessionID string, w engine.Worker, turnID, reason string) {
	if sessionID == "" {
		return
	}
	if strings.TrimSpace(reason) == "" {
		reason = "cancelled"
	}
	if cw, ok := w.(engine.ApprovalCancellerWorker); ok {
		cw.CancelPendingApprovals(turnID, reason)
	}
	pending, err := s.store.ListPendingApprovals(sessionID)
	if err != nil {
		return
	}
	for _, pa := range pending {
		if pa.Status != "pending" {
			continue
		}
		if turnID != "" && pa.TurnID != "" && pa.TurnID != turnID {
			continue
		}
		if err := s.store.ResolveApproval(pa.ApprovalID, "expired", "cancel", reason); err == nil {
			s.workMu.Lock()
			delete(s.approvalMap, pa.ApprovalID)
			delete(s.interactiveApprovals, pa.ApprovalID)
			shouldPublish := s.markApprovalResolvedEventLocked(pa.ApprovalID)
			s.workMu.Unlock()
			if shouldPublish {
				_, _ = s.hub.Publish(sessionID, pa.TurnID, "", protocol.EventApprovalResolved, map[string]any{
					"approval_id": pa.ApprovalID,
					"decision":    "cancel",
					"resolved_by": reason,
				})
			}
		}
	}
}

func (s *Server) recomputeSessionApprovalState(sessionID string) {
	if sessionID == "" {
		return
	}
	nextState := protocol.SessionStateIdle
	s.workMu.Lock()
	hasActiveTurn := s.activeTurns[sessionID] != ""
	s.workMu.Unlock()
	if hasActiveTurn {
		nextState = protocol.SessionStateRunning
	}
	if remaining, rErr := s.store.ListPendingApprovals(sessionID); rErr == nil {
		hasPendingApproval := false
		hasPendingInput := false
		for _, pa := range remaining {
			if pa.Status != "pending" {
				continue
			}
			if pa.Kind == "user_input" {
				hasPendingInput = true
			} else {
				hasPendingApproval = true
			}
		}
		if hasPendingApproval {
			nextState = protocol.SessionStateWaitingApproval
		} else if hasPendingInput {
			nextState = protocol.SessionStateWaitingInput
		}
	}
	_ = s.store.UpdateSessionState(sessionID, nextState, "")
	_, _ = s.hub.Publish(sessionID, "", "", protocol.EventSessionStateChanged, map[string]any{
		"state": nextState,
	})
	s.publishSessionUpdated(sessionID)
}

func (s *Server) shouldAutoResolveApproval(req engine.ApprovalNotice) (decision, resolvedBy string, should bool) {
	if req.Kind == "user_input" || len(req.Questions) > 0 || isURLElicitationRequest(req.Method, req.RawParams) {
		return "", "", false
	}
	sess, err := s.store.GetSession(req.SessionID)
	if err != nil || sess == nil {
		return "", "", false
	}
	normPolicy := engine.NormalizeApprovalPolicy(sess.ApprovalPolicy)
	riskLvl := sandbox.RiskLevel(req.RiskLevel)
	if sandbox.ShouldAutoApprove(normPolicy, riskLvl) {
		autoDec := "allow_once"
		if sandbox.IsFullBypassPolicy(normPolicy) {
			autoDec = "allow_session"
		}
		return autoDec, "policy_auto", true
	}
	if normPolicy == "plan" && riskLvl != sandbox.RiskL0 {
		return "deny", "policy_plan", true
	}
	return "", "", false
}

func (s *Server) tryAutoResolveApprovalNotice(req engine.ApprovalNotice, autoDec, resolvedBy string) bool {
	s.workMu.Lock()
	w := s.workers[req.SessionID]
	if w == nil {
		s.workMu.Unlock()
		return false
	}
	if s.autoResolveSeen == nil {
		s.autoResolveSeen = make(map[string]bool)
	}
	s.autoResolveSeen[req.ApprovalID] = false
	s.workMu.Unlock()

	steerText := ""
	if resolvedBy == "policy_plan" {
		steerText = "Plan mode enabled"
	}
	var err error
	if iwb, ok := w.(interactiveApprovalByWorker); ok {
		err = iwb.ResolveApprovalWithAnswersBy(context.Background(), req.ApprovalID, autoDec, steerText, nil, resolvedBy)
	} else {
		err = w.ResolveApproval(context.Background(), req.ApprovalID, autoDec, steerText)
	}

	s.workMu.Lock()
	alreadyEmitted := s.autoResolveSeen[req.ApprovalID]
	delete(s.autoResolveSeen, req.ApprovalID)
	shouldPublish := !alreadyEmitted && err == nil && s.markApprovalResolvedEventLocked(req.ApprovalID)
	s.workMu.Unlock()

	if err != nil {
		// If already resolved/closed on the worker, do not persist a stale pending row.
		return isStaleApprovalError(err)
	}
	if shouldPublish {
		_, _ = s.hub.Publish(req.SessionID, req.TurnID, "", protocol.EventApprovalResolved, map[string]any{
			"approval_id": req.ApprovalID,
			"kind":        req.Kind,
			"method":      req.Method,
			"risk_level":  req.RiskLevel,
			"decision":    autoDec,
			"resolved_by": resolvedBy,
		})
	}
	return true
}

func (s *Server) respondApprovalFull(ctx context.Context, approvalID, sessionID, decision, steerText, deviceID string, answers map[string][]string, rulePattern string) error {
	s.workMu.Lock()
	if sessionID == "" {
		sessionID = s.approvalMap[approvalID]
	}
	w, ok := s.workers[sessionID]
	s.workMu.Unlock()

	reconcileStale := func() error {
		turnID := ""
		stillPending := false
		if sessionID == "" {
			if pending, pErr := s.store.ListPendingApprovals(""); pErr == nil {
				for _, pa := range pending {
					if pa.ApprovalID == approvalID {
						sessionID = pa.SessionID
						turnID = pa.TurnID
						stillPending = pa.Status == "pending"
						break
					}
				}
			}
		} else if pending, pErr := s.store.ListPendingApprovals(sessionID); pErr == nil {
			for _, pa := range pending {
				if pa.ApprovalID == approvalID {
					turnID = pa.TurnID
					stillPending = pa.Status == "pending"
					break
				}
			}
		}
		s.workMu.Lock()
		delete(s.approvalMap, approvalID)
		delete(s.interactiveApprovals, approvalID)
		shouldPublish := stillPending && sessionID != "" && s.markApprovalResolvedEventLocked(approvalID)
		s.workMu.Unlock()
		if stillPending {
			_ = s.store.ResolveApproval(approvalID, "expired", "cancel", "stale_reconcile")
			if shouldPublish {
				_, _ = s.hub.Publish(sessionID, turnID, "", protocol.EventApprovalResolved, map[string]any{
					"approval_id": approvalID,
					"decision":    "cancel",
					"resolved_by": "stale_reconcile",
				})
			}
		}
		if sessionID != "" {
			s.recomputeSessionApprovalState(sessionID)
		}
		return nil
	}

	if !ok || w == nil {
		return reconcileStale()
	}
	resolvedBy := "user"
	if deviceID == "policy_auto" || deviceID == "policy_plan" {
		resolvedBy = deviceID
	}
	var err error
	if iwb, ok := w.(interactiveApprovalByWorker); ok {
		err = iwb.ResolveApprovalWithAnswersBy(ctx, approvalID, decision, steerText, answers, resolvedBy)
	} else if iw, ok := w.(engine.InteractiveApprovalWorker); ok {
		err = iw.ResolveApprovalWithAnswers(ctx, approvalID, decision, steerText, answers)
	} else {
		err = w.ResolveApproval(ctx, approvalID, decision, steerText)
	}
	if err != nil {
		if isStaleApprovalError(err) {
			return reconcileStale()
		}
		return err
	}
	if rp := strings.TrimSpace(rulePattern); rp != "" && sessionID != "" {
		s.recordSessionApprovalRule(sessionID, rp)
	}
	_ = s.store.ResolveApproval(approvalID, "resolved", decision, deviceID)
	s.workMu.Lock()
	delete(s.approvalMap, approvalID)
	delete(s.interactiveApprovals, approvalID)
	s.workMu.Unlock()
	s.recomputeSessionApprovalState(sessionID)
	return nil
}

func (s *Server) handleEngineApprovalRequest(req engine.ApprovalNotice) {
	// Defense-in-depth against stale workers or race windows after a live policy switch.
	if dec, rb, ok := s.shouldAutoResolveApproval(req); ok {
		if s.tryAutoResolveApprovalNotice(req, dec, rb) {
			return
		}
	}

	// Re-check under apprPolicyMu to close TOCTOU with concurrent updateSessionFields policy switches.
	s.apprPolicyMu.Lock()
	if dec, rb, ok := s.shouldAutoResolveApproval(req); ok {
		s.apprPolicyMu.Unlock()
		if s.tryAutoResolveApprovalNotice(req, dec, rb) {
			return
		}
		s.apprPolicyMu.Lock()
	}

	isInteractive := req.Kind == "user_input" || len(req.Questions) > 0 || isURLElicitationRequest(req.Method, req.RawParams)
	s.workMu.Lock()
	s.approvalMap[req.ApprovalID] = req.SessionID
	if isInteractive {
		if s.interactiveApprovals == nil {
			s.interactiveApprovals = make(map[string]bool)
		}
		s.interactiveApprovals[req.ApprovalID] = true
	}
	s.workMu.Unlock()

	pa := protocol.PendingApproval{
		ApprovalID:  req.ApprovalID,
		SessionID:   req.SessionID,
		TurnID:      req.TurnID,
		RPCID:       req.RPCID,
		Kind:        req.Kind,
		RiskLevel:   req.RiskLevel,
		RiskReasons: req.RiskReasons,
		Command:     req.Command,
		DiffPreview: req.DiffPreview,
		Title:       req.Title,
		Questions:   req.Questions,
		Status:      "pending",
		ExpiresAt:   req.ExpiresAt,
	}
	if req.RawParams != nil {
		pa.CallID = firstNonEmpty(strFromAny(req.RawParams["call_id"]), strFromAny(req.RawParams["callId"]), strFromAny(req.RawParams["tool_use_id"]))
		pa.Rationale = firstNonEmpty(strFromAny(req.RawParams["rationale"]), strFromAny(req.RawParams["reason"]))
		if args, ok := req.RawParams["mcp_args"]; ok && args != nil {
			pa.MCPArgs = args
		} else if args, ok := req.RawParams["arguments"]; ok && args != nil {
			pa.MCPArgs = args
		} else if args, ok := req.RawParams["input"]; ok && args != nil {
			pa.MCPArgs = args
		}
		if rawAllowed, ok := req.RawParams["allowed_decisions"].([]string); ok && len(rawAllowed) > 0 {
			pa.AllowedDecisions = rawAllowed
		} else if rawAllowed, ok := req.RawParams["allowed_decisions"].([]any); ok {
			for _, item := range rawAllowed {
				if sv, ok := item.(string); ok && sv != "" {
					pa.AllowedDecisions = append(pa.AllowedDecisions, sv)
				}
			}
		}
	}
	_ = s.store.SavePendingApproval(pa)
	nextState := protocol.SessionStateWaitingApproval
	if req.Kind == "user_input" {
		nextState = protocol.SessionStateWaitingInput
	}
	_ = s.store.UpdateSessionState(req.SessionID, nextState, "")
	_, _ = s.hub.Publish(req.SessionID, req.TurnID, "", protocol.EventSessionStateChanged, map[string]any{
		"state":       nextState,
		"approval_id": req.ApprovalID,
	})
	s.publishSessionUpdated(req.SessionID)
	s.apprPolicyMu.Unlock()
}

func (s *Server) refreshWorkspaceDiffStats(sessionID, turnID string) (sessionDiff *workspace.GitDiffResult, turnDiff *workspace.GitDiffResult, branch string, prevFiles int) {
	sess, err := s.store.GetSession(sessionID)
	if err != nil {
		return nil, nil, "", 0
	}
	prevFiles = sess.FilesChanged
	ws, err := s.resolveWorkspace(sess.WorkspaceID)
	if err != nil {
		return nil, nil, "", prevFiles
	}
	workPath := ws.Path
	if sess.WorktreePath != "" {
		workPath = sess.WorktreePath
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	st, stErr := workspace.GitStatus(ctx, workPath)
	if stErr != nil || !st.IsGitRepo {
		return nil, nil, "", prevFiles
	}
	branch = st.Branch
	meta := parseSessionMeta(sess.MetaJSON)
	sessionBaseRef := strings.TrimSpace(meta.SessionBaseTreeOID)
	if sessionBaseRef == "" && strings.TrimSpace(meta.SessionBaseCheckpoint) != "" {
		sessionBaseRef = workspace.ShadowRefPrefix + strings.TrimSpace(meta.SessionBaseCheckpoint)
	}
	if sessionBaseRef == "" {
		sessionDiff = &workspace.GitDiffResult{Files: []workspace.DiffFile{}}
	} else {
		var dErr error
		sessionDiff, dErr = workspace.DiffTreeToWorkingTree(ctx, workPath, sessionBaseRef)
		if dErr != nil {
			return nil, nil, st.Branch, prevFiles
		}
	}
	_ = s.store.UpdateSessionDiffStats(sessionID, sessionDiff.FilesChanged, sessionDiff.TotalAdditions, sessionDiff.TotalDeletions, st.Branch)

	if turnID != "" {
		cpID := strings.TrimSpace(meta.TurnCheckpoints[turnID])
		if cpID == "" {
			s.workMu.Lock()
			cpID = strings.TrimSpace(s.lastTurnCheckpoint[sessionID])
			s.workMu.Unlock()
		}
		if cpID != "" {
			if td, tdErr := workspace.DiffTreeToWorkingTree(ctx, workPath, workspace.ShadowRefPrefix+cpID); tdErr == nil {
				turnDiff = td
			}
		}
	}
	if turnDiff == nil {
		turnDiff = sessionDiff
	}
	return sessionDiff, turnDiff, st.Branch, prevFiles
}

func (s *Server) refreshAndEmitWorkspaceDiff(sessionID, turnID string) {
	s.refreshAndEmitWorkspaceDiffOpt(sessionID, turnID, false)
}

func (s *Server) refreshAndEmitWorkspaceDiffOpt(sessionID, turnID string, skipIfCleanAndPreviouslyClean bool) {
	_ = skipIfCleanAndPreviouslyClean
	sessionDiff, turnDiff, _, prevFiles := s.refreshWorkspaceDiffStats(sessionID, turnID)
	if sessionDiff == nil {
		return
	}
	emitted := sessionDiff
	if turnID != "" && turnDiff != nil {
		emitted = turnDiff
	}
	if emitted.FilesChanged == 0 {
		if sessionDiff.FilesChanged == 0 && prevFiles > 0 {
			_, _ = s.hub.Publish(sessionID, turnID, "", protocol.EventFileDiffUpdated, map[string]any{
				"files":           []workspace.DiffFile{},
				"files_changed":   0,
				"total_additions": 0,
				"total_deletions": 0,
				"_auto_refreshed": true,
				"_replace_all":    true,
			})
		}
		return
	}
	files := emitted.Files
	if files == nil {
		files = []workspace.DiffFile{}
	}
	payload := map[string]any{
		"files":           files,
		"files_changed":   sessionDiff.FilesChanged,
		"total_additions": sessionDiff.TotalAdditions,
		"total_deletions": sessionDiff.TotalDeletions,
		"_auto_refreshed": true,
	}
	if turnID == "" {
		payload["_replace_all"] = true
	}
	_, _ = s.hub.Publish(sessionID, turnID, "", protocol.EventFileDiffUpdated, payload)
}

func (s *Server) handleEngineEvent(sessionID string, ev engine.Event) {
	if ev.Type == "session.thread_updated" {
		if tid, _ := ev.Payload["thread_id"].(string); strings.TrimSpace(tid) != "" {
			if sess, err := s.store.GetSession(sessionID); err == nil && sess != nil && sess.ThreadID != tid {
				_ = s.store.UpdateSessionState(sessionID, sess.State, tid)
				if !isPlaceholderThreadID(tid) {
					s.clearSessionForkOrigin(sessionID)
				}
				s.publishSessionUpdated(sessionID)
			}
		}
		return
	}

	if ev.Type == protocol.EventTurnStarted {
		s.workMu.Lock()
		delete(s.bridgeTurnUsage, sessionID)
		lastCP := s.lastTurnCheckpoint[sessionID]
		prevTurnID, alreadyEmitted := s.emittedTurnStarted[sessionID]
		if alreadyEmitted {
			delete(s.emittedTurnStarted, sessionID)
			if ev.TurnID != "" && prevTurnID != "" && s.activeTurns[sessionID] == prevTurnID {
				s.activeTurns[sessionID] = ev.TurnID
			}
		} else if ev.TurnID != "" {
			if curActive := s.activeTurns[sessionID]; curActive == "" || isReservedPlaceholderTurnID(curActive) {
				s.activeTurns[sessionID] = ev.TurnID
			}
		}
		s.workMu.Unlock()

		codexTurnID := strings.TrimSpace(strFromAny(ev.Payload["codex_turn_id"]))
		syntheticTurnID := strings.TrimSpace(strFromAny(ev.Payload["synthetic_turn_id"]))
		targetCP := firstNonEmpty(syntheticTurnID, lastCP)
		if targetCP != "" {
			if ev.TurnID != "" && ev.TurnID != targetCP {
				s.recordTurnCheckpoint(sessionID, ev.TurnID, targetCP)
			}
			if codexTurnID != "" && codexTurnID != targetCP {
				s.recordTurnCheckpoint(sessionID, codexTurnID, targetCP)
			}
		}
		if alreadyEmitted {
			if !isReservedPlaceholderTurnID(prevTurnID) {
				return
			}
			// Native commands can start a real turn after turn.command. Retain
			// the lifecycle transition, but never echo native model instructions.
			delete(ev.Payload, "prompt")
			delete(ev.Payload, "text")
		}
	}

	if ev.Type == protocol.EventUsageMetrics {
		if src, _ := ev.Payload["source"].(string); src != "bridge" {
			s.workMu.Lock()
			bridgeSaw := s.bridgeTurnUsage[sessionID]
			s.workMu.Unlock()
			if bridgeSaw {
				return
			}
		}
	}

	if ev.Type == protocol.EventFileDiffUpdated {
		if refreshed, _ := ev.Payload["_auto_refreshed"].(bool); !refreshed {
			sessionDiff, turnDiff, _, prevFiles := s.refreshWorkspaceDiffStats(sessionID, ev.TurnID)
			if sessionDiff != nil {
				emitted := turnDiff
				if emitted == nil {
					emitted = sessionDiff
				}
				if emitted.FilesChanged == 0 {
					if sessionDiff.FilesChanged == 0 && prevFiles > 0 {
						_, _ = s.hub.Publish(sessionID, ev.TurnID, "", protocol.EventFileDiffUpdated, map[string]any{
							"files":           []workspace.DiffFile{},
							"files_changed":   0,
							"total_additions": 0,
							"total_deletions": 0,
							"_auto_refreshed": true,
							"_replace_all":    true,
						})
					}
					return
				}
				if ev.Payload == nil {
					ev.Payload = map[string]any{}
				}
				ev.Payload["files"] = emitted.Files
				ev.Payload["files_changed"] = sessionDiff.FilesChanged
				ev.Payload["total_additions"] = sessionDiff.TotalAdditions
				ev.Payload["total_deletions"] = sessionDiff.TotalDeletions
			}
		}
	}

	// Ignore stale terminal events from a superseded turn before persisting/publishing state changes.
	switch ev.Type {
	case protocol.EventTurnCompleted, protocol.EventTurnFailed, protocol.EventTurnInterrupted:
		syntheticTurnID := strings.TrimSpace(strFromAny(ev.Payload["synthetic_turn_id"]))
		s.workMu.Lock()
		handoffTurnID := s.pendingSteerHandoff[sessionID]
		curActive := s.activeTurns[sessionID]
		isHandoffTurn := handoffTurnID != "" && (ev.TurnID == "" || ev.TurnID == handoffTurnID || (syntheticTurnID != "" && handoffTurnID == syntheticTurnID))
		matchesActive := ev.TurnID == curActive || (syntheticTurnID != "" && curActive == syntheticTurnID)
		isStaleSuperseded := !isHandoffTurn && ev.TurnID != "" && curActive != "" && !isReservedPlaceholderTurnID(curActive) && !matchesActive
		if isStaleSuperseded {
			s.workMu.Unlock()
			return
		}
		s.workMu.Unlock()
	case protocol.EventApprovalResolved:
		if aid, _ := ev.Payload["approval_id"].(string); aid != "" {
			s.workMu.Lock()
			if _, tracking := s.autoResolveSeen[aid]; tracking {
				s.autoResolveSeen[aid] = true
			}
			isFirst := s.markApprovalResolvedEventLocked(aid)
			s.workMu.Unlock()
			if !isFirst {
				return
			}
		}
	}

	env, err := s.hub.Publish(sessionID, ev.TurnID, ev.ItemID, ev.Type, ev.Payload)
	if err != nil {
		return
	}

	switch ev.Type {
	case protocol.EventAgentSpawned, protocol.EventAgentUpdated, protocol.EventAgentOutput, protocol.EventAgentCompleted, protocol.EventAgentFailed:
		s.trackAgentEventFromEngine(sessionID, ev.TurnID, ev.ItemID, ev.Type, ev.Payload)
		s.publishSessionUpdated(sessionID)

	case protocol.EventMessageCompleted:
		if txt, _ := ev.Payload["text"].(string); strings.TrimSpace(txt) != "" {
			_ = s.store.UpdateSessionLastPreview(sessionID, previewSnippet(txt))
		}

	case protocol.EventUsageMetrics:
		if src, _ := ev.Payload["source"].(string); src != "bridge" {
			inTok := int64FromAny(ev.Payload["input_tokens"])
			outTok := int64FromAny(ev.Payload["output_tokens"])
			usd := float64FromAny(ev.Payload["estimated_usd"])
			if inTok > 0 || outTok > 0 || usd > 0 {
				_ = s.store.AddSessionUsage(sessionID, inTok, outTok, usd)
				s.publishSessionUpdated(sessionID)
			}
		}

	case protocol.EventApprovalRequested:
		risk, _ := ev.Payload["risk_level"].(string)
		kind, _ := ev.Payload["kind"].(string)
		title := fmt.Sprintf("[%s] Approval Required (%s)", s.cfg.NodeName, risk)
		body := "A remote agent command requires your confirmation in MewHub."
		if kind == "user_input" {
			title = fmt.Sprintf("[%s] Input Required", s.cfg.NodeName)
			body = "A remote agent requested your input in MewHub."
		}
		s.notifier.ScheduleIfUnacked(sessionID, env.Seq, notify.Notification{
			Event: protocol.EventApprovalRequested,
			Title: title,
			Body:  body,
		})

	case protocol.EventToolCompleted:
		status := strings.ToLower(strings.TrimSpace(strFromAny(ev.Payload["status"])))
		isErr, _ := ev.Payload["is_error"].(bool)
		if kind, _ := ev.Payload["kind"].(string); kind == "file_edit" &&
			!isErr && status != "failed" && status != "error" && status != "denied" && status != "declined" && status != "cancelled" {
			s.refreshAndEmitWorkspaceDiff(sessionID, ev.TurnID)
		}
		if status == "failed" {
			sig := fmt.Sprintf("%v:%v", ev.Payload["kind"], ev.Payload["exit_code"])
			if tripped, cnt := s.loopBreaker.RecordFailure(sessionID, sig); tripped {
				_, _ = s.hub.Publish(sessionID, ev.TurnID, "", protocol.EventSystemNotice, map[string]any{
					"severity": "warning",
					"code":     "loop_circuit_breaker",
					"message":  fmt.Sprintf("Spin-loop circuit breaker tripped (%d repeated failures in 60s); interrupting turn", cnt),
				})
				go func() {
					_ = s.interruptSession(context.Background(), sessionID)
				}()
			}
		}

	case protocol.EventSystemNotice:
		if strFromAny(ev.Payload["code"]) == "context_compacted" {
			s.workMu.Lock()
			if ev.TurnID != "" {
				s.markCompactNoticeSeenLocked(ev.TurnID)
			}
			if ct := s.compactTurns[sessionID]; ct != "" && (ev.TurnID == "" || ev.TurnID == ct || isReservedPlaceholderTurnID(ct)) {
				s.markCompactNoticeSeenLocked(ct)
			}
			s.workMu.Unlock()
		}

	case protocol.EventTurnCompleted, protocol.EventTurnFailed, protocol.EventTurnInterrupted:
		expireTurnID := ev.TurnID
		syntheticTurnID := strings.TrimSpace(strFromAny(ev.Payload["synthetic_turn_id"]))
		emitCompactNotice := false
		compactNoticeTurnID := ev.TurnID
		s.workMu.Lock()
		handoffTurnID := s.pendingSteerHandoff[sessionID]
		curActive := s.activeTurns[sessionID]
		delete(s.emittedTurnStarted, sessionID)
		if lastCP := s.lastTurnCheckpoint[sessionID]; lastCP != "" && ev.TurnID != "" && ev.TurnID != lastCP {
			s.recordTurnCheckpoint(sessionID, ev.TurnID, lastCP)
		}
		if ev.Type == protocol.EventTurnInterrupted && handoffTurnID != "" && (ev.TurnID == "" || ev.TurnID == handoffTurnID || (syntheticTurnID != "" && handoffTurnID == syntheticTurnID)) {
			delete(s.pendingSteerHandoff, sessionID)
			if curActive == handoffTurnID {
				delete(s.activeTurns, sessionID)
			}
			hasRemainingActive := s.activeTurns[sessionID] != ""
			s.workMu.Unlock()
			if !hasRemainingActive {
				expireTurnID = ""
			}
			s.expireSessionPendingApprovals(sessionID, expireTurnID, "turn_ended")
			return
		}
		suppressDrain := false
		if handoffTurnID != "" {
			if (ev.TurnID != "" && ev.TurnID == handoffTurnID) || (syntheticTurnID != "" && handoffTurnID == syntheticTurnID) || (ev.TurnID == "" && (curActive == "" || curActive == handoffTurnID)) {
				suppressDrain = true
			}
			delete(s.pendingSteerHandoff, sessionID)
		}
		if ev.TurnID == "" || curActive == "" || isReservedPlaceholderTurnID(curActive) || curActive == ev.TurnID || (syntheticTurnID != "" && curActive == syntheticTurnID) {
			delete(s.activeTurns, sessionID)
		}
		if ct := s.compactTurns[sessionID]; ct != "" && (ev.TurnID == "" || ct == ev.TurnID || (syntheticTurnID != "" && ct == syntheticTurnID) || isReservedPlaceholderTurnID(ct)) {
			delete(s.compactTurns, sessionID)
			alreadyNoticed := s.compactNoticeSeen[ct] || (ev.TurnID != "" && s.compactNoticeSeen[ev.TurnID])
			s.markCompactNoticeSeenLocked(ct, ev.TurnID)
			if ev.Type == protocol.EventTurnCompleted && !alreadyNoticed {
				emitCompactNotice = true
				if compactNoticeTurnID == "" {
					compactNoticeTurnID = ct
				}
			}
		}
		hasRemainingActive := s.activeTurns[sessionID] != ""
		s.workMu.Unlock()
		if !hasRemainingActive {
			expireTurnID = ""
		}

		nextState := protocol.SessionStateIdle
		succeeded := ev.Type == protocol.EventTurnCompleted
		errMsg := ""
		if ev.Type == protocol.EventTurnFailed {
			nextState = protocol.SessionStateError
			errMsg, _ = ev.Payload["error"].(string)
			lowerErr := strings.ToLower(errMsg)
			if strings.Contains(lowerErr, "invalid or expired mewhub session token") ||
				(strings.Contains(lowerErr, "401 unauthorized") && strings.Contains(lowerErr, "session token")) {
				s.workMu.Lock()
				stale := s.workers[sessionID]
				delete(s.workers, sessionID)
				delete(s.workerSigs, sessionID)
				s.workMu.Unlock()
				if stale != nil {
					go func(w engine.Worker) { _ = w.Close() }(stale)
				}
			}
		} else if ev.Type == protocol.EventTurnInterrupted {
			errMsg = "Interrupted"
		}
		if emitCompactNotice {
			noticeMsg := "Context compacted natively."
			if sess, sErr := s.store.GetSession(sessionID); sErr == nil && sess != nil {
				noticeMsg = compactNativeNoticeMessage(sess.EngineID)
			}
			_, _ = s.hub.Publish(sessionID, compactNoticeTurnID, "", protocol.EventSystemNotice, map[string]any{
				"severity": "info",
				"code":     "context_compacted",
				"message":  noticeMsg,
			})
		}
		s.expireSessionPendingApprovals(sessionID, expireTurnID, "turn_ended")
		if succeeded {
			s.refreshAndEmitWorkspaceDiffOpt(sessionID, ev.TurnID, true)
		}
		s.finishTurnAgents(sessionID, ev.TurnID, succeeded, errMsg)
		_ = s.store.UpdateSessionState(sessionID, nextState, "")
		s.reconcileIdleSessionActiveAgents(sessionID)
		if ev.Type == protocol.EventTurnCompleted || ev.Type == protocol.EventTurnFailed {
			_, _ = s.store.MarkSessionCompleted(sessionID, env.Seq)
		}
		_, _ = s.hub.Publish(sessionID, ev.TurnID, "", protocol.EventSessionStateChanged, map[string]any{
			"state": nextState,
		})
		s.publishSessionUpdated(sessionID)
		if ev.Type == protocol.EventTurnCompleted || ev.Type == protocol.EventTurnFailed {
			s.notifier.ScheduleIfUnacked(sessionID, env.Seq, notify.Notification{
				Event: ev.Type,
				Title: fmt.Sprintf("[%s] Work Turn %s", s.cfg.NodeName, strings.TrimPrefix(ev.Type, "turn.")),
				Body:  "Your remote work session has finished.",
			})
		}
		if ev.Type == protocol.EventTurnCompleted {
			s.workMu.Lock()
			promptHint := s.lastTurnPrompt[sessionID]
			s.workMu.Unlock()
			s.maybeScheduleAutoTitle(sessionID, promptHint, "")
		}
		if ev.Type == protocol.EventTurnCompleted && !s.draining.Load() && !suppressDrain {
			s.tryDispatchNextQueuedTurn(sessionID)
		}
	}
}

func (s *Server) normalizeLegacySessionWorkspaces() {
	if s.store == nil || s.cfg == nil {
		return
	}
	scratchDir := s.scratchDir()
	scratchVariants := append([]string{scratchDir}, uniquePaths(scratchDir)...)
	if cleaned, err := cleanWorkspacePath(scratchDir); err == nil && cleaned != "" {
		scratchVariants = append(scratchVariants, cleaned)
	}
	_, _ = s.store.NormalizeScratchSessions(scratchVariants)

	s.cfgMu.Lock()
	wsCopy := append([]config.WorkspaceConfig(nil), s.cfg.Workspaces...)
	s.cfgMu.Unlock()
	for _, ws := range wsCopy {
		if ws.ID == "" || ws.ID == NoProjectWorkspaceID {
			continue
		}
		_ = s.store.UpdateWorkspaceSessionsMatching(ws.ID, ws.Path, ws.Name, ws.Path)
		if expanded := expandUserPath(ws.Path); expanded != "" {
			if cleaned, err := cleanWorkspacePath(expanded); err == nil && cleaned != "" && cleaned != ws.Path {
				_ = s.store.UpdateWorkspaceSessionsMatching(ws.ID, cleaned, ws.Name, ws.Path)
			}
		}
	}
}

func (s *Server) resolveWorkspace(wid string) (config.WorkspaceConfig, error) {
	wid = strings.TrimSpace(wid)
	if wid == "." {
		wid = NoProjectWorkspaceID
	}
	s.cfgMu.Lock()
	wsList := append([]config.WorkspaceConfig(nil), s.cfg.Workspaces...)
	s.cfgMu.Unlock()

	scratchDir := s.scratchDir()
	if wid == NoProjectWorkspaceID || (wid == "" && len(wsList) == 0) || (wid != "" && cleanPathEquals(wid, scratchDir)) {
		_ = os.MkdirAll(scratchDir, 0o755)
		return config.WorkspaceConfig{
			ID:   NoProjectWorkspaceID,
			Name: "No Project",
			Path: scratchDir,
		}, nil
	}
	for _, ws := range wsList {
		if ws.ID == wid || (wid != "" && cleanPathEquals(ws.Path, wid)) {
			return ws, nil
		}
	}
	if wid == "" && len(wsList) > 0 {
		return wsList[0], nil
	}
	return config.WorkspaceConfig{}, fmt.Errorf("workspace %q not found", wid)
}

func int64FromAny(v any) int64 {
	switch n := v.(type) {
	case int:
		return int64(n)
	case int64:
		return n
	case float64:
		return int64(n)
	case json.Number:
		i, _ := n.Int64()
		return i
	default:
		return 0
	}
}

func float64FromAny(v any) float64 {
	switch n := v.(type) {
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
	default:
		return 0
	}
}

func previewSnippet(s string) string {
	collapsed := strings.Join(strings.Fields(strings.TrimSpace(s)), " ")
	runes := []rune(collapsed)
	if len(runes) > 120 {
		return string(runes[:120]) + "…"
	}
	return collapsed
}

func (s *Server) resolveProviderAndModel(ref string) (providerID, modelID string) {
	providerID, modelID = splitModelRef(ref)
	if s.vault == nil {
		return providerID, modelID
	}
	providers := s.vault.ListProviders()
	if providerID != "" {
		if p, ok := s.vault.GetProvider(providerID); ok {
			for _, m := range p.Models {
				if m.ID == modelID || (m.LocalID != "" && m.LocalID == modelID) || slices.Contains(m.AliasLocalIDs, modelID) {
					return p.ID, m.ID
				}
			}
			if (modelID == "" || isUUIDLike(modelID)) && len(p.Models) > 0 {
				return p.ID, p.Models[0].ID
			}
			return p.ID, modelID
		}
		// Bare slash-containing model IDs (e.g. "openai/gpt-4o"): scan all providers before treating prefix as provider ID.
		fullRef := strings.TrimPrefix(strings.TrimSpace(ref), "mh/")
		for _, p := range providers {
			for _, m := range p.Models {
				if m.ID == fullRef || (m.LocalID != "" && m.LocalID == fullRef) || slices.Contains(m.AliasLocalIDs, fullRef) {
					return p.ID, m.ID
				}
			}
		}
		return providerID, modelID
	}
	if modelID != "" {
		for _, p := range providers {
			for _, m := range p.Models {
				if m.ID == modelID || (m.LocalID != "" && m.LocalID == modelID) || slices.Contains(m.AliasLocalIDs, modelID) {
					return p.ID, m.ID
				}
			}
		}
	}
	if len(providers) > 0 {
		providerID = providers[0].ID
		if (modelID == "" || isUUIDLike(modelID)) && len(providers[0].Models) > 0 {
			modelID = providers[0].Models[0].ID
		}
	}
	return providerID, modelID
}

func isUUIDLike(s string) bool {
	_, err := uuid.Parse(strings.TrimSpace(s))
	return err == nil
}

func splitModelRef(ref string) (providerID, modelID string) {
	ref = strings.TrimSpace(ref)
	if ref == "" {
		return "", ""
	}
	ref = strings.TrimPrefix(ref, "mh/")
	if p, m, ok := strings.Cut(ref, "/"); ok {
		return p, m
	}
	return "", ref
}

func normalizeSessionEffort(raw string) string {
	e := strings.ToLower(strings.TrimSpace(raw))
	switch e {
	case "":
		return "high"
	case "off", "disabled":
		return "none"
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

func isOrthogonalTierEngine(engineID string) bool {
	e := strings.ToLower(strings.TrimSpace(engineID))
	return e == engine.EngineClaudeCode || e == engine.EngineOpenCode
}

func isStandardEffortLevel(effort string) bool {
	switch normalizeSessionEffort(effort) {
	case "none", "minimal", "low", "medium", "high", "xhigh", "max", "persistent":
		return true
	default:
		return false
	}
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func writeError(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]any{"error": msg})
}

type sessionMeta struct {
	ForkFromThreadID      string            `json:"fork_from_thread_id,omitempty"`
	ForkFromSessionID     string            `json:"fork_from_session_id,omitempty"`
	TurnCheckpoints       map[string]string `json:"turn_checkpoints,omitempty"`
	SessionBaseTreeOID    string            `json:"session_base_tree_oid,omitempty"`
	SessionBaseCheckpoint string            `json:"session_base_checkpoint,omitempty"`
	ApprovalRules         []string          `json:"approval_rules,omitempty"`
	TitleSource           string            `json:"title_source,omitempty"`
	TitleTurnCount        int               `json:"title_turn_count,omitempty"`
}

func parseSessionMeta(raw string) sessionMeta {
	raw = strings.TrimSpace(raw)
	if raw == "" || raw == "{}" {
		return sessionMeta{}
	}
	var m sessionMeta
	_ = json.Unmarshal([]byte(raw), &m)
	return m
}

func isPlaceholderThreadID(tid string) bool {
	tid = strings.TrimSpace(tid)
	return tid == "" ||
		strings.HasPrefix(tid, "claude_") ||
		strings.HasPrefix(tid, "ses_pending_")
}

const maxTrackedTurnCheckpoints = 200

func (s *Server) recordSessionBaseTree(sessionID, checkpointID, treeOID string) {
	checkpointID = strings.TrimSpace(checkpointID)
	treeOID = strings.TrimSpace(treeOID)
	if s.store == nil || sessionID == "" || (checkpointID == "" && treeOID == "") {
		return
	}
	sess, err := s.store.GetSession(sessionID)
	if err != nil || sess == nil {
		return
	}
	meta := parseSessionMeta(sess.MetaJSON)
	if meta.SessionBaseTreeOID != "" {
		return
	}
	meta.SessionBaseTreeOID = treeOID
	meta.SessionBaseCheckpoint = checkpointID
	if encoded, err := json.Marshal(meta); err == nil {
		str := string(encoded)
		_, _ = s.store.UpdateSessionFields(sessionID, protocol.SessionUpdate{MetaJSON: &str})
	}
}

func (s *Server) recordTurnCheckpoint(sessionID, turnID, checkpointID string) {
	turnID = strings.TrimSpace(turnID)
	checkpointID = strings.TrimSpace(checkpointID)
	if s.store == nil || sessionID == "" || turnID == "" || checkpointID == "" {
		return
	}
	sess, err := s.store.GetSession(sessionID)
	if err != nil || sess == nil {
		return
	}
	meta := parseSessionMeta(sess.MetaJSON)
	if meta.TurnCheckpoints == nil {
		meta.TurnCheckpoints = make(map[string]string)
	}
	if meta.TurnCheckpoints[turnID] == checkpointID {
		return
	}
	meta.TurnCheckpoints[turnID] = checkpointID
	if len(meta.TurnCheckpoints) > maxTrackedTurnCheckpoints {
		for k := range meta.TurnCheckpoints {
			if k != turnID {
				delete(meta.TurnCheckpoints, k)
				if len(meta.TurnCheckpoints) <= maxTrackedTurnCheckpoints {
					break
				}
			}
		}
	}
	if encoded, err := json.Marshal(meta); err == nil {
		str := string(encoded)
		_, _ = s.store.UpdateSessionFields(sessionID, protocol.SessionUpdate{MetaJSON: &str})
	}
}

func (s *Server) clearSessionForkOrigin(sessionID string) {
	if s.store == nil || sessionID == "" {
		return
	}
	sess, err := s.store.GetSession(sessionID)
	if err != nil || sess == nil {
		return
	}
	meta := parseSessionMeta(sess.MetaJSON)
	if meta.ForkFromThreadID == "" && meta.ForkFromSessionID == "" {
		return
	}
	meta.ForkFromThreadID = ""
	meta.ForkFromSessionID = ""
	if encoded, err := json.Marshal(meta); err == nil {
		str := string(encoded)
		_, _ = s.store.UpdateSessionFields(sessionID, protocol.SessionUpdate{MetaJSON: &str})
	}
}

func (s *Server) recordSessionApprovalRule(sessionID, rulePattern string) {
	rulePattern = strings.TrimSpace(rulePattern)
	if s.store == nil || sessionID == "" || rulePattern == "" {
		return
	}
	sess, err := s.store.GetSession(sessionID)
	if err != nil || sess == nil {
		return
	}
	meta := parseSessionMeta(sess.MetaJSON)
	if slices.Contains(meta.ApprovalRules, rulePattern) {
		return
	}
	meta.ApprovalRules = append(meta.ApprovalRules, rulePattern)
	if encoded, err := json.Marshal(meta); err == nil {
		str := string(encoded)
		_, _ = s.store.UpdateSessionFields(sessionID, protocol.SessionUpdate{MetaJSON: &str})
	}
}

func copyDirRecursive(srcDir, dstDir string) error {
	info, err := os.Stat(srcDir)
	if err != nil || !info.IsDir() {
		return err
	}
	if err := os.MkdirAll(dstDir, 0o700); err != nil {
		return err
	}
	return filepath.WalkDir(srcDir, func(path string, d os.DirEntry, walkErr error) error {
		if walkErr != nil {
			return nil
		}
		if path == srcDir {
			return nil
		}
		rel, err := filepath.Rel(srcDir, path)
		if err != nil || rel == "." || strings.HasPrefix(rel, "..") {
			return nil
		}
		typ := d.Type()
		// Skip symlinks, sockets, FIFOs, and device files when cloning runtime transcripts.
		if typ&os.ModeSymlink != 0 || typ&os.ModeSocket != 0 || typ&os.ModeNamedPipe != 0 || typ&os.ModeDevice != 0 {
			return nil
		}
		target := filepath.Join(dstDir, rel)
		if d.IsDir() {
			return os.MkdirAll(target, 0o700)
		}
		if !typ.IsRegular() {
			return nil
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return nil
		}
		if err := os.MkdirAll(filepath.Dir(target), 0o700); err != nil {
			return err
		}
		return os.WriteFile(target, data, 0o600)
	})
}
