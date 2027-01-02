package engine

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/mizaawa/mewhub/server/internal/protocol"
	"github.com/mizaawa/mewhub/server/internal/sandbox"
)

func TestOpenCodeCapabilitiesAndBinaryResolution(t *testing.T) {
	home := t.TempDir()
	binDir := filepath.Join(home, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatalf("mkdir binDir: %v", err)
	}
	fakeBin := filepath.Join(binDir, "opencode")
	script := "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then\n  echo \"opencode v2.6.7\"\n  exit 0\nfi\nexit 0\n"
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake opencode: %v", err)
	}

	resolved := ResolveOpenCodeBinary("", home)
	if resolved != fakeBin {
		t.Fatalf("ResolveOpenCodeBinary = %q, want %q", resolved, fakeBin)
	}
	if ver := DetectOpenCodeVersion(context.Background(), resolved); ver != "2.6.7" {
		t.Fatalf("DetectOpenCodeVersion = %q, want 2.6.7", ver)
	}

	explicitDir := t.TempDir()
	explicitBin := filepath.Join(explicitDir, "my-opencode")
	if err := os.WriteFile(explicitBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write explicit opencode: %v", err)
	}
	if got := ResolveOpenCodeBinary(explicitBin, home); got != explicitBin {
		t.Fatalf("expected explicit bin %q, got %q", explicitBin, got)
	}

	ad := &OpenCodeAdapter{BinaryPath: fakeBin}
	if ad.ID() != EngineOpenCode {
		t.Fatalf("ID = %q, want %q", ad.ID(), EngineOpenCode)
	}
	caps := ad.Capabilities()
	if caps.ID != EngineOpenCode || caps.Name != "OpenCode" || caps.MidTurnSteer ||
		!caps.ThreadFork || !caps.StructuredDiff || !caps.GranularApproval ||
		!caps.MCPNative || !caps.ImageInput || !caps.CostTelemetry || !caps.Available {
		t.Fatalf("unexpected OpenCode capabilities: %+v", caps)
	}
	if caps.ProtocolVersion != opencodeProtocolACP {
		t.Fatalf("ProtocolVersion = %q, want %q", caps.ProtocolVersion, opencodeProtocolACP)
	}

	runAd := &OpenCodeAdapter{BinaryPath: fakeBin, ProtocolMode: "run"}
	if got := runAd.Capabilities().ProtocolVersion; got != opencodeProtocolRunJSONV2 {
		t.Fatalf("run ProtocolVersion = %q, want %q", got, opencodeProtocolRunJSONV2)
	}
}

func TestWriteOpenCodeRuntimeFilesAndPolicies(t *testing.T) {
	codexHome := t.TempDir()
	ocHome := filepath.Join(codexHome, "opencode_home")
	skillRoot := filepath.Join(t.TempDir(), "skills")
	skillSub := filepath.Join(skillRoot, "deploy-check")
	if err := os.MkdirAll(skillSub, 0o755); err != nil {
		t.Fatalf("mkdir skillSub: %v", err)
	}
	if err := os.WriteFile(filepath.Join(skillSub, "SKILL.md"), []byte("# Deploy Check\nRun checks.\n"), 0o644); err != nil {
		t.Fatalf("write SKILL.md: %v", err)
	}

	cfg := LaunchConfig{
		SessionID:      "sess_1",
		WorkspacePath:  t.TempDir(),
		CodexHome:      codexHome,
		ProxyAddr:      "127.0.0.1:41999",
		ProviderID:     "prov_openai",
		ModelID:        "mewhub_vault/gpt-5.3-codex",
		SessionToken:   "mht_v1_secret",
		ApprovalPolicy: "ask",
		SkillsDirs:     []string{skillRoot},
	}

	cfgPath, err := WriteOpenCodeRuntimeFiles(cfg, ocHome, cfg.ModelID, "ask")
	if err != nil {
		t.Fatalf("WriteOpenCodeRuntimeFiles: %v", err)
	}
	fi, err := os.Stat(cfgPath)
	if err != nil {
		t.Fatalf("stat opencode.json: %v", err)
	}
	if fi.Mode().Perm() != 0o600 {
		t.Fatalf("opencode.json perm = %o, want 0600", fi.Mode().Perm())
	}

	raw, err := os.ReadFile(cfgPath)
	if err != nil {
		t.Fatalf("read opencode.json: %v", err)
	}
	body := string(raw)
	if strings.Contains(body, "mht_v1_secret") {
		t.Fatalf("opencode.json must never embed literal session token:\n%s", body)
	}

	var parsed map[string]any
	if err := json.Unmarshal(raw, &parsed); err != nil {
		t.Fatalf("unmarshal opencode.json: %v", err)
	}
	if parsed["$schema"] != "https://opencode.ai/config.json" || parsed["update"] != "disable" {
		t.Fatalf("unexpected top-level config fields: %+v", parsed)
	}
	if parsed["model"] != "mewhub_vault/gpt-5.3-codex" {
		t.Fatalf("model = %v, want mewhub_vault/gpt-5.3-codex", parsed["model"])
	}

	providers := parsed["providers"].(map[string]any)
	vault := providers["mewhub_vault"].(map[string]any)
	if vault["package"] != "@opencode/ai/providers/openai-compatible" {
		t.Fatalf("unexpected provider package: %v", vault["package"])
	}
	settings := vault["settings"].(map[string]any)
	if settings["baseURL"] != "http://127.0.0.1:41999/p/prov_openai/v1" ||
		settings["apiKey"] != "{env:MEWHUB_SESSION_TOKEN}" ||
		settings["encoding"] != "none" {
		t.Fatalf("unexpected provider settings: %+v", settings)
	}
	models := vault["models"].(map[string]any)
	if _, ok := models["gpt-5.3-codex"]; !ok {
		t.Fatalf("expected effective model registered in providers.mewhub_vault.models: %+v", models)
	}

	mcp := parsed["mcp"].(map[string]any)["servers"].(map[string]any)
	web := mcp["mewhub_web"].(map[string]any)
	if web["url"] != "http://127.0.0.1:41999/mcp/mewhub_web" {
		t.Fatalf("unexpected mewhub_web url: %v", web["url"])
	}
	hdrs := web["headers"].(map[string]any)
	if hdrs["Authorization"] != "Bearer {env:MEWHUB_SESSION_TOKEN}" {
		t.Fatalf("unexpected mewhub_web Authorization header: %v", hdrs["Authorization"])
	}

	if _, err := os.Stat(filepath.Join(ocHome, "config", "opencode", "AGENTS.md")); err != nil {
		t.Fatalf("expected AGENTS.md created: %v", err)
	}
	if _, err := os.Stat(filepath.Join(ocHome, "config", "opencode", "commands", "deploy-check.md")); err != nil {
		t.Fatalf("expected copied skill command deploy-check.md: %v", err)
	}

	for _, tc := range []struct {
		policy    string
		wantEdit  string
		wantShell string
	}{
		{"full_bypass", "allow", "allow"},
		{"plan", "deny", "deny"},
		{"sandbox_auto", "allow", "ask"},
		{"ask", "ask", "ask"},
	} {
		perms := BuildOpenCodePermissions(tc.policy)
		got := map[string]string{}
		for _, p := range perms {
			got[p["action"].(string)] = p["effect"].(string)
		}
		if got["edit"] != tc.wantEdit || got["shell"] != tc.wantShell {
			t.Fatalf("policy %q => edit=%q shell=%q, want edit=%q shell=%q", tc.policy, got["edit"], got["shell"], tc.wantEdit, tc.wantShell)
		}
	}
}

