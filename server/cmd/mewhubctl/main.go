package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"runtime"
	"strings"
	"text/template"
	"time"

	"github.com/mizaawa/mewhub/server/internal/auth"
	"github.com/mizaawa/mewhub/server/internal/config"
	"github.com/mizaawa/mewhub/server/internal/engine"
	"github.com/mizaawa/mewhub/server/internal/protocol"
	"github.com/mizaawa/mewhub/server/internal/sandbox"
	"github.com/mizaawa/mewhub/server/internal/tlsutil"
	"github.com/mizaawa/mewhub/server/internal/updater"
)

var (
	version         = "2.10.3"
	codexVersion    = "0.180.0"
	globalAgentFlag = ""
)

func main() {
	globalHome, globalAgent, topArgs, err := parseLeadingGlobalFlags(os.Args[1:])
	if err != nil {
		fmt.Fprintf(os.Stderr, "Error: %v\n", err)
		os.Exit(1)
	}
	if globalHome != "" {
		_ = os.Setenv("MEWHUB_HOME", globalHome)
	}
	globalAgentFlag = globalAgent

	if len(topArgs) < 1 {
		printUsage()
		os.Exit(1)
	}

	sub := topArgs[0]
	args := topArgs[1:]

	switch sub {
	case "install":
		err = cmdInstall(args)
	case "status":
		err = cmdStatus(args)
	case "doctor":
		err = cmdDoctor(args)
	case "pair":
		err = cmdPair(args)
	case "key":
		err = cmdKey(args)
	case "devices":
		err = cmdDevices(args)
	case "upgrade":
		err = cmdUpgrade(args)
	case "rollback":
		err = cmdRollback(args)
	case "attach":
		err = cmdAttach(args)
	case "version", "--version", "-v":
		fmt.Printf("mewhubctl %s (codex %s)\n", version, codexVersion)
	case "help", "-h", "--help":
		printUsage()
	default:
		fmt.Fprintf(os.Stderr, "Unknown command: %s\n\n", sub)
		printUsage()
		os.Exit(1)
	}

	if err != nil {
		fmt.Fprintf(os.Stderr, "Error: %v\n", err)
		os.Exit(1)
	}
}

func printUsage() {
	fmt.Println(`MewHub Work Mode CLI (mewhubctl)

Usage:
  mewhubctl [--home DIR] [--agent codex|claude|opencode] <command> [flags]

Commands:
  install --apply [--agent codex|claude|opencode] [--home DIR] [--port 8443|8445|8447] [--domain HOST] [--channel stable] [--with-docker] [--behind-proxy] [--workspace DIR]
  status   [--agent codex|claude|opencode] [--home DIR]
  doctor   [--agent codex|claude|opencode] [--home DIR]
  pair     [--agent codex|claude|opencode] [--home DIR] [--rotate]
  key      show|rotate [--agent codex|claude|opencode] [--home DIR]
  devices  list|revoke <device_id> [--agent codex|claude|opencode] [--home DIR]
  upgrade  [--agent codex|claude|opencode] [--home DIR] [--mirror URL] [--channel stable]
  rollback [--agent codex|claude|opencode] [--home DIR]
  attach   <session_id> [--agent codex|claude|opencode] [--home DIR] [--exec]
  version`)
}

