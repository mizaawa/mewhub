package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/mizaawa/mewhub/server/internal/auth"
	"github.com/mizaawa/mewhub/server/internal/bridge"
	"github.com/mizaawa/mewhub/server/internal/config"
	"github.com/mizaawa/mewhub/server/internal/engine"
	"github.com/mizaawa/mewhub/server/internal/httpapi"
	"github.com/mizaawa/mewhub/server/internal/notify"
	"github.com/mizaawa/mewhub/server/internal/protocol"
	"github.com/mizaawa/mewhub/server/internal/sandbox"
	"github.com/mizaawa/mewhub/server/internal/tlsutil"
	"github.com/mizaawa/mewhub/server/internal/updater"
	"github.com/mizaawa/mewhub/server/internal/vault"
	"github.com/mizaawa/mewhub/server/internal/workspace"
)

var (
	version            = "2.10.3"
	codexVersion       = "0.180.0"
	pinnedUpdatePubKey = ""
)

func parseAgentFlag(raw string) (string, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "codex", "codex-cli", "codex_cli":
		return config.AgentKindCodex, nil
	case "claude", "claude-code", "claude_code":
		return config.AgentKindClaude, nil
	case "opencode", "open-code", "open_code", "opencode-ai":
		return config.AgentKindOpenCode, nil
	default:
		return "", fmt.Errorf("invalid --agent value %q (expected codex, claude, or opencode)", raw)
	}
}

func main() {
	args := os.Args[1:]
	if len(args) > 0 && args[0] == "serve" {
		args = args[1:]
	}

	fs := flag.NewFlagSet("mewhubd", flag.ExitOnError)
	homeFlag := fs.String("home", "", "Override MEWHUB_HOME directory")
	agentFlag := fs.String("agent", "", "Override agent runtime (codex|claude|opencode)")
	portFlag := fs.Int("port", 0, "Override listen port")
	behindProxyFlag := fs.Bool("behind-proxy", false, "Run plain HTTP behind Nginx/Caddy reverse proxy")
	selfTestFlag := fs.Bool("self-test", false, "Run offline smoke checks (config, SQLite WAL, vault, codex, sandbox) and exit")
	versionFlag := fs.Bool("version", false, "Print version and exit")
	_ = fs.Parse(args)

	if *versionFlag {
		fmt.Printf("mewhubd %s (codex %s)\n", version, codexVersion)
		return
	}

	var agentOverride string
	if strings.TrimSpace(*agentFlag) != "" {
		parsed, err := parseAgentFlag(*agentFlag)
		if err != nil {
			log.Fatalf("mewhubd fatal: %v", err)
		}
		agentOverride = parsed
	}

	if *homeFlag != "" {
		_ = os.Setenv("MEWHUB_HOME", *homeFlag)
	}
	paths := config.ResolvePathsForAgent("", agentOverride, "linux", os.Geteuid())
	if *homeFlag != "" || strings.TrimSpace(os.Getenv("MEWHUB_HOME")) != "" {
		paths = config.ResolvePaths()
	}

	if *selfTestFlag {
		if err := runSelfTestWithAgent(paths, agentOverride); err != nil {
			log.Fatalf("mewhubd self-test FAILED: %v", err)
		}
		return
	}

	if err := runServe(paths, *portFlag, *behindProxyFlag, agentOverride); err != nil {
		log.Fatalf("mewhubd fatal: %v", err)
	}
}

func resolveDaemonAgentKind(cfg *config.ServerConfig) string {
	if cfg == nil {
		return config.AgentKindCodex
	}
	if strings.TrimSpace(cfg.AgentKind) != "" {
		return config.NormalizeAgentKind(cfg.AgentKind)
	}
	switch strings.ToLower(strings.TrimSpace(cfg.DefaultEngine)) {
	case engine.EngineClaudeCode:
		return config.AgentKindClaude
	case engine.EngineOpenCode:
		return config.AgentKindOpenCode
	default:
		return config.AgentKindCodex
	}
}