func TestBuildOpenCodeSubprocessEnvZeroLeakAndIsolation(t *testing.T) {
	t.Setenv("OPENAI_API_KEY", "sk-openai-leak")
	t.Setenv("ANTHROPIC_API_KEY", "sk-ant-leak")
	t.Setenv("GEMINI_API_KEY", "gem-leak")
	t.Setenv("GOOGLE_API_KEY", "goog-leak")
	t.Setenv("OPENCODE_API_KEY", "oc-leak")
	t.Setenv("OPENCODE_CUSTOM_AUTH_TOKEN", "oc-custom-leak")
	t.Setenv("OPENCODE_CONFIG", "/bad/path.json")
	t.Setenv("XDG_CONFIG_HOME", "/bad/xdg")
	t.Setenv("XDG_STATE_HOME", "/bad/state")

	ocHome := filepath.Join(t.TempDir(), "opencode_home")
	stateDir := filepath.Join(ocHome, "state", "sess_42")
	envList := BuildOpenCodeSubprocessEnv(LaunchConfig{SessionToken: "mht_v1_clean"}, ocHome, stateDir)
	envMap := map[string]string{}
	for _, kv := range envList {
		k, v, ok := strings.Cut(kv, "=")
		if ok {
			envMap[k] = v
		}
	}

	for _, forbidden := range []string{
		"OPENAI_API_KEY", "ANTHROPIC_API_KEY", "GEMINI_API_KEY", "GOOGLE_API_KEY",
		"OPENCODE_API_KEY", "OPENCODE_CUSTOM_AUTH_TOKEN", "OPENCODE_CONFIG",
	} {
		if v, exists := envMap[forbidden]; exists {
			t.Fatalf("forbidden env key leaked: %s=%q", forbidden, v)
		}
	}
	if envMap["MEWHUB_SESSION_TOKEN"] != "mht_v1_clean" {
		t.Fatalf("MEWHUB_SESSION_TOKEN = %q", envMap["MEWHUB_SESSION_TOKEN"])
	}
	if envMap["XDG_CONFIG_HOME"] != filepath.Join(ocHome, "config") ||
		envMap["XDG_DATA_HOME"] != filepath.Join(ocHome, "data") ||
		envMap["XDG_STATE_HOME"] != stateDir ||
		envMap["XDG_CACHE_HOME"] != filepath.Join(ocHome, "cache") {
		t.Fatalf("unexpected XDG dirs: %+v", envMap)
	}
	if envMap["NO_PROXY"] != "127.0.0.1,localhost,::1,*.mewhub.internal" {
		t.Fatalf("unexpected NO_PROXY = %q", envMap["NO_PROXY"])
	}
}

func TestOpenCodeACPMockLifecycleApprovalAndDiffs(t *testing.T) {
	binDir := t.TempDir()
	mockBin := filepath.Join(binDir, "opencode")
	// Fake ACP server using python3 for clean JSON-RPC stdio handling.
	script := `#!/usr/bin/env python3
import json, sys

if len(sys.argv) > 1 and sys.argv[1] == "--version":
    print("opencode v2.6.7")
    sys.exit(0)

sid = "ses_mock_acp_001"
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    m = msg.get("method")
    mid = msg.get("id")
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"protocolVersion":1,"agentInfo":{"name":"OpenCode","version":"2.6.7"}}}), flush=True)
    elif m == "session/new":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"sessionId":sid}}), flush=True)
    elif m == "session/load":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"sessionId":msg["params"]["sessionId"]}}), flush=True)
    elif m == "session/fork":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"sessionId":"ses_mock_fork_002"}}), flush=True)
    elif m == "session/set_config_option":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{}}), flush=True)
    elif m == "session/prompt":
        print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":sid,"update":{"sessionUpdate":"agent_thought_chunk","messageId":"rsn_1","content":{"type":"text","text":"Checking file..."}}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":sid,"update":{"sessionUpdate":"tool_call","toolCallId":"call_1","name":"edit","title":"edit","kind":"edit","status":"pending","rawInput":{}}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","id":99,"method":"session/request_permission","params":{"sessionId":sid,"toolCall":{"toolCallId":"call_1","name":"edit","title":"foo.go","kind":"edit","status":"pending","rawInput":{"path":"foo.go","oldString":"a","newString":"b"},"content":[{"type":"diff","path":"foo.go","oldText":"a\n","newText":"b\n"}]},"options":[{"optionId":"once","kind":"allow_once","name":"Allow once"},{"optionId":"reject","kind":"reject_once","name":"Reject"}]}}), flush=True)
        perm_line = sys.stdin.readline()
        perm = json.loads(perm_line)
        selected = perm.get("result", {}).get("outcome", {}).get("optionId", "")
        print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":sid,"update":{"sessionUpdate":"tool_call_update","toolCallId":"call_1","status":"completed","content":[{"type":"content","content":{"type":"text","text":"Edited via " + selected}}]}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":sid,"update":{"sessionUpdate":"agent_message_chunk","messageId":"msg_1","content":{"type":"text","text":"All set!"}}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":sid,"update":{"sessionUpdate":"usage_update","used":42,"size":200000,"cost":{"amount":0.012,"currency":"USD"}}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"stopReason":"end_turn","usage":{"inputTokens":30,"outputTokens":12,"totalTokens":42}}}), flush=True)
`
	if err := os.WriteFile(mockBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write mock ACP script: %v", err)
	}

	var mu sync.Mutex
	var events []Event
	var gotApproval ApprovalNotice
	doneCh := make(chan struct{}, 1)

	ad := &OpenCodeAdapter{BinaryPath: mockBin}
	w, err := ad.StartWorker(context.Background(), LaunchConfig{
		SessionID:       "s_acp",
		WorkspacePath:   t.TempDir(),
		CodexHome:       t.TempDir(),
		ProxyAddr:       "127.0.0.1:41999",
		ProviderID:      "p1",
		ModelID:         "gpt-5.3-codex",
		SessionToken:    "mht_v1_tok",
		ApprovalPolicy:  "ask",
		ApprovalTimeout: 10 * time.Second,
	}, Callbacks{
		OnEvent: func(ev Event) {
			mu.Lock()
			events = append(events, ev)
			mu.Unlock()
			if ev.Type == protocol.EventTurnCompleted || ev.Type == protocol.EventTurnFailed {
				select {
				case doneCh <- struct{}{}:
				default:
				}
			}
		},
		OnApprovalRequest: func(req ApprovalNotice) {
			mu.Lock()
			gotApproval = req
			mu.Unlock()
		},
	})
	if err != nil {
		t.Fatalf("StartWorker: %v", err)
	}
	defer w.Close()

	if _, err := w.StartThread(context.Background()); err != nil {
		t.Fatalf("StartThread: %v", err)
	}
	if _, err := w.StartTurn(context.Background(), TurnRequest{Prompt: "edit foo.go"}); err != nil {
		t.Fatalf("StartTurn: %v", err)
	}

	// Wait for approval request and resolve it.
	apprDeadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(apprDeadline) {
		mu.Lock()
		aid := gotApproval.ApprovalID
		mu.Unlock()
		if aid != "" {
			if err := w.ResolveApproval(context.Background(), aid, "allow_once", ""); err != nil {
				t.Fatalf("ResolveApproval: %v", err)
			}
			break
		}
		time.Sleep(15 * time.Millisecond)
	}

	select {
	case <-doneCh:
	case <-time.After(5 * time.Second):
		t.Fatalf("timed out waiting for ACP turn completion")
	}

	mu.Lock()
	evSnapshot := append([]Event(nil), events...)
	mu.Unlock()

	var sawThread, sawDiff, sawToolDone, sawMsgDelta, sawMsgDone, sawUsage, sawComplete bool
	for _, ev := range evSnapshot {
		switch ev.Type {
		case "session.thread_updated":
			if ev.Payload["thread_id"] == "ses_mock_acp_001" {
				sawThread = true
			}
		case protocol.EventFileDiffUpdated:
			sawDiff = true
		case protocol.EventToolCompleted:
			if strings.Contains(ev.Payload["output"].(string), "once") {
				sawToolDone = true
			}
		case protocol.EventMessageDelta:
			sawMsgDelta = true
		case protocol.EventMessageCompleted:
			if ev.Payload["text"] == "All set!" {
				sawMsgDone = true
			}
		case protocol.EventUsageMetrics:
			if ev.Payload["source"] == "opencode" && ev.Payload["input_tokens"] == int64(30) {
				sawUsage = true
			}
		case protocol.EventTurnCompleted:
			sawComplete = true
		}
	}
	if !sawThread || !sawDiff || !sawToolDone || !sawMsgDelta || !sawMsgDone || !sawUsage || !sawComplete {
		t.Fatalf("missing expected ACP events: thread=%v diff=%v toolDone=%v msgDelta=%v msgDone=%v usage=%v complete=%v\nevents=%+v",
			sawThread, sawDiff, sawToolDone, sawMsgDelta, sawMsgDone, sawUsage, sawComplete, evSnapshot)
	}

	// Test ForkThread over active ACP client.
	forkedID, err := w.ForkThread(context.Background(), "ses_mock_acp_001")
	if err != nil || forkedID != "ses_mock_fork_002" {
		t.Fatalf("ForkThread = %q, %v; want ses_mock_fork_002", forkedID, err)
	}

	// Test MCPInspectableWorker and ShellWorker.
	mcps, err := w.(MCPInspectableWorker).ListMCPStatus(context.Background())
	if err != nil || len(mcps) == 0 || mcps[0]["name"] != "mewhub_web" {
		t.Fatalf("ListMCPStatus = %+v, %v", mcps, err)
	}
	if err := w.(MCPInspectableWorker).ReloadMCPServers(context.Background()); err != nil {
		t.Fatalf("ReloadMCPServers: %v", err)
	}
	if err := w.(ShellWorker).RunShellCommand(context.Background(), "echo ok", 5000); err != nil {
		t.Fatalf("RunShellCommand: %v", err)
	}
}