func parseAgentKindStrict(raw string) (string, error) {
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

func parseLeadingGlobalFlags(args []string) (home, agent string, rest []string, err error) {
	i := 0
	for i < len(args) {
		a := args[i]
		if a == "--agent" || a == "-agent" {
			if i+1 >= len(args) {
				return "", "", nil, fmt.Errorf("missing value for %s (expected codex, claude, or opencode)", a)
			}
			parsed, pErr := parseAgentKindStrict(args[i+1])
			if pErr != nil {
				return "", "", nil, pErr
			}
			agent = parsed
			i += 2
			continue
		}
		if strings.HasPrefix(a, "--agent=") || strings.HasPrefix(a, "-agent=") {
			_, val, _ := strings.Cut(a, "=")
			parsed, pErr := parseAgentKindStrict(val)
			if pErr != nil {
				return "", "", nil, pErr
			}
			agent = parsed
			i++
			continue
		}
		if a == "--home" || a == "-home" {
			if i+1 >= len(args) {
				return "", "", nil, fmt.Errorf("missing value for %s (expected directory path)", a)
			}
			val := strings.TrimSpace(args[i+1])
			if val == "" {
				return "", "", nil, fmt.Errorf("empty value for %s (expected directory path)", a)
			}
			home = val
			i += 2
			continue
		}
		if strings.HasPrefix(a, "--home=") || strings.HasPrefix(a, "-home=") {
			flagName, val, _ := strings.Cut(a, "=")
			val = strings.TrimSpace(val)
			if val == "" {
				return "", "", nil, fmt.Errorf("empty value for %s (expected directory path)", flagName)
			}
			home = val
			i++
			continue
		}
		break
	}
	return home, agent, args[i:], nil
}

func agentDisplayLabel(agentKind string) string {
	switch config.NormalizeAgentKind(agentKind) {
	case config.AgentKindClaude:
		return "Claude Code"
	case config.AgentKindOpenCode:
		return "OpenCode"
	default:
		return "Codex CLI"
	}
}

func effectiveAgentKind(cfg *config.ServerConfig, agentFlag string) string {
	if strings.TrimSpace(agentFlag) != "" {
		return config.NormalizeAgentKind(agentFlag)
	}
	if cfg != nil {
		if strings.TrimSpace(cfg.AgentKind) != "" {
			return config.NormalizeAgentKind(cfg.AgentKind)
		}
		switch strings.ToLower(strings.TrimSpace(cfg.DefaultEngine)) {
		case engine.EngineClaudeCode:
			return config.AgentKindClaude
		case engine.EngineOpenCode:
			return config.AgentKindOpenCode
		}
	}
	return config.AgentKindCodex
}

func resolveDefaultCodexFallbackPaths(paths config.Paths, agentFlag, goos string, euid int, optRoot string) config.Paths {
	if config.NormalizeAgentKind(agentFlag) != config.AgentKindCodex || goos != "linux" || euid != 0 {
		return paths
	}
	if filepath.Clean(paths.HomeDir) != filepath.Clean(optRoot) {
		return paths
	}
	if _, err := os.Stat(paths.ConfigFile); err == nil {
		return paths
	}
	optDataCfg := filepath.Join(optRoot, "data", "config.json")
	if _, err := os.Stat(optDataCfg); err == nil {
		return config.ResolvePathsForAgent(optRoot, agentFlag, goos, euid)
	}
	return paths
}

func resolveWithHomeAndAgent(homeFlag, agentFlag string) config.Paths {
	trimmedHome := strings.TrimSpace(homeFlag)
	if trimmedHome != "" {
		return config.ResolvePathsForAgent(trimmedHome, agentFlag, runtime.GOOS, os.Geteuid())
	}
	envHome := strings.TrimSpace(os.Getenv("MEWHUB_HOME"))
	if envHome != "" {
		return config.ResolvePathsForAgent(envHome, agentFlag, runtime.GOOS, os.Geteuid())
	}
	paths := config.ResolvePathsForAgent("", agentFlag, runtime.GOOS, os.Geteuid())
	return resolveDefaultCodexFallbackPaths(paths, agentFlag, runtime.GOOS, os.Geteuid(), "/opt/mewhub")
}

func resolveWithHomeFlag(homeFlag string) config.Paths {
	return resolveWithHomeAndAgent(homeFlag, globalAgentFlag)
}

func cmdInstall(args []string) error {
	fs := flag.NewFlagSet("install", flag.ContinueOnError)
	apply := fs.Bool("apply", false, "Apply configuration, generate secret/TLS, install service, and print connection card")
	homeFlag := fs.String("home", "", "Installation home directory (MEWHUB_HOME)")
	agentFlag := fs.String("agent", globalAgentFlag, "Agent runtime to install (codex|claude|opencode)")
	port := fs.Int("port", config.DefaultCodexListenPort, "HTTPS listen port (defaults to 8443 for codex, 8445 for claude, 8447 for opencode)")
	domain := fs.String("domain", "", "Optional public domain name")
	channel := fs.String("channel", "stable", "WorkPack update channel (stable|beta|nightly)")
	withDocker := fs.Bool("with-docker", false, "Render docker-compose.work.yml")
	behindProxy := fs.Bool("behind-proxy", false, "Run behind Nginx/Caddy reverse proxy")
	nonInteractive := fs.Bool("non-interactive", false, "Non-interactive installation mode")
	workspaceDir := fs.String("workspace", "", "Default project workspace directory")
	rotateKey := fs.Bool("rotate-key", false, "Force rotating access secret if already configured")
	if err := fs.Parse(args); err != nil {
		return err
	}
	_ = nonInteractive

	portVisited := false
	agentVisited := false
	fs.Visit(func(f *flag.Flag) {
		switch f.Name {
		case "port":
			portVisited = true
		case "agent":
			agentVisited = true
		}
	})

	kind := config.AgentKindCodex
	explicitAgent := agentVisited || globalAgentFlag != ""
	if strings.TrimSpace(*agentFlag) != "" {
		parsed, err := parseAgentKindStrict(*agentFlag)
		if err != nil {
			return err
		}
		kind = parsed
	} else if strings.TrimSpace(*homeFlag) != "" || strings.TrimSpace(os.Getenv("MEWHUB_HOME")) != "" {
		probePaths := resolveWithHomeAndAgent(*homeFlag, "")
		if existingCfg, err := config.Load(probePaths.ConfigFile); err == nil && !explicitAgent {
			kind = effectiveAgentKind(existingCfg, "")
		}
	}

	if !portVisited {
		*port = config.DefaultPortForAgentKind(kind)
	}

	paths := resolveWithHomeAndAgent(*homeFlag, kind)
	if !*apply {
		fmt.Printf("Dry-run install plan:\n  Agent:    %s\n  HomeDir:  %s\n  DataDir:  %s\n  Port:     %d\n  Domain:   %s\n  Channel:  %s\nRe-run with --apply to execute.\n",
			agentDisplayLabel(kind), paths.HomeDir, paths.DataDir, *port, *domain, *channel)
		return nil
	}

	if err := paths.EnsureDirs(); err != nil {
		return err
	}

	isFresh := false
	cfg, err := config.Load(paths.ConfigFile)
	if err != nil {
		if !os.IsNotExist(err) {
			return err
		}
		isFresh = true
		cfg = config.DefaultConfig()
	}
	if isFresh && (kind == config.AgentKindClaude || kind == config.AgentKindOpenCode) {
		hostname, _ := os.Hostname()
		hostname = strings.TrimSpace(hostname)
		if hostname == "" {
			hostname = "mewhub-node"
		}
		cfg.NodeName = hostname + " (" + agentDisplayLabel(kind) + ")"
	}
	cfg.AgentKind = kind
	cfg.DefaultEngine = config.DefaultEngineForAgentKind(kind)
	if err := config.EnsureNodeKeys(cfg); err != nil {
		return err
	}

	cfg.ListenPort = *port
	if *domain != "" {
		cfg.Domain = strings.TrimSpace(*domain)
	}
	if *channel != "" {
		cfg.UpdateChannel = *channel
	}
	cfg.BehindProxy = *behindProxy

	if cfg.PublicIP == "" {
		cfg.PublicIP = detectPublicIP()
	}

	// Register default workspace if empty or explicitly specified.
	if *workspaceDir != "" {
		absWS, err := filepath.Abs(*workspaceDir)
		if err == nil {
			_ = os.MkdirAll(absWS, 0o755)
			cfg.Workspaces = appendWorkspaceIfMissing(cfg.Workspaces, config.WorkspaceConfig{
				ID:   "ws_default",
				Name: filepath.Base(absWS),
				Path: absWS,
			})
		}
	} else if len(cfg.Workspaces) == 0 {
		defaultWS := filepath.Join(paths.HomeDir, "workspaces", "default")
		_ = os.MkdirAll(defaultWS, 0o755)
		cfg.Workspaces = append(cfg.Workspaces, config.WorkspaceConfig{
			ID:   "ws_default",
			Name: "default",
			Path: defaultWS,
		})
	}

	var plainSecret string
	if cfg.AccessSecretHash == "" || *rotateKey {
		plainSecret, err = auth.GenerateAccessSecret()
		if err != nil {
			return err
		}
		hash, err := auth.HashAccessSecret(plainSecret)
		if err != nil {
			return err
		}
		cfg.AccessSecretHash = hash
	}

	if err := config.Save(paths.ConfigFile, cfg); err != nil {
		return err
	}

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
		return fmt.Errorf("prepare TLS certificate: %w", err)
	}

	// Render and install platform service unit / docker-compose.
	serviceNote := installServiceTemplates(paths, cfg, *withDocker)

	fmt.Println()
	fmt.Printf("MewHub Work Mode installed (%s)\n", serviceNote)
	return printConnectionCard(cfg, tlsRes, plainSecret)
}