func registerEnginesForAgent(ctx context.Context, paths config.Paths, cfg *config.ServerConfig, upd *updater.Manager) (reg *engine.Registry, agentKind, defaultEngineID, claudeVer, openCodeVer string) {
	agentKind = resolveDaemonAgentKind(cfg)
	defaultEngineID = config.DefaultEngineForAgentKind(agentKind)
	reg = engine.NewRegistry()
	switch agentKind {
	case config.AgentKindClaude:
		claudeBin := engine.ResolveClaudeBinary("", paths.HomeDir)
		claudeVer = engine.DetectClaudeVersion(ctx, claudeBin)
		reg.Register(&engine.ClaudeCodeAdapter{
			BinaryPath: claudeBin,
			MewHubHome: paths.HomeDir,
		})
		if upd != nil {
			upd.SetAgentRuntimeInfo(config.AgentKindClaude, claudeVer, claudeVer)
		}
		log.Printf("mewhubd: agent=claude-code binary=%q version=%q", claudeBin, claudeVer)
	case config.AgentKindOpenCode:
		openCodeBin := engine.ResolveOpenCodeBinary("", paths.HomeDir)
		openCodeVer = engine.DetectOpenCodeVersion(ctx, openCodeBin)
		reg.Register(&engine.OpenCodeAdapter{
			BinaryPath: openCodeBin,
			MewHubHome: paths.HomeDir,
		})
		if upd != nil {
			upd.SetAgentRuntimeInfo(config.AgentKindOpenCode, openCodeVer, "")
			upd.SetOpenCodeVersion(openCodeVer)
		}
		log.Printf("mewhubd: agent=opencode binary=%q version=%q", openCodeBin, openCodeVer)
	default:
		codexBin := findCodexBinary(paths)
		reg.Register(&engine.CodexAppServerAdapter{DefaultBinaryPath: codexBin})
		reg.Register(&engine.CodexExecAdapter{DefaultBinaryPath: codexBin})
		if upd != nil {
			upd.SetAgentRuntimeInfo(config.AgentKindCodex, codexVersion, "")
		}
		log.Printf("mewhubd: agent=codex-cli binary=%q version=%q", codexBin, codexVersion)
	}
	reg.Register(&engine.ShellAdapter{})
	reg.Register(&engine.MockAdapter{})
	return reg, agentKind, defaultEngineID, claudeVer, openCodeVer
}

func runSelfTest(paths config.Paths) error {
	return runSelfTestWithAgent(paths, "")
}