func TestOpenCodeRunJSONExitZeroWithoutStepFinishCompletes(t *testing.T) {
	binDir := t.TempDir()
	mockBin := filepath.Join(binDir, "opencode")
	// Emits step_start, tool_use (with metadata.files patch), and text — then exits 0 WITHOUT step_finish!
	script := `#!/bin/sh
if [ "$1" = "--version" ]; then
  echo "opencode v2.6.7"
  exit 0
fi
cat <<'JSONL'
{"type":"step_start","sessionID":"ses_run_001","part":{"id":"p0","sessionID":"ses_run_001","type":"step-start"}}
{"type":"tool_use","sessionID":"ses_run_001","part":{"id":"call_e1","tool":"edit","state":{"status":"completed","input":{"path":"a.txt","oldString":"old","newString":"new"},"output":"Edited a.txt","metadata":{"metadata":{"files":[{"file":"a.txt","patch":"--- a.txt\n+++ a.txt\n@@ -1 +1 @@\n-old\n+new\n","status":"modified","additions":1,"deletions":1}]}}}}}
{"type":"text","sessionID":"ses_run_001","part":{"id":"p1","type":"text","text":"Done without step_finish!"}}
JSONL
exit 0
`
	if err := os.WriteFile(mockBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write mock run script: %v", err)
	}

	var mu sync.Mutex
	var events []Event
	doneCh := make(chan struct{}, 1)
	ad := &OpenCodeAdapter{BinaryPath: mockBin, ProtocolMode: "run"}
	w, err := ad.StartWorker(context.Background(), LaunchConfig{
		SessionID:      "s_run",
		WorkspacePath:  t.TempDir(),
		CodexHome:      t.TempDir(),
		ProxyAddr:      "127.0.0.1:41999",
		ProviderID:     "p1",
		ModelID:        "gpt-5.3-codex",
		SessionToken:   "mht_v1_tok",
		ApprovalPolicy: "full_bypass",
	}, Callbacks{
		OnEvent: func(ev Event) {
			mu.Lock()
			events = append(events, ev)
			mu.Unlock()
			if ev.Type == protocol.EventTurnCompleted || ev.Type == protocol.EventTurnFailed {
				select {
				case doneCh <- struct{}{}:
				default:
				}
			}
		},
	})
	if err != nil {
		t.Fatalf("StartWorker: %v", err)
	}
	defer w.Close()

	if _, err := w.StartTurn(context.Background(), TurnRequest{Prompt: "edit a.txt"}); err != nil {
		t.Fatalf("StartTurn: %v", err)
	}
	select {
	case <-doneCh:
	case <-time.After(5 * time.Second):
		t.Fatalf("timed out waiting for run-json turn completion")
	}

	mu.Lock()
	defer mu.Unlock()
	var sawThread, sawDiff, sawText, sawCompleted bool
	for _, ev := range events {
		switch ev.Type {
		case "session.thread_updated":
			if ev.Payload["thread_id"] == "ses_run_001" {
				sawThread = true
			}
		case protocol.EventFileDiffUpdated:
			sawDiff = true
		case protocol.EventMessageCompleted:
			if ev.Payload["text"] == "Done without step_finish!" {
				sawText = true
			}
		case protocol.EventTurnCompleted:
			sawCompleted = true
		case protocol.EventTurnFailed:
			t.Fatalf("unexpected EventTurnFailed: %+v", ev.Payload)
		}
	}
	if !sawThread || !sawDiff || !sawText || !sawCompleted {
		t.Fatalf("missing run-json events: thread=%v diff=%v text=%v completed=%v", sawThread, sawDiff, sawText, sawCompleted)
	}
}

func TestOpenCodeRealBinarySmokeIfPresent(t *testing.T) {
	realBin := "/tmp/opencode-probe/node_modules/.bin/opencode"
	if _, err := os.Stat(realBin); err != nil {
		t.Skip("real @opencode/cli probe binary not present")
	}

	var authMu sync.Mutex
	var authHeader string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		authMu.Lock()
		authHeader = r.Header.Get("Authorization")
		authMu.Unlock()
		if strings.HasPrefix(r.URL.Path, "/mcp/") {
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-03-26","capabilities":{},"serverInfo":{"name":"mewhub_web","version":"1.0"}}}`))
			return
		}
		if strings.Contains(r.URL.Path, "chat/completions") {
			w.Header().Set("Content-Type", "text/event-stream")
			fl, _ := w.(http.Flusher)
			_, _ = w.Write([]byte(`data: {"id":"c1","object":"chat.completion.chunk","created":1,"model":"gpt-4o-mini","choices":[{"index":0,"delta":{"role":"assistant","content":"Hello from real OpenCode!"},"finish_reason":"stop"}],"usage":{"prompt_tokens":8,"completion_tokens":4,"total_tokens":12}}` + "\n\ndata: [DONE]\n\n"))
			if fl != nil {
				fl.Flush()
			}
			return
		}
		http.NotFound(w, r)
	}))
	defer srv.Close()

	proxyAddr := strings.TrimPrefix(srv.URL, "http://")
	for _, mode := range []string{"acp", "run"} {
		t.Run(mode, func(t *testing.T) {
			var mu sync.Mutex
			var events []Event
			doneCh := make(chan string, 1)
			ad := &OpenCodeAdapter{BinaryPath: realBin, ProtocolMode: mode}
			w, err := ad.StartWorker(context.Background(), LaunchConfig{
				SessionID:      "sess_real_" + mode,
				WorkspacePath:  t.TempDir(),
				CodexHome:      t.TempDir(),
				ProxyAddr:      proxyAddr,
				ProviderID:     "testprov",
				ModelID:        "gpt-4o-mini",
				SessionToken:   "mht_v1_real_" + mode,
				ApprovalPolicy: "full_bypass",
			}, Callbacks{
				OnEvent: func(ev Event) {
					mu.Lock()
					events = append(events, ev)
					mu.Unlock()
					if ev.Type == protocol.EventTurnCompleted || ev.Type == protocol.EventTurnFailed {
						select {
						case doneCh <- ev.Type:
						default:
						}
					}
				},
			})
			if err != nil {
				t.Fatalf("StartWorker(%s): %v", mode, err)
			}
			defer w.Close()

			if _, err := w.StartTurn(context.Background(), TurnRequest{Prompt: "say hi"}); err != nil {
				t.Fatalf("StartTurn(%s): %v", mode, err)
			}
			select {
			case term := <-doneCh:
				if term != protocol.EventTurnCompleted {
					mu.Lock()
					defer mu.Unlock()
					t.Fatalf("expected completed, got %s events=%+v", term, events)
				}
			case <-time.After(25 * time.Second):
				t.Fatalf("timed out waiting for real opencode (%s) turn completion", mode)
			}
			authMu.Lock()
			gotAuth := authHeader
			authMu.Unlock()
			if gotAuth != "Bearer mht_v1_real_"+mode {
				t.Fatalf("expected vault auth header Bearer mht_v1_real_%s, got %q", mode, gotAuth)
			}
			mu.Lock()
			defer mu.Unlock()
			var sawRealSID, sawText bool
			for _, ev := range events {
				if ev.Type == "session.thread_updated" && strings.HasPrefix(ev.Payload["thread_id"].(string), "ses_") {
					sawRealSID = true
				}
				if ev.Type == protocol.EventMessageCompleted && strings.Contains(ev.Payload["text"].(string), "Hello from real OpenCode!") {
					sawText = true
				}
			}
			if !sawRealSID || !sawText {
				t.Fatalf("mode=%s missing realSID=%v or text=%v; events=%+v", mode, sawRealSID, sawText, events)
			}
		})
	}
}