func installServiceTemplates(paths config.Paths, cfg *config.ServerConfig, withDocker bool) string {
	svcUser := currentUsername()
	wsDir := filepath.Join(paths.HomeDir, "workspaces")
	if len(cfg.Workspaces) > 0 {
		wsDir = cfg.Workspaces[0].Path
	}
	agentKind := effectiveAgentKind(cfg, "")
	slug := config.ServiceSlugForInstance(paths.HomeDir, agentKind)
	unitName := "mewhub-watchdog.service"
	launchdLabel := "com.mizaawa.mewhubd"
	containerName := "mewhub-work"
	if slug != "" {
		unitName = "mewhub-watchdog-" + slug + ".service"
		launchdLabel = "com.mizaawa.mewhubd." + slug
		containerName = "mewhub-work-" + slug
	}
	agentLabel := agentDisplayLabel(agentKind)
	safePort := config.WatchdogSafePortForListenPort(cfg.ListenPort)

	data := map[string]any{
		"HomeDir":       paths.HomeDir,
		"DataDir":       paths.DataDir,
		"Port":          cfg.ListenPort,
		"SafePort":      safePort,
		"ServiceUser":   svcUser,
		"WorkspaceDir":  wsDir,
		"AgentLabel":    agentLabel,
		"LaunchdLabel":  launchdLabel,
		"ContainerName": containerName,
	}

	if withDocker {
		tmpl := loadTemplateOrFallback(paths, "docker-compose.work.yml.tmpl", defaultDockerComposeTmpl)
		out, err := renderTemplate(tmpl, data)
		if err == nil {
			dest := filepath.Join(paths.HomeDir, "docker-compose.work.yml")
			_ = os.WriteFile(dest, []byte(out), 0o644)
			return "Docker Compose written to " + dest
		}
	}

	switch runtime.GOOS {
	case "linux":
		isRoot := os.Geteuid() == 0
		rendered, err := renderSystemdUnit(paths, data, isRoot)
		if err != nil {
			return "template render skipped: " + err.Error()
		}
		var unitPath string
		if isRoot {
			unitPath = filepath.Join("/etc/systemd/system", unitName)
		} else {
			home, _ := os.UserHomeDir()
			unitDir := filepath.Join(home, ".config", "systemd", "user")
			if err := os.MkdirAll(unitDir, 0o755); err != nil {
				return "could not create systemd user dir: " + err.Error()
			}
			unitPath = filepath.Join(unitDir, unitName)
		}
		if err := os.WriteFile(unitPath, []byte(rendered), 0o644); err != nil {
			return "could not write systemd unit: " + err.Error()
		}
		// Only run systemctl if systemd is actually PID 1 / running.
		if _, err := os.Stat("/run/systemd/system"); err == nil {
			if isRoot {
				if out, err := exec.Command("systemctl", "daemon-reload").CombinedOutput(); err != nil {
					return fmt.Sprintf("systemd unit written to %s, but systemctl daemon-reload failed (%v: %s)", unitPath, err, strings.TrimSpace(string(out)))
				}
				if out, err := exec.Command("systemctl", "enable", unitName).CombinedOutput(); err != nil {
					return fmt.Sprintf("systemd unit written to %s, but systemctl enable failed (%v: %s); start manually with mewhub-watchdog --home %s", unitPath, err, strings.TrimSpace(string(out)), paths.HomeDir)
				}
				if out, err := exec.Command("systemctl", "restart", unitName).CombinedOutput(); err != nil {
					return fmt.Sprintf("systemd unit written to %s, but systemctl restart failed (%v: %s); start manually with mewhub-watchdog --home %s", unitPath, err, strings.TrimSpace(string(out)), paths.HomeDir)
				}
				return "systemd service active (" + unitPath + ")"
			}
			if out, err := exec.Command("systemctl", "--user", "daemon-reload").CombinedOutput(); err != nil {
				return fmt.Sprintf("systemd user unit written to %s, but systemctl --user daemon-reload failed (%v: %s); start manually with mewhub-watchdog --home %s", unitPath, err, strings.TrimSpace(string(out)), paths.HomeDir)
			}
			if out, err := exec.Command("systemctl", "--user", "enable", unitName).CombinedOutput(); err != nil {
				return fmt.Sprintf("systemd user unit written to %s, but systemctl --user enable failed (%v: %s); start manually with mewhub-watchdog --home %s", unitPath, err, strings.TrimSpace(string(out)), paths.HomeDir)
			}
			if out, err := exec.Command("systemctl", "--user", "restart", unitName).CombinedOutput(); err != nil {
				return fmt.Sprintf("systemd user unit written to %s, but systemctl --user restart failed (%v: %s); start manually with mewhub-watchdog --home %s", unitPath, err, strings.TrimSpace(string(out)), paths.HomeDir)
			}
			return "systemd user service active (" + unitPath + ")"
		}
		return "systemd unit rendered to " + unitPath + " (systemd not running; start with mewhub-watchdog --home " + paths.HomeDir + ")"

	case "darwin":
		home, _ := os.UserHomeDir()
		plistDir := filepath.Join(home, "Library", "LaunchAgents")
		_ = os.MkdirAll(plistDir, 0o755)
		_ = os.MkdirAll(filepath.Join(paths.HomeDir, "logs"), 0o755)
		plistPath := filepath.Join(plistDir, launchdLabel+".plist")
		tmpl := loadTemplateOrFallback(paths, "com.mizaawa.mewhubd.plist.tmpl", defaultLaunchdPlistTmpl)
		rendered, err := renderTemplate(tmpl, data)
		if err != nil {
			return "launchd render skipped: " + err.Error()
		}
		if err := os.WriteFile(plistPath, []byte(rendered), 0o644); err != nil {
			return "could not write LaunchAgent: " + err.Error()
		}
		_ = exec.Command("launchctl", "unload", plistPath).Run()
		if out, err := exec.Command("launchctl", "load", "-w", plistPath).CombinedOutput(); err != nil {
			return fmt.Sprintf("launchd plist written to %s, but launchctl load failed (%v: %s)", plistPath, err, strings.TrimSpace(string(out)))
		}
		return "launchd LaunchAgent installed (" + plistPath + ")"

	default:
		return "config initialized at " + paths.ConfigFile
	}
}

func renderSystemdUnit(paths config.Paths, data map[string]any, isRoot bool) (string, error) {
	if isRoot {
		tmpl := loadTemplateOrFallback(paths, "mewhub-watchdog.service.tmpl", defaultSystemdWatchdogTmpl)
		return renderTemplate(tmpl, data)
	}
	tmpl := loadTemplateOrFallback(paths, "mewhub-watchdog-user.service.tmpl", defaultSystemdUserWatchdogTmpl)
	return renderTemplate(tmpl, data)
}