func runSelfTestWithAgent(paths config.Paths, agentOverride string) error {
	// If the target home is not writable or uninitialized during pre-switch CI smoke testing,
	// run dry-run SQLite/vault checks inside an isolated temporary directory while still inspecting real config if present.
	report := map[string]any{
		"version":  version,
		"home_dir": paths.HomeDir,
	}

	agentKind := config.AgentKindCodex
	if cfg, err := config.Load(paths.ConfigFile); err == nil {
		report["config_loaded"] = true
		report["node_id"] = cfg.NodeID
		report["low_memory_mode"] = cfg.LowMemoryMode
		agentKind = resolveDaemonAgentKind(cfg)
	} else if os.IsNotExist(err) {
		report["config_loaded"] = false
		report["config_note"] = "not initialized yet (defaults validated)"
		cfg := config.DefaultConfig()
		if err := config.EnsureNodeKeys(cfg); err != nil {
			return fmt.Errorf("key generation self-test: %w", err)
		}
	} else {
		return fmt.Errorf("load config %s: %w", paths.ConfigFile, err)
	}
	if agentOverride != "" {
		agentKind = agentOverride
	}
	if agentKind == config.AgentKindCodex {
		report["codex_version"] = codexVersion
	}
	report["agent_kind"] = agentKind
	report["default_engine_id"] = config.DefaultEngineForAgentKind(agentKind)

	// Verify SQLite WAL migration and Vault store in a temporary smoke directory.
	tmpDir, err := os.MkdirTemp("", "mewhubd-selftest-*")
	if err != nil {
		return fmt.Errorf("create temp selftest dir: %w", err)
	}
	defer os.RemoveAll(tmpDir)

	st, err := protocol.OpenStore(protocol.StoreOptions{
		DBPath:   filepath.Join(tmpDir, "smoke.db"),
		NodeID:   "ed25519:selftest",
		BlobsDir: filepath.Join(tmpDir, "blobs"),
	})
	if err != nil {
		return fmt.Errorf("sqlite WAL migration self-test: %w", err)
	}
	if _, err := st.CreateSession(protocol.Session{WorkspaceID: "smoke", Title: "smoke"}); err != nil {
		_ = st.Close()
		return fmt.Errorf("sqlite write self-test: %w", err)
	}
	_ = st.Close()
	report["sqlite_wal"] = "ok"

	vs, err := vault.NewStore(filepath.Join(tmpDir, "vault"), "machine_sealed")
	if err != nil {
		return fmt.Errorf("vault store self-test: %w", err)
	}
	report["vault_mode"] = vs.Summary().Mode

	// Check active agent CLI binary presence (non-fatal warning in minimal dev containers, verified if present).
	switch agentKind {
	case config.AgentKindClaude:
		claudePath := engine.ResolveClaudeBinary("", paths.HomeDir)
		if claudePath != "" {
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			ver := engine.DetectClaudeVersion(ctx, claudePath)
			cancel()
			report["claude_binary"] = claudePath
			if ver != "" {
				report["claude_detected"] = ver
				report["claude_version"] = ver
			} else {
				report["claude_warning"] = "claude --version returned empty output"
			}
		} else {
			report["claude_binary"] = ""
			report["claude_warning"] = "claude binary not found in MEWHUB_HOME or standard paths"
		}
	case config.AgentKindOpenCode:
		ocPath := engine.ResolveOpenCodeBinary("", paths.HomeDir)
		if ocPath != "" {
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			ver := engine.DetectOpenCodeVersion(ctx, ocPath)
			cancel()
			report["opencode_binary"] = ocPath
			if ver != "" {
				report["opencode_detected"] = ver
				report["opencode_version"] = ver
			} else {
				report["opencode_warning"] = "opencode --version returned empty output"
			}
		} else {
			report["opencode_binary"] = ""
			report["opencode_warning"] = "opencode binary not found in MEWHUB_HOME or standard paths"
		}
	default:
		codexPath := findCodexBinary(paths)
		if codexPath != "" {
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			out, err := exec.CommandContext(ctx, codexPath, "--version").CombinedOutput()
			cancel()
			if err == nil {
				report["codex_binary"] = codexPath
				report["codex_detected"] = strings.TrimSpace(string(out))
			} else {
				report["codex_binary"] = codexPath
				report["codex_warning"] = err.Error()
			}
		} else {
			report["codex_binary"] = ""
			report["codex_warning"] = "codex binary not found in current/bin or PATH"
		}
	}

	probe := sandbox.ProbeSandbox(context.Background())
	report["security_tier"] = string(probe.Tier)
	report["sandbox_details"] = probe.Details
	report["status"] = "ok"

	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	return enc.Encode(report)
}