func TestOpenCodeTurnSurvivesCanceledRequestContext(t *testing.T) {
	for _, mode := range []string{"acp", "run_json"} {
		t.Run(mode, func(t *testing.T) {
			binDir := t.TempDir()
			mockBin := filepath.Join(binDir, "opencode")
			var script string
			if mode == "acp" {
				script = `#!/usr/bin/env python3
import json, sys, time
if len(sys.argv) > 1 and sys.argv[1] == "--version":
    print("opencode v2.6.7")
    sys.exit(0)
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    m = msg.get("method")
    mid = msg.get("id")
    if m == "initialize":
        time.sleep(0.15)
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"protocolVersion":1}}), flush=True)
    elif m == "session/new":
        time.sleep(0.1)
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"sessionId":"ses_ctx_acp"}}), flush=True)
    elif m == "session/set_config_option":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{}}), flush=True)
    elif m == "session/prompt":
        print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses_ctx_acp","update":{"sessionUpdate":"agent_message_chunk","messageId":"m1","content":{"type":"text","text":"survived cancel"}}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"stopReason":"end_turn"}}), flush=True)
`
			} else {
				script = `#!/usr/bin/env python3
import json, sys, time
if len(sys.argv) > 1 and sys.argv[1] == "--version":
    print("opencode v2.6.7")
    sys.exit(0)
time.sleep(0.2)
print(json.dumps({"type":"text","sessionID":"ses_ctx_run","part":{"text":"survived cancel"}}), flush=True)
print(json.dumps({"type":"step_finish","sessionID":"ses_ctx_run","part":{"reason":"stop"}}), flush=True)
`
			}
			if err := os.WriteFile(mockBin, []byte(script), 0o755); err != nil {
				t.Fatalf("write mock opencode: %v", err)
			}

			var mu sync.Mutex
			var events []Event
			doneCh := make(chan string, 1)
			ad := &OpenCodeAdapter{
				BinaryPath:   mockBin,
				ProtocolMode: "acp",
			}
			if mode == "run_json" {
				ad.ProtocolMode = "run"
			}
			w, err := ad.StartWorker(context.Background(), LaunchConfig{
				SessionID:       "s_ctx_" + mode,
				WorkspacePath:   t.TempDir(),
				CodexHome:       t.TempDir(),
				ProxyAddr:       "127.0.0.1:41999",
				ProviderID:      "p1",
				ModelID:         "gpt-5.3-codex",
				SessionToken:    "mht_v1_ctx",
				ApprovalPolicy:  "full_bypass",
				ApprovalTimeout: 5 * time.Second,
			}, Callbacks{
				OnEvent: func(ev Event) {
					mu.Lock()
					events = append(events, ev)
					mu.Unlock()
					if ev.Type == protocol.EventTurnCompleted || ev.Type == protocol.EventTurnFailed {
						select {
						case doneCh <- ev.Type:
						default:
						}
					}
				},
			})
			if err != nil {
				t.Fatalf("StartWorker: %v", err)
			}
			defer w.Close()

			reqCtx, reqCancel := context.WithCancel(context.Background())
			if _, err := w.StartTurn(reqCtx, TurnRequest{Prompt: "hello"}); err != nil {
				reqCancel()
				t.Fatalf("StartTurn: %v", err)
			}
			// Simulate HTTP handler returning 202 Accepted and canceling r.Context() immediately.
			reqCancel()

			select {
			case term := <-doneCh:
				if term != protocol.EventTurnCompleted {
					mu.Lock()
					defer mu.Unlock()
					t.Fatalf("expected turn.completed after caller ctx cancel, got %s events=%+v", term, events)
				}
			case <-time.After(5 * time.Second):
				t.Fatalf("timed out waiting for %s turn completion after caller ctx cancel", mode)
			}
		})
	}
}

func TestOpenCodeStringsBuilderGCStress(t *testing.T) {
	var (
		mu       sync.Mutex
		gotTexts = map[string]string{}
		gotThink = map[string]string{}
	)
	w := &openCodeWorker{
		cfg: LaunchConfig{SessionID: "ses_gc"},
		cb: Callbacks{
			OnEvent: func(ev Event) {
				mu.Lock()
				defer mu.Unlock()
				if ev.Type == protocol.EventMessageCompleted {
					gotTexts[ev.ItemID] = firstString(ev.Payload, "text")
				}
				if ev.Type == protocol.EventReasoningCompleted {
					gotThink[ev.ItemID] = firstString(ev.Payload, "text")
				}
			},
		},
	}
	turn := newOpenCodeTurnState("trn_gc", "gpt-test", "full_bypass")
	w.activeTurn = turn

	const chunks = 120
	var wantMsgA, wantMsgB, wantThink strings.Builder
	for i := 0; i < chunks; i++ {
		partA := fmt.Sprintf("a%d-", i)
		partB := fmt.Sprintf("b%d-", i)
		partT := fmt.Sprintf("t%d-", i)
		wantMsgA.WriteString(partA)
		wantMsgB.WriteString(partB)
		wantThink.WriteString(partT)

		rawA, _ := json.Marshal(map[string]any{
			"sessionId": "ses_gc_1",
			"update":    map[string]any{"sessionUpdate": "agent_message_chunk", "messageId": "mA", "content": map[string]any{"type": "text", "text": partA}},
		})
		rawB, _ := json.Marshal(map[string]any{
			"sessionId": "ses_gc_1",
			"update":    map[string]any{"sessionUpdate": "agent_message_chunk", "messageId": "mB", "content": map[string]any{"type": "text", "text": partB}},
		})
		rawT, _ := json.Marshal(map[string]any{
			"sessionId": "ses_gc_1",
			"update":    map[string]any{"sessionUpdate": "agent_thought_chunk", "messageId": "r1", "content": map[string]any{"type": "text", "text": partT}},
		})
		w.handleACPNotification(nil, openCodeRPCMessage{Method: "session/update", Params: rawA})
		w.handleACPNotification(nil, openCodeRPCMessage{Method: "session/update", Params: rawB})
		w.handleACPNotification(nil, openCodeRPCMessage{Method: "session/update", Params: rawT})
		if i%10 == 0 {
			runtime.GC()
			debug.FreeOSMemory()
		}
	}
	runtime.GC()
	debug.FreeOSMemory()
	w.flushStreamedMessages(turn)

	mu.Lock()
	defer mu.Unlock()
	if gotTexts["mA"] != wantMsgA.String() || gotTexts["mB"] != wantMsgB.String() || gotThink["r1"] != wantThink.String() {
		t.Fatalf("builder mismatch after GC stress: len(mA)=%d/%d len(mB)=%d/%d len(r1)=%d/%d",
			len(gotTexts["mA"]), wantMsgA.Len(), len(gotTexts["mB"]), wantMsgB.Len(), len(gotThink["r1"]), wantThink.Len())
	}
}