func printConnectionCard(cfg *config.ServerConfig, tlsRes *tlsutil.Result, plainSecret string) error {
	host := cfg.Domain
	if host == "" {
		host = cfg.PublicIP
	}
	if host == "" {
		host = detectLocalLANIP()
	}
	if host == "" {
		host = "127.0.0.1"
	}

	scheme := "https"
	useTLS := true
	if cfg.BehindProxy && cfg.Domain == "" {
		scheme = "http"
		useTLS = false
	}
	endpointURL := fmt.Sprintf("%s://%s:%d", scheme, host, cfg.ListenPort)

	var endpoints []auth.PairEndpoint
	epType := "public"
	if cfg.Domain != "" {
		epType = "domain"
	}
	endpoints = append(endpoints, auth.PairEndpoint{Type: epType, URL: endpointURL})
	if lanIP := detectLocalLANIP(); lanIP != "" && lanIP != host {
		endpoints = append(endpoints, auth.PairEndpoint{
			Type: "lan",
			URL:  fmt.Sprintf("%s://%s:%d", scheme, lanIP, cfg.ListenPort),
		})
	}

	var spkiPin, shortCode string
	if tlsRes != nil {
		spkiPin = tlsRes.SPKIPin
		shortCode = tlsRes.ShortCode
	}

	agentKind := effectiveAgentKind(cfg, "")
	engineID := strings.TrimSpace(cfg.DefaultEngine)
	if engineID == "" {
		engineID = config.DefaultEngineForAgentKind(agentKind)
	}

	pairURI, err := auth.BuildPairURI(auth.PairPayload{
		V:            1,
		NodeID:       cfg.NodeID,
		NodeName:     cfg.NodeName,
		Address:      host,
		Port:         cfg.ListenPort,
		UseTLS:       useTLS,
		Endpoints:    endpoints,
		CertPin:      spkiPin,
		CertPinShort: shortCode,
		E2EEPub:      cfg.NodeX25519Pub,
		AccessSecret: plainSecret,
		AgentKind:    agentKind,
		EngineID:     engineID,
	})
	if err != nil {
		return err
	}

	line := strings.Repeat("═", 66)
	fmt.Println("╔" + line + "╗")
	fmt.Printf("║ %-64s ║\n", fmt.Sprintf("MewHub v%s Remote Work Node — Connection Card", version))
	fmt.Println("╠" + line + "╣")
	fmt.Printf("║ Node Name : %-52s ║\n", truncateCard(cfg.NodeName, 52))
	fmt.Printf("║ Agent     : %-52s ║\n", agentDisplayLabel(agentKind))
	fmt.Printf("║ Endpoint  : %-52s ║\n", truncateCard(endpointURL, 52))
	if shortCode != "" {
		fmt.Printf("║ TLS Pin   : %-52s ║\n", shortCode)
	}
	if plainSecret != "" {
		fmt.Printf("║ Secret    : %-52s ║\n", plainSecret)
		fmt.Printf("║ %-64s ║\n", "(Shown ONCE! Stored server-side ONLY as an Argon2id hash.)")
	} else {
		fmt.Printf("║ Secret    : %-52s ║\n", "<existing secret — run 'mewhubctl key rotate' for a new one>")
	}
	fmt.Printf("║ VaultMode : %-52s ║\n", cfg.VaultMode)
	fmt.Printf("║ LowMemory : %-52v ║\n", cfg.LowMemoryMode)
	fmt.Println("╚" + line + "╝")
	fmt.Println()
	fmt.Println("Pair URI (paste into MewHub App or scan QR below):")
	fmt.Println(pairURI)
	fmt.Println()
	if qr, err := RenderTerminalQR(pairURI); err == nil {
		fmt.Print(qr)
	}
	return nil
}

func detectCodexCLIVersion(paths config.Paths) string {
	codexBin := filepath.Join(paths.CurrentLink, "bin", "codex")
	if _, err := os.Stat(codexBin); err != nil {
		codexBin, _ = exec.LookPath("codex")
	}
	if codexBin == "" {
		return codexVersion
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, codexBin, "--version").CombinedOutput()
	if err != nil {
		return codexVersion
	}
	if v := strings.TrimSpace(string(out)); v != "" {
		return v
	}
	return codexVersion
}

func cmdStatus(args []string) error {
	fs := flag.NewFlagSet("status", flag.ContinueOnError)
	homeFlag := fs.String("home", "", "MEWHUB_HOME directory")
	agentFlag := fs.String("agent", globalAgentFlag, "Agent runtime (codex|claude|opencode)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if strings.TrimSpace(*agentFlag) != "" {
		parsed, err := parseAgentKindStrict(*agentFlag)
		if err != nil {
			return err
		}
		*agentFlag = parsed
	}

	paths := resolveWithHomeAndAgent(*homeFlag, *agentFlag)
	cfg, err := config.Load(paths.ConfigFile)
	if err != nil {
		return fmt.Errorf("load config %s: %w", paths.ConfigFile, err)
	}
	agentKind := effectiveAgentKind(cfg, *agentFlag)

	scheme := "https"
	if cfg.BehindProxy {
		scheme = "http"
	}
	readyURL := fmt.Sprintf("%s://127.0.0.1:%d/readyz", scheme, cfg.ListenPort)
	hc := &http.Client{
		Timeout: 3 * time.Second,
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{InsecureSkipVerify: true},
		},
	}
	daemonStatus := "stopped / unreachable"
	if resp, err := hc.Get(readyURL); err == nil {
		body, _ := io.ReadAll(resp.Body)
		_ = resp.Body.Close()
		daemonStatus = fmt.Sprintf("running (HTTP %d: %s)", resp.StatusCode, strings.TrimSpace(string(body)))
	}

	upd := updater.NewManager(paths.HomeDir, version, codexVersion, cfg.UpdateChannel, "", nil, nil)
	activeCLIVer := ""
	claudeVer := ""
	switch agentKind {
	case config.AgentKindClaude:
		claudeBin := engine.ResolveClaudeBinary("", paths.HomeDir)
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		claudeVer = engine.DetectClaudeVersion(ctx, claudeBin)
		cancel()
		activeCLIVer = claudeVer
		upd.SetAgentRuntimeInfo(config.AgentKindClaude, claudeVer, claudeVer)
	case config.AgentKindOpenCode:
		ocBin := engine.ResolveOpenCodeBinary("", paths.HomeDir)
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		ocVer := engine.DetectOpenCodeVersion(ctx, ocBin)
		cancel()
		activeCLIVer = ocVer
		upd.SetAgentRuntimeInfo(config.AgentKindOpenCode, ocVer, "")
		upd.SetOpenCodeVersion(ocVer)
	default:
		activeCLIVer = detectCodexCLIVersion(paths)
		upd.SetAgentRuntimeInfo(config.AgentKindCodex, activeCLIVer, "")
	}
	pst := upd.Status()

	var devCount, sessCount int
	if db, err := auth.OpenDeviceDB(paths.DBFile); err == nil {
		if mgr, err := auth.NewManager(auth.ManagerOptions{Config: cfg, DB: db}); err == nil {
			if devs, err := mgr.ListDevices(); err == nil {
				devCount = len(devs)
			}
		}
		_ = db.Close()
	}
	if st, err := protocol.OpenStore(protocol.StoreOptions{DBPath: paths.DBFile, NodeID: cfg.NodeID}); err == nil {
		if list, err := st.ListSessions(false); err == nil {
			sessCount = len(list)
		}
		_ = st.Close()
	}

	fmt.Printf("Node Name     : %s\n", cfg.NodeName)
	fmt.Printf("Node ID       : %s\n", cfg.NodeID)
	if activeCLIVer != "" {
		fmt.Printf("Agent         : %s (%s)\n", agentDisplayLabel(agentKind), activeCLIVer)
	} else {
		fmt.Printf("Agent         : %s\n", agentDisplayLabel(agentKind))
	}
	fmt.Printf("Daemon        : %s\n", daemonStatus)
	fmt.Printf("Listen        : %s (behind_proxy=%v)\n", cfg.ListenAddress(), cfg.BehindProxy)
	fmt.Printf("WorkPack      : %s (channel=%s, state=%s, tentative=%v)\n", pst.CurrentVersion, pst.Channel, pst.State, pst.Tentative)
	fmt.Printf("Vault Mode    : %s\n", cfg.VaultMode)
	fmt.Printf("LowMemoryMode : %v\n", cfg.LowMemoryMode)
	fmt.Printf("Paired Devices: %d\n", devCount)
	fmt.Printf("Active Sessions: %d\n", sessCount)
	return nil
}