func runServe(paths config.Paths, portOverride int, behindProxyOverride bool, agentOverride string) error {
	if err := paths.EnsureDirs(); err != nil {
		return fmt.Errorf("ensure dirs: %w", err)
	}

	cfg, err := config.Load(paths.ConfigFile)
	if err != nil {
		if !os.IsNotExist(err) {
			return fmt.Errorf("load config: %w", err)
		}
		cfg = config.DefaultConfig()
		if agentOverride != "" {
			cfg.AgentKind = agentOverride
			cfg.DefaultEngine = config.DefaultEngineForAgentKind(agentOverride)
			cfg.ListenPort = config.DefaultPortForAgentKind(agentOverride)
		}
		if err := config.EnsureNodeKeys(cfg); err != nil {
			return err
		}
		secret, err := auth.GenerateAccessSecret()
		if err != nil {
			return err
		}
		hash, err := auth.HashAccessSecret(secret)
		if err != nil {
			return err
		}
		cfg.AccessSecretHash = hash
		if err := config.Save(paths.ConfigFile, cfg); err != nil {
			return fmt.Errorf("save initial config: %w", err)
		}
		log.Printf("mewhubd: initialized new config at %s (access secret: %s)", paths.ConfigFile, secret)
	} else {
		if agentOverride != "" {
			cfg.AgentKind = agentOverride
			cfg.DefaultEngine = config.DefaultEngineForAgentKind(agentOverride)
		}
		if err := config.EnsureNodeKeys(cfg); err != nil {
			return err
		}
	}

	if portOverride > 0 {
		cfg.ListenPort = portOverride
	}
	if behindProxyOverride {
		cfg.BehindProxy = true
	}

	memProfile := cfg.MemoryProfile()
	store, err := protocol.OpenStore(protocol.StoreOptions{
		DBPath:       paths.DBFile,
		NodeID:       cfg.NodeID,
		BlobsDir:     paths.BlobsDir,
		MaxBlobBytes: memProfile.MaxBlobCacheBytes,
	})
	if err != nil {
		return fmt.Errorf("open protocol store: %w", err)
	}
	defer store.Close()

	// Clear any pending approvals stranded by a prior crash/restart.
	_ = store.AbortStaleApprovalsOnRestart()

	hub := protocol.NewHub(store, protocol.HubOptions{
		CoalesceWindow: protocol.DefaultCoalesceWindow,
		CoalesceBytes:  memProfile.MaxDeltaBuffer,
		ReplayWindow:   memProfile.MaxReplayEvents,
	})
	defer hub.Close()

	vaultStore, err := vault.NewStore(paths.VaultDir, cfg.VaultMode)
	if err != nil {
		return fmt.Errorf("init vault store: %w", err)
	}
	tokenMgr := vault.NewTokenManager()

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	serveCtx, cancelServe := context.WithCancel(ctx)
	defer cancelServe()

	var apiSrv *httpapi.Server

	pricingPath := findPricingFile(paths)
	bridgeProxy := bridge.NewProxy(vaultStore, tokenMgr, pricingPath, func(ev bridge.UsageEvent) {
		if apiSrv != nil {
			apiSrv.PublishUsageEvent(ev)
		}
	})
	if cfg.UpstreamProxy != "" {
		bridgeProxy.SetDefaultUpstreamProxy(cfg.UpstreamProxy)
	}
	proxyAddr, err := bridgeProxy.Start(serveCtx)
	if err != nil {
		return fmt.Errorf("start loopback vault bridge: %w", err)
	}
	log.Printf("mewhubd: zero-leak vault bridge listening on http://%s", proxyAddr)

	pubKey := cfg.PinnedUpdatePubKey
	if pubKey == "" {
		pubKey = pinnedUpdatePubKey
	}
	effectiveCodexVer := ""
	if resolveDaemonAgentKind(cfg) == config.AgentKindCodex {
		effectiveCodexVer = codexVersion
	}
	updMgr := updater.NewManager(
		paths.HomeDir,
		version,
		effectiveCodexVer,
		cfg.UpdateChannel,
		pubKey,
		func(ev updater.ProgressEvent) {
			if apiSrv != nil {
				apiSrv.PublishUpdaterProgress(ev)
			}
		},
		func(dctx context.Context) error {
			if apiSrv != nil {
				return apiSrv.Drain(dctx)
			}
			return nil
		},
	)
	updMgr.SetOnRestartRequested(func(reason string) {
		log.Printf("mewhubd: restart requested (%s); shutting down cleanly for supervisor relaunch...", reason)
		time.AfterFunc(600*time.Millisecond, cancelServe)
	})

	tlsRes, err := tlsutil.Prepare(tlsutil.Options{
		CertsDir:       paths.CertsDir,
		Domain:         cfg.Domain,
		PublicIP:       cfg.PublicIP,
		BehindProxy:    cfg.BehindProxy,
		CustomCertFile: cfg.CustomCertFile,
		CustomKeyFile:  cfg.CustomKeyFile,
		ACMEEnabled:    cfg.ACMEEnabled,
		ACMEEmail:      cfg.ACMEEmail,
	})
	if err != nil {
		return fmt.Errorf("prepare TLS: %w", err)
	}

	authMgr, err := auth.NewManager(auth.ManagerOptions{
		Config:       cfg,
		ConfigPath:   paths.ConfigFile,
		DB:           store.DB(),
		CertPin:      tlsRes.SPKIPin,
		CertPinShort: tlsRes.ShortCode,
		Capabilities: func() map[string]any {
			if apiSrv != nil {
				return apiSrv.CapabilitiesPayload()
			}
			return nil
		},
	})
	if err != nil {
		return fmt.Errorf("init auth manager: %w", err)
	}

	reg, agentKind, defaultEngineID, claudeVer, openCodeVer := registerEnginesForAgent(serveCtx, paths, cfg, updMgr)

	probe := sandbox.ProbeSandbox(serveCtx)
	log.Printf("mewhubd: sandbox probe -> tier=%s (%s)", probe.Tier, probe.Details)

	apiSrv = httpapi.NewServer(httpapi.Options{
		Config:          cfg,
		ConfigPath:      paths.ConfigFile,
		Paths:           paths,
		Auth:            authMgr,
		Store:           store,
		Hub:             hub,
		Vault:           vaultStore,
		Tokens:          tokenMgr,
		Bridge:          bridgeProxy,
		ProxyAddr:       proxyAddr,
		Updater:         updMgr,
		Engines:         reg,
		Notifier:        notify.NewDispatcher(cfg.NodeName, cfg.Webhooks, hub.IsAcked),
		Previews:        workspace.NewPreviewManager(cfg.ListenPort),
		SandboxProbe:    probe,
		PackVersion:     version,
		CodexVersion:    effectiveCodexVer,
		AgentKind:       agentKind,
		DefaultEngineID: defaultEngineID,
		ClaudeVersion:   claudeVer,
		OpenCodeVersion: openCodeVer,
	})
	apiSrv.AnnounceStartupPackState(serveCtx)
	updMgr.StartAutoUpdater(serveCtx, apiSrv.HasActiveTurns)
	defer updMgr.Close()

	listenAddr := cfg.ListenAddress()
	httpServer := &http.Server{
		Addr:              listenAddr,
		Handler:           apiSrv.Handler(),
		TLSConfig:         tlsRes.TLSConfig,
		ReadHeaderTimeout: 15 * time.Second,
	}

	// Optional HTTP-01 challenge listener when built-in ACME is enabled.
	if tlsRes.ACMEEnabled && tlsRes.ACMEHTTPHandler != nil {
		go func() {
			acmeSrv := &http.Server{
				Addr:              ":80",
				Handler:           tlsRes.ACMEHTTPHandler(nil),
				ReadHeaderTimeout: 10 * time.Second,
			}
			if err := acmeSrv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
				log.Printf("mewhubd: ACME HTTP-01 listener warning: %v", err)
			}
		}()
	}

	ln, err := net.Listen("tcp", listenAddr)
	if err != nil {
		return fmt.Errorf("listen %s: %w", listenAddr, err)
	}

	errCh := make(chan error, 1)
	go func() {
		if tlsRes.BehindProxy || tlsRes.TLSConfig == nil {
			log.Printf("mewhubd %s listening (HTTP behind-proxy) on http://%s", version, listenAddr)
			errCh <- httpServer.Serve(ln)
		} else {
			log.Printf("mewhubd %s listening (HTTPS) on https://%s [SPKI: %s]", version, listenAddr, tlsRes.ShortCode)
			errCh <- httpServer.ServeTLS(ln, "", "")
		}
	}()

	select {
	case <-serveCtx.Done():
		log.Printf("mewhubd: shutting down gracefully...")
		shCtx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		_ = httpServer.Shutdown(shCtx)
		apiSrv.Shutdown(shCtx)
		return nil
	case err := <-errCh:
		if errors.Is(err, http.ErrServerClosed) {
			return nil
		}
		return err
	}
}

func findCodexBinary(paths config.Paths) string {
	candidates := []string{
		filepath.Join(paths.CurrentLink, "bin", "codex"),
		filepath.Join(paths.HomeDir, "bin", "codex"),
	}
	for _, p := range candidates {
		if fi, err := os.Stat(p); err == nil && !fi.IsDir() {
			return p
		}
	}
	if lp, err := exec.LookPath("codex"); err == nil {
		return lp
	}
	return ""
}

func findPricingFile(paths config.Paths) string {
	candidates := []string{
		filepath.Join(paths.CurrentLink, "pricing", "model-pricing.json"),
		filepath.Join(paths.HomeDir, "pricing", "model-pricing.json"),
		"pricing/model-pricing.json",
	}
	for _, p := range candidates {
		if _, err := os.Stat(p); err == nil {
			return p
		}
	}
	return ""
}