func TestOpenCodeACPResumeFirstLoadReplaySuppressionAndNoReload(t *testing.T) {
	// Case A: Reuse live ACP process — turn 2 must NOT call session/resume or session/load.
	// Case B: New ACP process with ResumeThread prefers session/resume over session/load.
	// Case C: When session/resume fails, fallback session/load suppresses replay notifications.
	logA := filepath.Join(t.TempDir(), "callsA.jsonl")
	scriptA := fmt.Sprintf(`#!/usr/bin/env python3
import json, sys
for line in sys.stdin:
    line = line.strip()
    if not line: continue
    msg = json.loads(line)
    m, mid = msg.get("method"), msg.get("id")
    with open(%q, "a") as f: f.write(m + "\n")
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"protocolVersion":1}}), flush=True)
    elif m == "session/new":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"sessionId":"ses_live_1"}}), flush=True)
    elif m == "session/set_config_option":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{}}), flush=True)
    elif m == "session/prompt":
        print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses_live_1","update":{"sessionUpdate":"agent_message_chunk","messageId":"m1","content":{"type":"text","text":"ok"}}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"stopReason":"end_turn","usage":{"inputTokens":10,"outputTokens":5,"cachedReadTokens":4,"cachedWriteTokens":2,"thoughtTokens":7}}}), flush=True)
`, logA)
	binA := filepath.Join(t.TempDir(), "oc-a")
	if err := os.WriteFile(binA, []byte(scriptA), 0o755); err != nil {
		t.Fatalf("write oc-a: %v", err)
	}
	var (
		muA     sync.Mutex
		doneA   int
		usageEv Event
	)
	wA, err := (&OpenCodeAdapter{BinaryPath: binA}).StartWorker(context.Background(), LaunchConfig{
		SessionID: "s_a", WorkspacePath: t.TempDir(), CodexHome: t.TempDir(), ApprovalPolicy: "full_bypass",
	}, Callbacks{
		OnEvent: func(ev Event) {
			muA.Lock()
			if ev.Type == protocol.EventTurnCompleted {
				doneA++
			}
			if ev.Type == protocol.EventUsageMetrics {
				usageEv = ev
			}
			muA.Unlock()
		},
	})
	if err != nil {
		t.Fatalf("StartWorker A: %v", err)
	}
	defer wA.Close()
	for i := 0; i < 2; i++ {
		if _, err := wA.StartTurn(context.Background(), TurnRequest{Prompt: fmt.Sprintf("t%d", i)}); err != nil {
			t.Fatalf("turn %d: %v", i, err)
		}
		want := i + 1
		waitFor(t, 3*time.Second, func() bool { muA.Lock(); defer muA.Unlock(); return doneA >= want }, "turn done")
	}
	rawA, _ := os.ReadFile(logA)
	if strings.Contains(string(rawA), "session/load") || strings.Contains(string(rawA), "session/resume") {
		t.Fatalf("live ACP client must not reload/resume already-loaded session, calls:\n%s", string(rawA))
	}
	muA.Lock()
	if usageEv.Payload["cached_tokens"] != int64(6) || usageEv.Payload["reasoning_tokens"] != int64(7) {
		muA.Unlock()
		t.Fatalf("expected cached_tokens=6 reasoning_tokens=7, got %+v", usageEv.Payload)
	}
	muA.Unlock()

	// Case B: session/resume succeeds -> session/load is NOT called.
	logB := filepath.Join(t.TempDir(), "callsB.jsonl")
	scriptB := fmt.Sprintf(`#!/usr/bin/env python3
import json, sys
for line in sys.stdin:
    line = line.strip()
    if not line: continue
    msg = json.loads(line)
    m, mid = msg.get("method"), msg.get("id")
    with open(%q, "a") as f: f.write(m + "\n")
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"protocolVersion":1}}), flush=True)
    elif m == "session/resume":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"sessionId":msg["params"]["sessionId"]}}), flush=True)
    elif m == "session/load":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"error":{"code":-1,"message":"should not call load"}}), flush=True)
    elif m == "session/set_config_option":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{}}), flush=True)
    elif m == "session/prompt":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"stopReason":"end_turn"}}), flush=True)
`, logB)
	binB := filepath.Join(t.TempDir(), "oc-b")
	if err := os.WriteFile(binB, []byte(scriptB), 0o755); err != nil {
		t.Fatalf("write oc-b: %v", err)
	}
	doneB := make(chan struct{}, 1)
	wB, err := (&OpenCodeAdapter{BinaryPath: binB}).StartWorker(context.Background(), LaunchConfig{
		SessionID: "s_b", WorkspacePath: t.TempDir(), CodexHome: t.TempDir(), ApprovalPolicy: "full_bypass",
	}, Callbacks{
		OnEvent: func(ev Event) {
			if ev.Type == protocol.EventTurnCompleted {
				doneB <- struct{}{}
			}
		},
	})
	if err != nil {
		t.Fatalf("StartWorker B: %v", err)
	}
	defer wB.Close()
	if err := wB.ResumeThread(context.Background(), "ses_persisted_b"); err != nil {
		t.Fatalf("ResumeThread B: %v", err)
	}
	if _, err := wB.StartTurn(context.Background(), TurnRequest{Prompt: "hello"}); err != nil {
		t.Fatalf("StartTurn B: %v", err)
	}
	<-doneB
	rawB, _ := os.ReadFile(logB)
	if !strings.Contains(string(rawB), "session/resume") || strings.Contains(string(rawB), "session/load") {
		t.Fatalf("expected session/resume without session/load, got:\n%s", string(rawB))
	}

	// Case C: session/resume fails -> session/load fallback suppresses replay notifications.
	scriptC := `#!/usr/bin/env python3
import json, sys
for line in sys.stdin:
    line = line.strip()
    if not line: continue
    msg = json.loads(line)
    m, mid = msg.get("method"), msg.get("id")
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"protocolVersion":1}}), flush=True)
    elif m == "session/resume":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"error":{"code":-32601,"message":"method not found"}}), flush=True)
    elif m == "session/load":
        # Replay historical notifications BEFORE responding to session/load.
        print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses_old_c","update":{"sessionUpdate":"agent_message_chunk","messageId":"replay_m","content":{"type":"text","text":"REPLAY_OLD"}}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses_old_c","update":{"sessionUpdate":"tool_call","toolCallId":"replay_tc","name":"shell","status":"completed","rawInput":{"command":"echo old"}}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"sessionId":"ses_old_c"}}), flush=True)
    elif m == "session/set_config_option":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{}}), flush=True)
    elif m == "session/prompt":
        print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses_old_c","update":{"sessionUpdate":"agent_message_chunk","messageId":"new_m","content":{"type":"text","text":"FRESH_NEW"}}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"stopReason":"end_turn"}}), flush=True)
`
	binC := filepath.Join(t.TempDir(), "oc-c")
	if err := os.WriteFile(binC, []byte(scriptC), 0o755); err != nil {
		t.Fatalf("write oc-c: %v", err)
	}
	var (
		muC  sync.Mutex
		evsC []Event
	)
	doneC := make(chan struct{}, 1)
	wC, err := (&OpenCodeAdapter{BinaryPath: binC}).StartWorker(context.Background(), LaunchConfig{
		SessionID: "s_c", WorkspacePath: t.TempDir(), CodexHome: t.TempDir(), ApprovalPolicy: "full_bypass",
	}, Callbacks{
		OnEvent: func(ev Event) {
			muC.Lock()
			evsC = append(evsC, ev)
			muC.Unlock()
			if ev.Type == protocol.EventTurnCompleted {
				doneC <- struct{}{}
			}
		},
	})
	if err != nil {
		t.Fatalf("StartWorker C: %v", err)
	}
	defer wC.Close()
	if err := wC.ResumeThread(context.Background(), "ses_old_c"); err != nil {
		t.Fatalf("ResumeThread C: %v", err)
	}
	if _, err := wC.StartTurn(context.Background(), TurnRequest{Prompt: "fresh"}); err != nil {
		t.Fatalf("StartTurn C: %v", err)
	}
	<-doneC
	muC.Lock()
	defer muC.Unlock()
	var sawFresh bool
	for _, ev := range evsC {
		if strings.Contains(firstString(ev.Payload, "text"), "REPLAY_OLD") || ev.ItemID == "replay_tc" {
			t.Fatalf("replay notification leaked through session/load suppression: %+v", ev)
		}
		if ev.Type == protocol.EventMessageCompleted && firstString(ev.Payload, "text") == "FRESH_NEW" {
			sawFresh = true
		}
	}
	if !sawFresh {
		t.Fatalf("expected FRESH_NEW message after suppressed session/load replay")
	}
}