func cmdDoctor(args []string) error {
	fs := flag.NewFlagSet("doctor", flag.ContinueOnError)
	homeFlag := fs.String("home", "", "MEWHUB_HOME directory")
	agentFlag := fs.String("agent", globalAgentFlag, "Agent runtime (codex|claude|opencode)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if strings.TrimSpace(*agentFlag) != "" {
		parsed, err := parseAgentKindStrict(*agentFlag)
		if err != nil {
			return err
		}
		*agentFlag = parsed
	}

	paths := resolveWithHomeAndAgent(*homeFlag, *agentFlag)
	cfg, cfgErr := config.Load(paths.ConfigFile)
	agentKind := effectiveAgentKind(cfg, *agentFlag)

	fmt.Println("MewHub Work Mode Doctor")
	fmt.Println(strings.Repeat("-", 56))
	fmt.Printf("OS / Arch     : %s/%s\n", runtime.GOOS, runtime.GOARCH)
	fmt.Printf("MEWHUB_HOME   : %s\n", paths.HomeDir)
	fmt.Printf("Agent         : %s\n", agentDisplayLabel(agentKind))

	// 1. Git
	if out, err := exec.Command("git", "--version").CombinedOutput(); err == nil {
		fmt.Printf("[OK]   git      : %s\n", strings.TrimSpace(string(out)))
	} else {
		fmt.Printf("[WARN] git      : not found (%v)\n", err)
	}

	// 2. Active Agent CLI
	switch agentKind {
	case config.AgentKindClaude:
		if nodeOut, err := exec.Command("node", "--version").CombinedOutput(); err == nil {
			fmt.Printf("[OK]   node     : %s\n", strings.TrimSpace(string(nodeOut)))
		} else {
			fmt.Printf("[WARN] node     : not found (%v) — Claude Code CLI requires Node.js 18+\n", err)
		}
		claudeBin := engine.ResolveClaudeBinary("", paths.HomeDir)
		if claudeBin != "" {
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			ver := engine.DetectClaudeVersion(ctx, claudeBin)
			cancel()
			if ver != "" {
				fmt.Printf("[OK]   claude   : %s (%s)\n", claudeBin, ver)
			} else {
				fmt.Printf("[WARN] claude   : found at %s but --version returned empty output\n", claudeBin)
			}
		} else {
			fmt.Println("[WARN] claude   : not found in $MEWHUB_HOME/current/bin/claude, $MEWHUB_HOME/bin/claude, or PATH")
		}
	case config.AgentKindOpenCode:
		if nodeOut, err := exec.Command("node", "--version").CombinedOutput(); err == nil {
			fmt.Printf("[OK]   node     : %s\n", strings.TrimSpace(string(nodeOut)))
		} else {
			fmt.Printf("[WARN] node     : not found (%v) — OpenCode CLI installation via npm requires Node.js 18+\n", err)
		}
		ocBin := engine.ResolveOpenCodeBinary("", paths.HomeDir)
		if ocBin != "" {
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			ver := engine.DetectOpenCodeVersion(ctx, ocBin)
			cancel()
			if ver != "" {
				fmt.Printf("[OK]   opencode : %s (%s)\n", ocBin, ver)
			} else {
				fmt.Printf("[WARN] opencode : found at %s but --version returned empty output\n", ocBin)
			}
		} else {
			fmt.Println("[WARN] opencode : not found in $MEWHUB_HOME/current/bin/opencode, $MEWHUB_HOME/bin/opencode, or PATH")
		}
	default:
		codexBin := filepath.Join(paths.CurrentLink, "bin", "codex")
		if _, err := os.Stat(codexBin); err != nil {
			codexBin, _ = exec.LookPath("codex")
		}
		if codexBin != "" {
			realCodex := codexBin
			if eval, err := filepath.EvalSymlinks(codexBin); err == nil && eval != "" {
				realCodex = eval
			}
			out, err := exec.Command(realCodex, "--version").CombinedOutput()
			if err == nil {
				fmt.Printf("[OK]   codex    : %s (%s)\n", codexBin, strings.TrimSpace(string(out)))
			} else {
				fmt.Printf("[WARN] codex    : found at %s but --version failed (%v)\n", codexBin, err)
			}
			hostPath := filepath.Join(filepath.Dir(realCodex), "codex-code-mode-host")
			if info, err := os.Stat(hostPath); err == nil && !info.IsDir() {
				fmt.Printf("[OK]   codex-host: %s\n", hostPath)
			} else {
				fmt.Printf("[WARN] codex-host: missing codex-code-mode-host next to %s (tool execution requires it; run mewhubctl update)\n", realCodex)
			}
		} else {
			fmt.Println("[WARN] codex    : not found in $MEWHUB_HOME/current/bin/codex or PATH")
		}
	}

	// 3. Sandbox / bwrap / Ubuntu 24.04 AppArmor
	probe := sandbox.ProbeSandbox(context.Background())
	tag := "OK"
	if probe.Tier == sandbox.TierC {
		tag = "WARN"
	}
	fmt.Printf("[%s] sandbox  : %s (%s)\n", tag, probe.Tier, probe.Details)
	if probe.AppArmorRestrictsUserNS {
		fmt.Println("[WARN] apparmor : kernel.apparmor_restrict_unprivileged_userns=1 detected (Ubuntu 24.04+).")
		fmt.Println("                  Install apparmor-mewhub-bwrap profile or run via Docker for Tier-S isolation.")
	}
	for _, w := range probe.Warnings {
		fmt.Printf("       warning  : %s\n", w)
	}

	// 4. Memory
	if totalMem, err := config.DetectTotalMemoryBytes(); err == nil {
		mb := totalMem / (1024 * 1024)
		low := config.IsLowMemoryBytes(totalMem)
		fmt.Printf("[OK]   memory   : %d MiB (LowMemoryProfile=%v)\n", mb, low)
	} else {
		fmt.Println("[INFO] memory   : /proc/meminfo unavailable on this OS")
	}

	// 5. Disk free space
	checkDir := paths.HomeDir
	if _, err := os.Stat(checkDir); err != nil {
		checkDir = "."
	}
	if freeB, err := freeDiskBytes(checkDir); err == nil {
		freeGB := float64(freeB) / (1024 * 1024 * 1024)
		dtag := "OK"
		if freeGB < 1.0 {
			dtag = "WARN"
		}
		fmt.Printf("[%s] disk     : %.2f GiB available at %s\n", dtag, freeGB, checkDir)
	}

	// 6. Config & TLS
	if cfgErr == nil {
		fmt.Printf("[OK]   config   : %s (node_id=%s)\n", paths.ConfigFile, cfg.NodeID)
		if tlsRes, err := tlsutil.Prepare(tlsutil.Options{
			CertsDir:       paths.CertsDir,
			Domain:         cfg.Domain,
			PublicIP:       cfg.PublicIP,
			BehindProxy:    cfg.BehindProxy,
			CustomCertFile: cfg.CustomCertFile,
			CustomKeyFile:  cfg.CustomKeyFile,
		}); err == nil && tlsRes.ShortCode != "" {
			fmt.Printf("[OK]   tls      : SPKI %s (self_signed=%v)\n", tlsRes.ShortCode, tlsRes.SelfSigned)
		}
	} else {
		fmt.Printf("[WARN] config   : %v (run 'mewhubctl install --apply')\n", cfgErr)
	}

	return nil
}

func normalizeOptionalAgentFlag(raw string) (string, error) {
	if strings.TrimSpace(raw) == "" {
		return "", nil
	}
	return parseAgentKindStrict(raw)
}

func cmdPair(args []string) error {
	fs := flag.NewFlagSet("pair", flag.ContinueOnError)
	homeFlag := fs.String("home", "", "MEWHUB_HOME directory")
	agentFlag := fs.String("agent", globalAgentFlag, "Agent runtime (codex|claude|opencode)")
	rotate := fs.Bool("rotate", false, "Rotate access secret and embed the new secret in the pairing QR")
	if err := fs.Parse(args); err != nil {
		return err
	}
	agent, err := normalizeOptionalAgentFlag(*agentFlag)
	if err != nil {
		return err
	}

	paths := resolveWithHomeAndAgent(*homeFlag, agent)
	cfg, err := config.Load(paths.ConfigFile)
	if err != nil {
		return fmt.Errorf("load config: %w", err)
	}
	var plainSecret string
	if *rotate {
		mgr, err := auth.NewManager(auth.ManagerOptions{Config: cfg, ConfigPath: paths.ConfigFile})
		if err != nil {
			return err
		}
		plainSecret, err = mgr.RotateAccessSecret()
		if err != nil {
			return err
		}
	}
	tlsRes, err := tlsutil.Prepare(tlsutil.Options{
		CertsDir:       paths.CertsDir,
		Domain:         cfg.Domain,
		PublicIP:       cfg.PublicIP,
		BehindProxy:    cfg.BehindProxy,
		CustomCertFile: cfg.CustomCertFile,
		CustomKeyFile:  cfg.CustomKeyFile,
	})
	if err != nil {
		return err
	}
	return printConnectionCard(cfg, tlsRes, plainSecret)
}

func cmdKey(args []string) error {
	if len(args) == 0 {
		return fmt.Errorf("usage: mewhubctl key show|rotate [--agent codex|claude|opencode] [--home DIR]")
	}
	action := args[0]
	fs := flag.NewFlagSet("key", flag.ContinueOnError)
	homeFlag := fs.String("home", "", "MEWHUB_HOME directory")
	agentFlag := fs.String("agent", globalAgentFlag, "Agent runtime (codex|claude|opencode)")
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	agent, err := normalizeOptionalAgentFlag(*agentFlag)
	if err != nil {
		return err
	}

	paths := resolveWithHomeAndAgent(*homeFlag, agent)
	cfg, err := config.Load(paths.ConfigFile)
	if err != nil {
		return fmt.Errorf("load config: %w", err)
	}

	switch action {
	case "show":
		hash := cfg.AccessSecretHash
		if len(hash) > 36 {
			hash = hash[:36] + "..."
		}
		fmt.Printf("Access secret is stored ONLY as an Argon2id hash: %s\n", hash)
		fmt.Println("Plaintext secrets are never persisted. Run 'mewhubctl key rotate' to generate a new secret.")
		return nil
	case "rotate":
		mgr, err := auth.NewManager(auth.ManagerOptions{Config: cfg, ConfigPath: paths.ConfigFile})
		if err != nil {
			return err
		}
		newSecret, err := mgr.RotateAccessSecret()
		if err != nil {
			return err
		}
		tlsRes, _ := tlsutil.Prepare(tlsutil.Options{
			CertsDir:    paths.CertsDir,
			Domain:      cfg.Domain,
			PublicIP:    cfg.PublicIP,
			BehindProxy: cfg.BehindProxy,
		})
		fmt.Println("Access secret rotated successfully. Restart mewhubd if running to reload config.")
		return printConnectionCard(cfg, tlsRes, newSecret)
	default:
		return fmt.Errorf("unknown key subcommand %q (expected show|rotate)", action)
	}
}

func cmdDevices(args []string) error {
	if len(args) == 0 {
		return fmt.Errorf("usage: mewhubctl devices list|revoke <device_id> [--agent codex|claude|opencode] [--home DIR]")
	}
	action := args[0]
	fs := flag.NewFlagSet("devices", flag.ContinueOnError)
	homeFlag := fs.String("home", "", "MEWHUB_HOME directory")
	agentFlag := fs.String("agent", globalAgentFlag, "Agent runtime (codex|claude|opencode)")
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	agent, err := normalizeOptionalAgentFlag(*agentFlag)
	if err != nil {
		return err
	}

	paths := resolveWithHomeAndAgent(*homeFlag, agent)
	cfg, err := config.Load(paths.ConfigFile)
	if err != nil {
		cfg = config.DefaultConfig()
	}
	db, err := auth.OpenDeviceDB(paths.DBFile)
	if err != nil {
		return err
	}
	defer db.Close()

	mgr, err := auth.NewManager(auth.ManagerOptions{Config: cfg, DB: db})
	if err != nil {
		return err
	}

	switch action {
	case "list":
		devs, err := mgr.ListDevices()
		if err != nil {
			return err
		}
		if len(devs) == 0 {
			fmt.Println("No paired devices found.")
			return nil
		}
		fmt.Printf("%-24s %-18s %-10s %-10s %s\n", "DEVICE ID", "NAME", "PLATFORM", "STATUS", "LAST SEEN")
		for _, d := range devs {
			st := "active"
			if d.Revoked {
				st = "revoked"
			}
			ts := time.Unix(d.LastSeenAt, 0).Format(time.RFC3339)
			fmt.Printf("%-24s %-18s %-10s %-10s %s\n", d.DeviceID, truncateCard(d.Name, 18), d.Platform, st, ts)
		}
		return nil

	case "revoke":
		rest := fs.Args()
		if len(rest) == 0 {
			return fmt.Errorf("usage: mewhubctl devices revoke <device_id>")
		}
		id := rest[0]
		if err := mgr.RevokeDevice(id); err != nil {
			return err
		}
		fmt.Printf("Revoked device %s\n", id)
		return nil

	default:
		return fmt.Errorf("unknown devices subcommand %q (expected list|revoke)", action)
	}
}