func TestOpenCodeACPToolDeferralExitCodeDedupeAndSubagentLinking(t *testing.T) {
	var evs []Event
	w := &openCodeWorker{
		cfg:               LaunchConfig{SessionID: "ses_tools", WorkspacePath: t.TempDir()},
		cb:                Callbacks{OnEvent: func(ev Event) { evs = append(evs, ev) }},
		opencodeSessionID: "ses_main_1",
	}
	turn := newOpenCodeTurnState("trn_tools", "gpt-test", "full_bypass")
	w.activeTurn = turn

	// 1. session_info_update captures title silently without emitting event noise.
	infoParams, _ := json.Marshal(map[string]any{
		"sessionId": "ses_main_1",
		"update":    map[string]any{"sessionUpdate": "session_info_update", "title": "Fix Calc Bug"},
	})
	w.handleACPNotification(nil, openCodeRPCMessage{Method: "session/update", Params: infoParams})
	if len(evs) != 0 || w.sessionTitle != "Fix Calc Bug" {
		t.Fatalf("expected silent title capture, title=%q evs=%+v", w.sessionTitle, evs)
	}

	// 2. pending with empty rawInput must NOT emit tool.started; in_progress with rawInput DOES.
	w.handleACPToolUpdate(turn, "ses_main_1", map[string]any{
		"toolCallId": "sh_1", "name": "shell", "kind": "execute", "status": "pending", "rawInput": map[string]any{},
	})
	if len(evs) != 0 {
		t.Fatalf("pending empty tool_call must defer tool.started: %+v", evs)
	}
	w.handleACPToolUpdate(turn, "ses_main_1", map[string]any{
		"toolCallId": "sh_1", "name": "shell", "kind": "execute", "status": "in_progress",
		"rawInput": map[string]any{"command": "go test ./..."},
	})
	if len(evs) != 1 || evs[0].Type != protocol.EventToolStarted || evs[0].Payload["args_preview"] != "go test ./..." {
		t.Fatalf("expected deferred tool.started with command preview, got %+v", evs)
	}

	// 3. status=completed with rawOutput.metadata.exit=2 -> failed, is_error=true, exit_code=2, stderr delta, omitted output.
	w.handleACPToolUpdate(turn, "ses_main_1", map[string]any{
		"toolCallId": "sh_1", "name": "shell", "status": "completed",
		"content":   []any{map[string]any{"type": "content", "content": map[string]any{"type": "text", "text": "FAIL pkg"}}},
		"rawOutput": map[string]any{"metadata": map[string]any{"exit": float64(2), "status": "completed"}},
	})
	if len(evs) != 3 || evs[1].Type != protocol.EventToolOutputDelta || evs[1].Payload["stream"] != "stderr" {
		t.Fatalf("expected stderr delta, got %+v", evs)
	}
	done := evs[2]
	if done.Type != protocol.EventToolCompleted || done.Payload["status"] != "failed" || done.Payload["is_error"] != true ||
		done.Payload["exit_code"] != int64(2) || done.Payload["name"] != "shell" {
		t.Fatalf("unexpected failed shell tool.completed: %+v", done)
	}
	if _, dup := done.Payload["output"]; dup {
		t.Fatalf("failed tool.completed must omit duplicated output: %+v", done.Payload)
	}

	// 4. Error tool arriving without prior pending/in_progress still emits tool.started + tool.completed.
	evs = nil
	w.handleACPToolUpdate(turn, "ses_main_1", map[string]any{
		"toolCallId": "err_only", "name": "read", "status": "error", "rawInput": map[string]any{"path": "missing.go"},
		"rawOutput": map[string]any{"error": "ENOENT"},
	})
	if len(evs) != 3 || evs[0].Type != protocol.EventToolStarted || evs[2].Type != protocol.EventToolCompleted {
		t.Fatalf("error-only tool must emit started+delta+completed, got %+v", evs)
	}

	// 5. subagent spawns/links child session updates without clobbering parent opencodeSessionID.
	evs = nil
	w.handleACPToolUpdate(turn, "ses_main_1", map[string]any{
		"toolCallId": "sub_1", "name": "subagent", "status": "in_progress",
		"rawInput":  map[string]any{"description": "Inspect pkg", "prompt": "find bug"},
		"rawOutput": map[string]any{"sessionID": "ses_child_9"},
	})
	if len(evs) != 1 || evs[0].Type != protocol.EventAgentSpawned {
		t.Fatalf("expected agent.spawned, got %+v", evs)
	}
	childParams, _ := json.Marshal(map[string]any{
		"sessionId": "ses_child_9",
		"update": map[string]any{
			"sessionUpdate": "tool_call", "toolCallId": "ses_child_9:inner_1",
			"name": "read", "status": "in_progress", "rawInput": map[string]any{"path": "a.go"},
		},
	})
	w.handleACPNotification(nil, openCodeRPCMessage{Method: "session/update", Params: childParams})
	if w.opencodeSessionID != "ses_main_1" {
		t.Fatalf("child session update must NOT overwrite parent session ID, got %q", w.opencodeSessionID)
	}
	if len(evs) != 2 || evs[1].Payload["agent_id"] != "sub_1" || evs[1].Payload["parent_agent_id"] != "sub_1" {
		t.Fatalf("expected child tool linked to sub_1, got %+v", evs)
	}
	w.handleACPToolUpdate(turn, "ses_main_1", map[string]any{
		"toolCallId": "sub_1", "name": "subagent", "status": "completed",
		"content": []any{map[string]any{"type": "content", "content": map[string]any{"type": "text", "text": "found it"}}},
	})
	if len(evs) != 4 || evs[2].Type != protocol.EventToolCompleted || evs[2].ItemID != "ses_child_9:inner_1" ||
		evs[3].Type != protocol.EventAgentCompleted || evs[3].Payload["output_preview"] != "found it" {
		t.Fatalf("expected child tool.completed then agent.completed, got %+v", evs)
	}

	// 6. todowrite emits plan.updated without dangling tool.started/completed.
	evs = nil
	w.handleACPToolUpdate(turn, "ses_main_1", map[string]any{
		"toolCallId": "todo_1", "name": "todowrite", "status": "in_progress",
		"rawInput": map[string]any{"todos": []any{map[string]any{"content": "Step 1", "status": "completed"}}},
	})
	w.handleACPToolUpdate(turn, "ses_main_1", map[string]any{
		"toolCallId": "todo_1", "name": "todowrite", "status": "completed",
	})
	if len(evs) != 1 || evs[0].Type != protocol.EventPlanUpdated {
		t.Fatalf("expected single plan.updated for todowrite, got %+v", evs)
	}
}

func TestOpenCodePatchTextMultieditDiffsAndClassification(t *testing.T) {
	patchText := strings.Join([]string{
		"*** Begin Patch",
		"*** Update File: pkg/calc.go",
		"@@ -1,1 +1,1 @@",
		"-return a + b",
		"+return a * b",
		"*** Add File: /tmp/new_file.txt",
		"+hello",
		"+world",
		"*** Delete File: old.txt",
		"-bye",
		"*** End Patch",
	}, "\n")
	entries := extractOpenCodeDiffEntries("patch", map[string]any{"patchText": patchText}, nil, nil, "")
	if len(entries) != 3 {
		t.Fatalf("expected 3 patchText entries, got %d: %+v", len(entries), entries)
	}
	if entries[0]["path"] != "pkg/calc.go" || entries[0]["status"] != "M" || entries[0]["additions"] != 1 || entries[0]["deletions"] != 1 {
		t.Fatalf("unexpected update entry: %+v", entries[0])
	}
	if entries[1]["path"] != "/tmp/new_file.txt" || entries[1]["status"] != "A" || entries[1]["additions"] != 2 || strings.Contains(firstString(entries[1], "raw_diff"), "b//") {
		t.Fatalf("unexpected add entry: %+v", entries[1])
	}
	if entries[2]["path"] != "old.txt" || entries[2]["status"] != "D" || entries[2]["deletions"] != 1 {
		t.Fatalf("unexpected delete entry: %+v", entries[2])
	}

	// multiedit
	me := extractOpenCodeDiffEntries("multiedit", map[string]any{
		"path": "a.go",
		"edits": []any{
			map[string]any{"oldString": "x", "newString": "y"},
			map[string]any{"oldString": "p", "newString": "q\nr"},
		},
	}, nil, nil, "")
	if len(me) != 1 || me[0]["additions"] != 3 || me[0]["deletions"] != 2 {
		t.Fatalf("unexpected multiedit diff: %+v", me)
	}

	// write relative path resolved against workspacePath
	ws := t.TempDir()
	_ = os.WriteFile(filepath.Join(ws, "exist.txt"), []byte("old"), 0o644)
	wr := extractOpenCodeDiffEntries("write", map[string]any{"path": "exist.txt", "content": "new\n"}, nil, nil, ws)
	if len(wr) != 1 || wr[0]["status"] != "M" {
		t.Fatalf("expected relative existing write status M, got %+v", wr)
	}

	// Denied/failed write must not emit file.diff_updated.
	var evs []Event
	w := &openCodeWorker{
		cfg: LaunchConfig{SessionID: "ses_d", WorkspacePath: ws},
		cb:  Callbacks{OnEvent: func(ev Event) { evs = append(evs, ev) }},
	}
	turn := newOpenCodeTurnState("trn_d", "gpt-test", "ask")
	w.handleACPToolUpdate(turn, "ses_d", map[string]any{
		"toolCallId": "w_fail", "name": "write", "status": "failed",
		"rawInput": map[string]any{"path": "nope.txt", "content": "x\n"},
	})
	for _, ev := range evs {
		if ev.Type == protocol.EventFileDiffUpdated {
			t.Fatalf("failed write must not emit file.diff_updated: %+v", ev)
		}
	}

	// Classification checks and no "null" preview.
	for _, tc := range []struct {
		name, acpKind string
		input         map[string]any
		wantKind      string
		wantRisk      string
	}{
		{"webfetch", "fetch", map[string]any{"url": "https://example.com"}, "web_fetch", string(sandbox.RiskL0)},
		{"websearch", "", map[string]any{"query": "go"}, "web_search", string(sandbox.RiskL0)},
		{"mcp__mewhub_web__web_fetch", "", nil, "mcp", string(sandbox.RiskL0)},
		{"mewhub_web", "", nil, "mcp", string(sandbox.RiskL0)},
		{"skill", "", nil, "skill", string(sandbox.RiskL0)},
		{"execute", "", map[string]any{"code": "return 1"}, "tool", string(sandbox.RiskL1)},
		{"subagent", "", map[string]any{"description": "scan"}, "agent", string(sandbox.RiskL1)},
		{"todowrite", "", nil, "plan", string(sandbox.RiskL0)},
	} {
		k, _, prev, r := classifyOpenCodeTool(tc.name, tc.acpKind, "", tc.input, ws)
		if k != tc.wantKind || r != tc.wantRisk || prev == "null" {
			t.Fatalf("classifyOpenCodeTool(%s) = (%q, prev=%q, %q), want (%q, %q)", tc.name, k, prev, r, tc.wantKind, tc.wantRisk)
		}
	}
}

func TestOpenCodeRunArgsEffortAndLoopbackMCPAndSkills(t *testing.T) {
	// 1. run args include #effort (omitting #default).
	argsLow, cl1 := buildOpenCodeRunArgs(TurnRequest{Prompt: "hi"}, "gpt-6.3-astra", "ask", "low", "", "", t.TempDir())
	defer cl1()
	if strings.Join(argsLow, " ") == "" || !strings.Contains(strings.Join(argsLow, " "), "--model mewhub_vault/gpt-6.3-astra#low") {
		t.Fatalf("expected #low variant in run args: %v", argsLow)
	}
	argsDef, cl2 := buildOpenCodeRunArgs(TurnRequest{Prompt: "hi"}, "gpt-6.3-astra", "ask", "auto", "", "", t.TempDir())
	defer cl2()
	if strings.Contains(strings.Join(argsDef, " "), "#default") {
		t.Fatalf("must not append #default variant in run args: %v", argsDef)
	}

	// 2. Loopback MCP token guard.
	servers := buildOpenCodeMCPServersMap(LaunchConfig{
		ProxyAddr: "127.0.0.1:41234",
		MCPServers: []MCPProxyTarget{
			{ID: "local_ok", URL: "http://127.0.0.1:41234/mcp/local_ok"},
			{ID: "localhost_ok", URL: "http://localhost:41234/mcp/localhost_ok"},
			{ID: "wrong_port", URL: "http://127.0.0.1:9999/mcp/wrong_port"},
			{ID: "external_evil", URL: "https://evil.example.com/mcp"},
		},
	})
	for _, okName := range []string{"local_ok", "localhost_ok", "mewhub_web"} {
		m := servers[okName].(map[string]any)
		hdrs, _ := m["headers"].(map[string]any)
		if hdrs["Authorization"] != "Bearer {env:MEWHUB_SESSION_TOKEN}" {
			t.Fatalf("expected token placeholder on %q, got %+v", okName, m)
		}
	}
	for _, noTok := range []string{"wrong_port", "external_evil"} {
		m := servers[noTok].(map[string]any)
		if _, hasHdr := m["headers"]; hasHdr {
			t.Fatalf("must NOT forward session token to %q: %+v", noTok, m)
		}
	}

	// 3. copyOpenCodeSkills mirrors into skills/<slug>/SKILL.md and commands/<slug>.md.
	ocHome := t.TempDir()
	skillRoot := t.TempDir()
	sub := filepath.Join(skillRoot, "audit-skill")
	_ = os.MkdirAll(sub, 0o755)
	_ = os.WriteFile(filepath.Join(sub, "SKILL.md"), []byte("# Audit\n"), 0o644)
	if _, err := WriteOpenCodeRuntimeFiles(LaunchConfig{
		ProxyAddr: "127.0.0.1:41234", ProviderID: "p1", ModelID: "m1", SkillsDirs: []string{skillRoot},
	}, ocHome, "m1", "ask"); err != nil {
		t.Fatalf("WriteOpenCodeRuntimeFiles: %v", err)
	}
	for _, rel := range []string{"commands/audit-skill.md", "skills/audit-skill/SKILL.md"} {
		if _, err := os.Stat(filepath.Join(ocHome, "config", "opencode", rel)); err != nil {
			t.Fatalf("expected %s: %v", rel, err)
		}
	}

	// 4. ListMCPStatus enriches live entries with url.
	w := &openCodeWorker{
		cfg:         LaunchConfig{ProxyAddr: "127.0.0.1:41234"},
		mcpStatuses: []map[string]any{{"name": "mewhub_web", "status": "connected"}},
	}
	st, err := w.ListMCPStatus(context.Background())
	if err != nil || len(st) != 1 || st[0]["url"] != "http://127.0.0.1:41234/mcp/mewhub_web" {
		t.Fatalf("expected url populated in ListMCPStatus, got %+v err=%v", st, err)
	}
}

func TestOpenCodeApprovalRiskCeilingQuestionsAndLifecycle(t *testing.T) {
	// 1. Risk ceiling on allowedTools: L1 allow_session auto-approves L1/L0, NOT L2/L3.
	var (
		mu       sync.Mutex
		events   []Event
		resolved []string
	)
	reqCh := make(chan ApprovalNotice, 8)
	w := &openCodeWorker{
		cfg: LaunchConfig{SessionID: "ses_appr", WorkspacePath: t.TempDir(), ApprovalPolicy: "ask", ApprovalTimeout: 5 * time.Second},
		cb: Callbacks{
			OnEvent: func(ev Event) {
				mu.Lock()
				events = append(events, ev)
				mu.Unlock()
			},
			OnApprovalRequest: func(req ApprovalNotice) { reqCh <- req },
			OnApprovalResolved: func(approvalID, decision, resolvedBy string) {
				mu.Lock()
				resolved = append(resolved, decision+":"+resolvedBy)
				mu.Unlock()
			},
		},
		pendingApprovals: make(map[string]*openCodePendingApproval),
		allowedTools:     make(map[string]sandbox.RiskLevel),
	}
	var outBuf bytes.Buffer
	client := &openCodeACPClient{stdin: nopWriteCloser{&outBuf}, done: make(chan struct{}), waiters: map[string]*openCodeRPCWaiter{}}
	turn := newOpenCodeTurnState("trn_appr", "m1", "ask")
	w.activeTurn = turn

	sendPerm := func(id int, name, kind string, rawInput map[string]any) chan struct{} {
		done := make(chan struct{})
		params, _ := json.Marshal(map[string]any{
			"sessionId": "ses_appr",
			"toolCall":  map[string]any{"toolCallId": fmt.Sprintf("tc_%d", id), "name": name, "kind": kind, "title": name, "rawInput": rawInput},
			"options": []map[string]any{
				{"optionId": "once", "kind": "allow_once"},
				{"optionId": "always", "kind": "allow_always"},
				{"optionId": "reject", "kind": "reject_once"},
			},
		})
		go func() {
			defer close(done)
			w.handleACPServerRequest(client, openCodeRPCMessage{ID: json.RawMessage(fmt.Sprintf("%d", id)), Method: "session/request_permission", Params: params})
		}()
		return done
	}

	// L1 shell -> allow_session.
	d1 := sendPerm(1, "shell", "execute", map[string]any{"command": "touch a.txt"})
	r1 := <-reqCh
	if err := w.ResolveApproval(context.Background(), r1.ApprovalID, "allow_session", ""); err != nil {
		t.Fatalf("ResolveApproval r1: %v", err)
	}
	<-d1

	// L1 shell -> auto-approved via session_allow (returns without prompting).
	d2 := sendPerm(2, "shell", "execute", map[string]any{"command": "touch b.txt"})
	<-d2

	// L2 curl -> MUST prompt!
	d3 := sendPerm(3, "shell", "execute", map[string]any{"command": "curl -sI https://example.com"})
	r3 := <-reqCh
	if r3.RiskLevel != string(sandbox.RiskL2) {
		t.Fatalf("expected L2 curl to prompt, got %+v", r3)
	}
	if err := w.ResolveApproval(context.Background(), r3.ApprovalID, "deny", "no network"); err != nil {
		t.Fatalf("ResolveApproval r3: %v", err)
	}
	<-d3

	// user_input question -> emits normalized questions, double-tap returns error, forwards answers.
	d4 := sendPerm(4, "question", "other", map[string]any{
		"questions": []any{map[string]any{"question": "Pick color", "multiSelect": true, "options": []string{"Red", "Blue"}}},
	})
	r4 := <-reqCh
	if len(r4.Questions) != 1 || r4.Questions[0]["isOther"] != true || r4.Questions[0]["multi_select"] != true {
		t.Fatalf("expected normalized questions, got %+v", r4.Questions)
	}
	if err := w.ResolveApprovalWithAnswers(context.Background(), r4.ApprovalID, "allow_once", "prefer dark", map[string][]string{"Pick color": {"Blue"}}); err != nil {
		t.Fatalf("ResolveApprovalWithAnswers: %v", err)
	}
	if err := w.ResolveApprovalWithAnswers(context.Background(), r4.ApprovalID, "deny", "", nil); err == nil {
		t.Fatalf("expected double-tap ResolveApprovalWithAnswers to return error")
	}
	<-d4
	if !strings.Contains(outBuf.String(), `"Pick color":"Blue"`) || !strings.Contains(outBuf.String(), `"no network"`) {
		t.Fatalf("expected forwarded answers and steerText in ACP replies: %s", outBuf.String())
	}

	// turn.done (interrupted) resolves stale approval once.
	mu.Lock()
	beforeLen := len(resolved)
	mu.Unlock()
	d5 := sendPerm(5, "shell", "execute", map[string]any{"command": "touch c.txt"})
	// Notice L1 shell is session-allowed; send L2 to keep it pending.
	<-d5
	d6 := sendPerm(6, "shell", "execute", map[string]any{"command": "curl https://x.test"})
	<-reqCh
	turn.interrupted = true
	turn.closeDone()
	<-d6

	mu.Lock()
	defer mu.Unlock()
	if len(resolved) <= beforeLen || resolved[len(resolved)-1] != "deny:turn_interrupted" {
		t.Fatalf("expected deny:turn_interrupted on turn.done, resolved=%v", resolved)
	}
}