func cmdUpgrade(args []string) error {
	fs := flag.NewFlagSet("upgrade", flag.ContinueOnError)
	homeFlag := fs.String("home", "", "MEWHUB_HOME directory")
	agentFlag := fs.String("agent", globalAgentFlag, "Agent runtime (codex|claude|opencode)")
	mirror := fs.String("mirror", "", "Optional GitHub mirror prefix URL")
	channel := fs.String("channel", "", "Override update channel")
	if err := fs.Parse(args); err != nil {
		return err
	}
	agent, err := normalizeOptionalAgentFlag(*agentFlag)
	if err != nil {
		return err
	}

	paths := resolveWithHomeAndAgent(*homeFlag, agent)
	cfg, _ := config.Load(paths.ConfigFile)
	ch := *channel
	if ch == "" && cfg != nil {
		ch = cfg.UpdateChannel
	}
	if ch == "" {
		ch = "stable"
	}
	mir := *mirror
	if mir == "" && cfg != nil {
		mir = cfg.MirrorPrefix
	}
	pubKey := ""
	listenPort := 0
	if cfg != nil {
		pubKey = cfg.PinnedUpdatePubKey
		listenPort = cfg.ListenPort
	}
	if listenPort <= 0 {
		listenPort = config.DefaultPortForAgentKind(effectiveAgentKind(cfg, agent))
	}

	upd := updater.NewManager(paths.HomeDir, version, codexVersion, ch, pubKey, func(ev updater.ProgressEvent) {
		fmt.Printf("[%s] %.0f%% %s\n", ev.Stage, ev.Progress*100, ev.Message)
	}, nil)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	manifest, err := upd.CheckUpdate(ctx, mir)
	if err != nil {
		return fmt.Errorf("check update: %w", err)
	}
	fmt.Printf("Found WorkPack %s (serial=%d, codex=%s)\n", manifest.PackVersion, manifest.PackSerial, manifest.CodexVersion)
	if err := upd.ApplyFromManifest(ctx, *manifest, "", mir); err != nil {
		return fmt.Errorf("apply upgrade: %w", err)
	}
	if err := notifyWatchdogRestart(listenPort); err == nil {
		fmt.Printf("Switched to %s in TENTATIVE mode and signaled mewhub-watchdog (port %d) to restart.\n", manifest.PackVersion, config.WatchdogSafePortForListenPort(listenPort))
	} else {
		fmt.Printf("Switched to %s in TENTATIVE mode. Restart mewhub-watchdog/mewhubd to activate (watchdog notify: %v).\n", manifest.PackVersion, err)
	}
	return nil
}

func notifyWatchdogRestart(listenPort int) error {
	safePort := config.WatchdogSafePortForListenPort(listenPort)
	client := &http.Client{Timeout: 3 * time.Second}
	resp, err := client.Post(fmt.Sprintf("http://127.0.0.1:%d/restart", safePort), "application/json", nil)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	return nil
}