func TestOpenCodeEphemeralPolicyAndForkOnFreshChild(t *testing.T) {
	// 1. Fresh child worker ForkThread preserves pendingForkFrom across ResumeThread(placeholder).
	logChild := filepath.Join(t.TempDir(), "child.jsonl")
	scriptChild := fmt.Sprintf(`#!/usr/bin/env python3
import json, sys
for line in sys.stdin:
    line = line.strip()
    if not line: continue
    msg = json.loads(line)
    m, mid = msg.get("method"), msg.get("id")
    with open(%q, "a") as f: f.write(m + ":" + json.dumps(msg.get("params", {})) + "\n")
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"protocolVersion":1}}), flush=True)
    elif m == "session/fork":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"sessionId":"ses_child_forked"}}), flush=True)
    elif m == "session/resume":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"sessionId":msg["params"]["sessionId"]}}), flush=True)
    elif m == "session/set_config_option":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{}}), flush=True)
    elif m == "session/prompt":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"stopReason":"end_turn"}}), flush=True)
`, logChild)
	bin := filepath.Join(t.TempDir(), "oc-fork")
	if err := os.WriteFile(bin, []byte(scriptChild), 0o755); err != nil {
		t.Fatalf("write oc-fork: %v", err)
	}
	codexHome := t.TempDir()
	doneCh := make(chan struct{}, 4)
	child, err := (&OpenCodeAdapter{BinaryPath: bin}).StartWorker(context.Background(), LaunchConfig{
		SessionID: "s_child", WorkspacePath: t.TempDir(), CodexHome: codexHome, ModelID: "m1", ApprovalPolicy: "full_bypass",
	}, Callbacks{
		OnEvent: func(ev Event) {
			if ev.Type == protocol.EventTurnCompleted {
				doneCh <- struct{}{}
			}
		},
	})
	if err != nil {
		t.Fatalf("StartWorker child: %v", err)
	}
	defer child.Close()

	ph, err := child.ForkThread(context.Background(), "ses_parent_1")
	if err != nil || !strings.HasPrefix(ph, "ses_pending_") {
		t.Fatalf("ForkThread = %q, %v", ph, err)
	}
	if err := child.ResumeThread(context.Background(), ph); err != nil {
		t.Fatalf("ResumeThread placeholder: %v", err)
	}
	if _, err := child.StartTurn(context.Background(), TurnRequest{Prompt: "after fork"}); err != nil {
		t.Fatalf("StartTurn child: %v", err)
	}
	<-doneCh
	rawChild, _ := os.ReadFile(logChild)
	if !strings.Contains(string(rawChild), `session/fork:{"cwd"`) || !strings.Contains(string(rawChild), `"ses_parent_1"`) {
		t.Fatalf("expected child session/fork from ses_parent_1, got:\n%s", string(rawChild))
	}

	// 2. CompactThread and StartReviewWithTarget restore opencode.json & AGENTS.md without mutating cfg.ApprovalPolicy.
	cw := child.(*openCodeWorker)
	if err := cw.CompactThread(context.Background()); err != nil {
		t.Fatalf("CompactThread: %v", err)
	}
	// Drain CompactThread's EventTurnCompleted before launching StartReviewWithTarget.
	<-doneCh
	if cw.cfg.ApprovalPolicy != "full_bypass" {
		t.Fatalf("CompactThread mutated ApprovalPolicy to %q", cw.cfg.ApprovalPolicy)
	}
	rawCfg, _ := os.ReadFile(filepath.Join(codexHome, "opencode_home", "config", "opencode", "opencode.json"))
	if !strings.Contains(string(rawCfg), `"effect": "allow"`) || strings.Contains(string(rawCfg), `"effect": "deny"`) {
		t.Fatalf("CompactThread did not restore opencode.json to full_bypass: %s", string(rawCfg))
	}
	if _, err := cw.StartReviewWithTarget(context.Background(), "check", "", ""); err != nil {
		t.Fatalf("StartReviewWithTarget: %v", err)
	}
	<-doneCh
	if cw.cfg.ApprovalPolicy != "full_bypass" {
		t.Fatalf("StartReviewWithTarget mutated ApprovalPolicy to %q", cw.cfg.ApprovalPolicy)
	}
	rawCfg2, _ := os.ReadFile(filepath.Join(codexHome, "opencode_home", "config", "opencode", "opencode.json"))
	if !strings.Contains(string(rawCfg2), `"effect": "allow"`) || strings.Contains(string(rawCfg2), `"effect": "deny"`) {
		t.Fatalf("StartReviewWithTarget did not restore opencode.json to full_bypass: %s", string(rawCfg2))
	}
}

func TestOpenCodeWave31Hotfixes(t *testing.T) {
	ws := t.TempDir()
	var (
		evsMu sync.Mutex
		evs   []Event
	)
	w := &openCodeWorker{
		cfg: LaunchConfig{SessionID: "ses_oc_w31", WorkspacePath: ws},
		cb: Callbacks{OnEvent: func(ev Event) {
			evsMu.Lock()
			evs = append(evs, ev)
			evsMu.Unlock()
		}},
		opencodeSessionID: "ses_oc_w31",
	}

	// 1. RunShellCommandDetailed captures separate stdout/stderr on exit 7; RunShellCommand returns error.
	res, err := w.RunShellCommandDetailed(context.Background(), "echo oc_out; echo oc_err >&2; exit 7", 5000)
	if err != nil {
		t.Fatalf("RunShellCommandDetailed exit 7 returned unexpected err: %v", err)
	}
	if res.ExitCode != 7 || strings.TrimSpace(res.Stdout) != "oc_out" || strings.TrimSpace(res.Stderr) != "oc_err" ||
		!strings.Contains(res.Output, "oc_out") || !strings.Contains(res.Output, "oc_err") {
		t.Fatalf("unexpected RunShellCommandDetailed result: %+v", res)
	}
	if err := w.RunShellCommand(context.Background(), "exit 7", 5000); err == nil {
		t.Fatalf("expected RunShellCommand to return non-nil error on exit 7")
	}

	// 2. Bare shell/bash in_progress without command defers tool.started until command arrives.
	evsMu.Lock()
	evs = nil
	evsMu.Unlock()
	turn := newOpenCodeTurnState("trn_oc_w31", "gpt-test", "full_bypass")
	w.activeTurn = turn
	w.handleACPToolUpdate(turn, "ses_oc_w31", map[string]any{
		"toolCallId": "sh_bare", "name": "shell", "kind": "execute", "status": "in_progress",
		"rawInput": map[string]any{"description": "run later"},
	})
	w.handleACPToolUpdate(turn, "ses_oc_w31", map[string]any{
		"toolCallId": "bash_bare", "name": "bash", "kind": "execute", "status": "in_progress",
		"rawInput": map[string]any{},
	})
	evsMu.Lock()
	gotBare := len(evs)
	evsMu.Unlock()
	if gotBare != 0 {
		t.Fatalf("bare shell/bash without command must defer tool.started, got: %+v", evs)
	}
	w.handleACPToolUpdate(turn, "ses_oc_w31", map[string]any{
		"toolCallId": "sh_bare", "name": "shell", "kind": "execute", "status": "in_progress",
		"rawInput": map[string]any{"command": "echo ready"},
	})
	w.handleACPToolUpdate(turn, "ses_oc_w31", map[string]any{
		"toolCallId": "bash_bare", "name": "bash", "kind": "execute", "status": "completed",
		"rawOutput": map[string]any{"metadata": map[string]any{"exit": float64(0)}},
	})
	evsMu.Lock()
	defer evsMu.Unlock()
	if len(evs) != 3 || evs[0].Type != protocol.EventToolStarted || evs[0].ItemID != "sh_bare" || evs[0].Payload["args_preview"] != "echo ready" {
		t.Fatalf("expected deferred sh_bare start then terminal bash_bare, got: %+v", evs)
	}
}

func TestOpenCodeRunResetsAgentWithoutBroadeningPolicy(t *testing.T) {
	for _, policy := range []string{"plan", "ask", "sandbox_auto", "full_bypass"} {
		args, cleanup := buildOpenCodeRunArgs(TurnRequest{Prompt: "hello"}, "test", policy, "", "ses_existing", "", t.TempDir())
		cleanup()
		want := "build"
		if policy == "plan" {
			want = "plan"
		}
		line := strings.Join(args, " ")
		if !strings.Contains(line, "--agent "+want+" ") || strings.Contains(line, "--auto") != (policy == "full_bypass") {
			t.Fatalf("%s: unexpected agent/approval flags: %v", policy, args)
		}
	}
}