func cmdRollback(args []string) error {
	fs := flag.NewFlagSet("rollback", flag.ContinueOnError)
	homeFlag := fs.String("home", "", "MEWHUB_HOME directory")
	agentFlag := fs.String("agent", globalAgentFlag, "Agent runtime (codex|claude|opencode)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	agent, err := normalizeOptionalAgentFlag(*agentFlag)
	if err != nil {
		return err
	}

	paths := resolveWithHomeAndAgent(*homeFlag, agent)
	upd := updater.NewManager(paths.HomeDir, version, codexVersion, "stable", "", nil, nil)
	restored, err := upd.Rollback()
	if err != nil {
		return err
	}
	fmt.Printf("Rolled back current symlink to previous release %s\n", restored)
	return nil
}

func cmdAttach(args []string) error {
	fs := flag.NewFlagSet("attach", flag.ContinueOnError)
	homeFlag := fs.String("home", "", "MEWHUB_HOME directory")
	agentFlag := fs.String("agent", globalAgentFlag, "Agent runtime (codex|claude|opencode)")
	execAgent := fs.Bool("exec", false, "Directly launch agent CLI resume (<codex resume>, <claude --resume>, or <opencode --session>) in the session workspace")
	if err := fs.Parse(args); err != nil {
		return err
	}
	agent, err := normalizeOptionalAgentFlag(*agentFlag)
	if err != nil {
		return err
	}

	rest := fs.Args()
	if len(rest) == 0 {
		return fmt.Errorf("usage: mewhubctl attach <session_id> [--agent codex|claude|opencode] [--home DIR] [--exec]")
	}
	sid := rest[0]
	paths := resolveWithHomeAndAgent(*homeFlag, agent)
	cfg, _ := config.Load(paths.ConfigFile)
	nodeID := ""
	if cfg != nil {
		nodeID = cfg.NodeID
	}

	st, err := protocol.OpenStore(protocol.StoreOptions{DBPath: paths.DBFile, NodeID: nodeID})
	if err != nil {
		return err
	}
	defer st.Close()

	sess, err := st.GetSession(sid)
	if err != nil {
		return err
	}

	fmt.Printf("Session   : %s (%s)\n", sess.SessionID, sess.Title)
	fmt.Printf("Workspace : %s\n", sess.WorkspaceID)
	fmt.Printf("Engine    : %s\n", sess.EngineID)
	fmt.Printf("Thread ID : %s\n", sess.ThreadID)
	fmt.Printf("State     : %s (last_seq=%d)\n", sess.State, sess.LastSeq)

	recent, _ := st.ListRecentEvents(sid, 15)
	if len(recent) > 0 {
		fmt.Println("\nRecent events:")
		for _, ev := range recent {
			raw, _ := json.Marshal(ev.Payload)
			fmt.Printf("  #%d [%s] %s\n", ev.Seq, ev.Type, truncateCard(string(raw), 100))
		}
	}

	if sess.EngineID == engine.EngineClaudeCode && sess.ThreadID != "" && !*execAgent {
		fmt.Printf("\nClaude Code session: run 'mewhubctl --agent claude attach %s --exec' or 'claude --resume %s' to attach interactively.\n", sess.SessionID, sess.ThreadID)
		return nil
	}
	if sess.EngineID == engine.EngineOpenCode && sess.ThreadID != "" && !*execAgent {
		fmt.Printf("\nOpenCode session: run 'mewhubctl --agent opencode attach %s --exec' or 'opencode --session %s' to attach interactively.\n", sess.SessionID, sess.ThreadID)
		return nil
	}

	if *execAgent && sess.ThreadID != "" {
		var cmd *exec.Cmd
		switch sess.EngineID {
		case engine.EngineClaudeCode:
			claudeBin := engine.ResolveClaudeBinary("", paths.HomeDir)
			if claudeBin == "" {
				claudeBin = "claude"
			}
			cmd = exec.Command(claudeBin, "--resume", sess.ThreadID)
		case engine.EngineOpenCode:
			ocBin := engine.ResolveOpenCodeBinary("", paths.HomeDir)
			if ocBin == "" {
				ocBin = "opencode"
			}
			cmd = exec.Command(ocBin, "--session", sess.ThreadID)
		default:
			codexBin := filepath.Join(paths.CurrentLink, "bin", "codex")
			if _, err := os.Stat(codexBin); err != nil {
				codexBin = "codex"
			}
			cmd = exec.Command(codexBin, "resume", sess.ThreadID)
		}
		cmd.Stdin = os.Stdin
		cmd.Stdout = os.Stdout
		cmd.Stderr = os.Stderr
		if sess.WorktreePath != "" {
			cmd.Dir = sess.WorktreePath
		}
		return cmd.Run()
	}
	return nil
}

func detectPublicIP() string {
	client := &http.Client{Timeout: 3 * time.Second}
	for _, u := range []string{"https://api.ipify.org", "https://ifconfig.me/ip"} {
		resp, err := client.Get(u)
		if err != nil {
			continue
		}
		raw, _ := io.ReadAll(io.LimitReader(resp.Body, 128))
		_ = resp.Body.Close()
		ipStr := strings.TrimSpace(string(raw))
		if net.ParseIP(ipStr) != nil {
			return ipStr
		}
	}
	return detectLocalLANIP()
}

func detectLocalLANIP() string {
	conn, err := net.DialTimeout("udp", "8.8.8.8:80", 500*time.Millisecond)
	if err == nil {
		defer conn.Close()
		if addr, ok := conn.LocalAddr().(*net.UDPAddr); ok && addr.IP != nil {
			return addr.IP.String()
		}
	}
	ifaces, err := net.InterfaceAddrs()
	if err == nil {
		for _, a := range ifaces {
			if ipNet, ok := a.(*net.IPNet); ok && !ipNet.IP.IsLoopback() && ipNet.IP.To4() != nil {
				return ipNet.IP.String()
			}
		}
	}
	return "127.0.0.1"
}

func appendWorkspaceIfMissing(list []config.WorkspaceConfig, ws config.WorkspaceConfig) []config.WorkspaceConfig {
	for _, existing := range list {
		if existing.Path == ws.Path || existing.ID == ws.ID {
			return list
		}
	}
	return append(list, ws)
}

func currentUsername() string {
	if u, err := user.Current(); err == nil && u.Username != "" {
		return u.Username
	}
	if v := os.Getenv("USER"); v != "" {
		return v
	}
	return "root"
}

func loadTemplateOrFallback(paths config.Paths, name, fallback string) string {
	for _, p := range []string{
		filepath.Join(paths.CurrentLink, "templates", name),
		filepath.Join(paths.HomeDir, "templates", name),
		filepath.Join("templates", name),
	} {
		if raw, err := os.ReadFile(p); err == nil {
			return string(raw)
		}
	}
	return fallback
}

func renderTemplate(tmplStr string, data any) (string, error) {
	t, err := template.New("t").Parse(tmplStr)
	if err != nil {
		return "", err
	}
	var buf bytes.Buffer
	if err := t.Execute(&buf, data); err != nil {
		return "", err
	}
	return buf.String(), nil
}

func truncateCard(s string, maxLen int) string {
	if len(s) <= maxLen {
		return s
	}
	if maxLen <= 3 {
		return s[:maxLen]
	}
	return s[:maxLen-3] + "..."
}

const defaultSystemdWatchdogTmpl = `[Unit]
Description=MewHub Work Mode Safe-Mode Watchdog - {{.AgentLabel}} (mewhub-watchdog)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User={{.ServiceUser}}
Environment="MEWHUB_HOME={{.HomeDir}}"
Environment="NO_PROXY=127.0.0.1,localhost,::1"
Environment="PATH=/usr/local/go/bin:/usr/local/node/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
ExecStart={{.HomeDir}}/current/bin/mewhub-watchdog --home {{.HomeDir}} --safe-addr 127.0.0.1:{{.SafePort}}
Restart=always
RestartSec=2
LimitNOFILE=65536
OOMScoreAdjust=-600

[Install]
WantedBy=multi-user.target
`

const defaultSystemdUserWatchdogTmpl = `[Unit]
Description=MewHub Work Mode Safe-Mode Watchdog - {{.AgentLabel}} (mewhub-watchdog)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment="MEWHUB_HOME={{.HomeDir}}"
Environment="NO_PROXY=127.0.0.1,localhost,::1"
Environment="PATH=%h/.local/opt/go/bin:%h/.local/opt/node/bin:%h/.local/bin:/usr/local/go/bin:/usr/local/node/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
ExecStart={{.HomeDir}}/current/bin/mewhub-watchdog --home {{.HomeDir}} --safe-addr 127.0.0.1:{{.SafePort}}
Restart=always
RestartSec=2

[Install]
WantedBy=default.target
`

const defaultLaunchdPlistTmpl = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>{{.LaunchdLabel}}</string>
  <key>ProgramArguments</key>
  <array>
    <string>{{.HomeDir}}/current/bin/mewhub-watchdog</string>
    <string>--home</string>
    <string>{{.HomeDir}}</string>
    <string>--safe-addr</string>
    <string>127.0.0.1:{{.SafePort}}</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>MEWHUB_HOME</key><string>{{.HomeDir}}</string>
    <key>PATH</key><string>/opt/homebrew/bin:/usr/local/go/bin:/usr/local/node/bin:/usr/local/bin:/usr/bin:/bin</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
</dict>
</plist>
`

const defaultDockerComposeTmpl = `services:
  {{.ContainerName}}:
    container_name: {{.ContainerName}}
    image: debian:bookworm-slim
    restart: unless-stopped
    ports:
      - "{{.Port}}:{{.Port}}"
    volumes:
      - "{{.HomeDir}}:/opt/mewhub"
      - "{{.WorkspaceDir}}:/workspace"
    command: ["/opt/mewhub/current/bin/mewhub-watchdog", "--home", "/opt/mewhub", "--safe-addr", "127.0.0.1:{{.SafePort}}"]
`
