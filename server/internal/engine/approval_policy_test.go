package engine

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/mizaawa/mewhub/server/internal/protocol"
	"github.com/mizaawa/mewhub/server/internal/sandbox"
)

func TestSandboxApprovalPolicyAliasesAndNormalize(t *testing.T) {
	for _, alias := range []string{"full_bypass", "fullbypass", "full-bypass", "danger-full-access", "danger_full_access", "never", "yolo", "full_access"} {
		if !sandbox.IsFullBypassPolicy(alias) {
			t.Fatalf("IsFullBypassPolicy(%q) = false, want true", alias)
		}
		if got := NormalizeApprovalPolicy(alias); got != "full_bypass" {
			t.Fatalf("NormalizeApprovalPolicy(%q) = %q, want full_bypass", alias, got)
		}
		if !sandbox.ShouldAutoApprove(alias, sandbox.RiskL3) {
			t.Fatalf("ShouldAutoApprove(%q, L3) = false, want true", alias)
		}
	}
	for _, alias := range []string{"sandbox_auto", "sandboxauto", "auto"} {
		if got := NormalizeApprovalPolicy(alias); got != "sandbox_auto" {
			t.Fatalf("NormalizeApprovalPolicy(%q) = %q, want sandbox_auto", alias, got)
		}
		if !sandbox.ShouldAutoApprove(alias, sandbox.RiskL1) || sandbox.ShouldAutoApprove(alias, sandbox.RiskL2) || sandbox.ShouldAutoApprove(alias, sandbox.RiskL3) {
			t.Fatalf("unexpected ShouldAutoApprove levels for %q", alias)
		}
	}
	if NormalizeApprovalPolicy("plan") != "plan" {
		t.Fatalf("expected plan")
	}
	for _, askAlias := range []string{"", "ask", "on-request", "granular", "unknown_value"} {
		if got := NormalizeApprovalPolicy(askAlias); got != "ask" {
			t.Fatalf("NormalizeApprovalPolicy(%q) = %q, want ask", askAlias, got)
		}
	}

	// Managed docs update on policy switches while preserving user-authored files.
	if got := NormalizeCodexSandboxMode("ask", ""); got != "read-only" {
		t.Fatalf("NormalizeCodexSandboxMode(ask) = %q, want read-only", got)
	}
	if got := NormalizeCodexSandboxMode("sandbox_auto", ""); got != "workspace-write" {
		t.Fatalf("NormalizeCodexSandboxMode(sandbox_auto) = %q, want workspace-write", got)
	}
	dir := t.TempDir()
	cfgPath, err := WriteCodexConfigTOML(LaunchConfig{CodexHome: dir, ApprovalPolicy: "ask"})
	if err != nil {
		t.Fatalf("WriteCodexConfigTOML(ask): %v", err)
	}
	tomlBytes, _ := os.ReadFile(cfgPath)
	if !strings.Contains(string(tomlBytes), `approvals_reviewer = "user"`) || !strings.Contains(string(tomlBytes), `sandbox_mode = "read-only"`) {
		t.Fatalf("expected approvals_reviewer=user and sandbox_mode=read-only in config.toml:\n%s", string(tomlBytes))
	}
	agentsPath := filepath.Join(dir, "AGENTS.md")
	askDoc, _ := os.ReadFile(agentsPath)
	if !strings.Contains(string(askDoc), "Granular Approval") || !strings.Contains(string(askDoc), "apply_patch") || !strings.Contains(string(askDoc), "request_user_input") {
		t.Fatalf("expected updated ask policy section in AGENTS.md:\n%s", string(askDoc))
	}
	if _, err := WriteCodexConfigTOML(LaunchConfig{CodexHome: dir, ApprovalPolicy: "plan"}); err != nil {
		t.Fatalf("WriteCodexConfigTOML(plan): %v", err)
	}
	planDoc, _ := os.ReadFile(agentsPath)
	if !strings.Contains(string(planDoc), "Plan Mode") || !strings.Contains(string(planDoc), "pre-authorized by MewHub") || !strings.Contains(string(planDoc), "request_user_input") {
		t.Fatalf("expected updated plan policy section in AGENTS.md:\n%s", string(planDoc))
	}
	if _, err := WriteCodexConfigTOML(LaunchConfig{CodexHome: dir, ApprovalPolicy: "full_bypass"}); err != nil {
		t.Fatalf("WriteCodexConfigTOML(full_bypass): %v", err)
	}
	bypassDoc, _ := os.ReadFile(agentsPath)
	if !strings.Contains(string(bypassDoc), "Full Bypass") {
		t.Fatalf("expected full_bypass policy section after switch:\n%s", string(bypassDoc))
	}
	// User-authored file preserved.
	custom := "# My Custom AGENTS\n"
	_ = os.WriteFile(agentsPath, []byte(custom), 0o600)
	if _, err := WriteCodexConfigTOML(LaunchConfig{CodexHome: dir, ApprovalPolicy: "plan"}); err != nil {
		t.Fatalf("WriteCodexConfigTOML(plan): %v", err)
	}
	kept, _ := os.ReadFile(agentsPath)
	if string(kept) != custom {
		t.Fatalf("user-authored AGENTS.md overwritten: %q", string(kept))
	}
}

func TestCodexBuildServerRequestResponseLegacyDecisions(t *testing.T) {
	for _, method := range []string{"execCommandApproval", "applyPatchApproval"} {
		if got := buildServerRequestResponse(method, nil, "allow_once", nil)["decision"]; got != "approved" {
			t.Fatalf("%s allow_once = %v, want approved", method, got)
		}
		if got := buildServerRequestResponse(method, nil, "allow_session", nil)["decision"]; got != "approved_for_session" {
			t.Fatalf("%s allow_session = %v, want approved_for_session", method, got)
		}
		if got := buildServerRequestResponse(method, nil, "deny", nil)["decision"]; got != "denied" {
			t.Fatalf("%s deny = %v, want denied", method, got)
		}
		if got := buildServerRequestResponse(method, nil, "cancel", nil)["decision"]; got != "abort" {
			t.Fatalf("%s cancel = %v, want abort", method, got)
		}
	}
}

func TestCodexAppServerPolicyResumeAndElicitation(t *testing.T) {
	tmp := t.TempDir()
	fakeBin := filepath.Join(tmp, "fake-codex")
	logPath := filepath.Join(tmp, "codex.log")
	script := `#!/usr/bin/env python3
import json, sys, os
log_path = os.environ["FAKE_CODEX_LOG"]
def log(obj):
    with open(log_path, "a") as f:
        f.write(json.dumps(obj) + "\n")
first_resume = True
for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    msg = json.loads(raw)
    log(msg)
    m = msg.get("method")
    rid = msg.get("id")
    params = msg.get("params") or {}
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"serverInfo":{"name":"fake"}}}), flush=True)
    elif m == "thread/start":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"thread":{"id":"thr_p0"}}}), flush=True)
    elif m == "thread/resume":
        if first_resume and "approvalPolicy" in params:
            first_resume = False
            print(json.dumps({"jsonrpc":"2.0","id":rid,"error":{"code":-32602,"message":"unknown field"}}), flush=True)
            continue
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"thread":{"id":params.get("threadId")}}}), flush=True)
    elif m == "turn/start":
        tid = "t_p0"
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"turn":{"id":tid}}}), flush=True)
        txt = params["input"][0]["text"]
        if txt == "trigger_plan":
            print(json.dumps({"jsonrpc":"2.0","id":101,"method":"execCommandApproval","params":{"command":"git status","cwd":"` + tmp + `"}}), flush=True)
            print(json.dumps({"jsonrpc":"2.0","id":102,"method":"execCommandApproval","params":{"command":"touch x","cwd":"` + tmp + `"}}), flush=True)
        elif txt == "trigger_bypass":
            print(json.dumps({"jsonrpc":"2.0","id":103,"method":"execCommandApproval","params":{"command":"rm -rf /tmp/nonexistent","cwd":"` + tmp + `"}}), flush=True)
            print(json.dumps({"jsonrpc":"2.0","id":104,"method":"mcpServer/elicitation/request","params":{"serverName":"s1","message":"confirm"}}), flush=True)
            print(json.dumps({"jsonrpc":"2.0","id":105,"method":"mcpServer/elicitation/request","params":{"serverName":"mewhub_web","message":"Allow the mewhub_web MCP server to run tool \"web_fetch\"?","requestedSchema":{"type":"object","properties":{}}}}), flush=True)
            print(json.dumps({"jsonrpc":"2.0","id":106,"method":"mcpServer/elicitation/request","params":{"serverName":"s1","message":"empty","requestedSchema":{"type":"object"}}}), flush=True)
            print(json.dumps({"jsonrpc":"2.0","id":107,"method":"mcpServer/elicitation/request","params":{"serverName":"s1","message":"fill","requestedSchema":{"type":"object","properties":{"token":{"type":"string"}}}}}), flush=True)
            print(json.dumps({"jsonrpc":"2.0","id":108,"method":"mcpServer/elicitation/request","params":{"serverName":"s1","message":"authorize","mode":"url","url":"https://example.com/oauth"}}), flush=True)
            print(json.dumps({"jsonrpc":"2.0","id":109,"method":"item/tool/requestUserInput","params":{"questions":[{"id":"q1","question":"Pick one"}]}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","method":"turn/completed","params":{"turn":{"id":tid,"status":"completed"}}}), flush=True)
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake codex: %v", err)
	}
	t.Setenv("FAKE_CODEX_LOG", logPath)

	var mu sync.Mutex
	var events []Event
	var approvals []ApprovalNotice
	adapter := &CodexAppServerAdapter{DefaultBinaryPath: fakeBin}
	w, err := adapter.StartWorker(context.Background(), LaunchConfig{
		SessionID:      "ses_cx",
		WorkspacePath:  tmp,
		CodexHome:      filepath.Join(tmp, "codex_home"),
		ApprovalPolicy: "plan",
	}, Callbacks{
		OnEvent: func(ev Event) {
			mu.Lock()
			events = append(events, ev)
			mu.Unlock()
		},
		OnApprovalRequest: func(req ApprovalNotice) {
			mu.Lock()
			approvals = append(approvals, req)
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
	// ResumeThread sends approvalPolicy/sandbox and falls back on -32602.
	if err := w.ResumeThread(context.Background(), "thr_p0"); err != nil {
		t.Fatalf("ResumeThread fallback: %v", err)
	}
	if _, err := w.StartTurn(context.Background(), TurnRequest{Prompt: "trigger_plan"}); err != nil {
		t.Fatalf("StartTurn(plan): %v", err)
	}
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		n := len(events)
		mu.Unlock()
		if n >= 3 {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}

	// Switch live via SetApprovalPolicy -> rewrites config.toml + AGENTS.md.
	w.(ApprovalPolicyWorker).SetApprovalPolicy("full_bypass")
	agentsBytes, _ := os.ReadFile(filepath.Join(tmp, "codex_home", "AGENTS.md"))
	if !strings.Contains(string(agentsBytes), "Full Bypass") {
		t.Fatalf("expected AGENTS.md updated on SetApprovalPolicy:\n%s", string(agentsBytes))
	}
	if _, err := w.StartTurn(context.Background(), TurnRequest{Prompt: "trigger_bypass"}); err != nil {
		t.Fatalf("StartTurn(bypass): %v", err)
	}
	deadline = time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		hasAppr := len(approvals) >= 3
		var autoCount int
		for _, e := range events {
			if e.Type == protocol.EventApprovalResolved && e.Payload["resolved_by"] == "policy_auto" {
				autoCount++
			}
		}
		mu.Unlock()
		rawLogCheck, _ := os.ReadFile(logPath)
		// Approval events can arrive before the fake CLI flushes all RPC replies.
		if hasAppr && autoCount >= 4 && strings.Contains(string(rawLogCheck), `"approved_for_session"`) &&
			strings.Count(string(rawLogCheck), `"action": "accept"`) >= 3 {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	mu.Lock()
	defer mu.Unlock()
	if len(approvals) != 3 {
		t.Fatalf("expected ONLY 3 interactive prompts (props elicitation, url elicitation, requestUserInput), got %d: %+v", len(approvals), approvals)
	}
	gotRPCIDs := map[string]string{}
	for _, a := range approvals {
		gotRPCIDs[strings.TrimSpace(a.RPCID)] = a.Method
	}
	if gotRPCIDs["107"] != "mcpServer/elicitation/request" ||
		gotRPCIDs["108"] != "mcpServer/elicitation/request" ||
		gotRPCIDs["109"] != "item/tool/requestUserInput" {
		t.Fatalf("unexpected interactive approval RPC IDs/methods: %+v", gotRPCIDs)
	}
	// Zero EventApprovalRequested emitted for auto-approved requests (only 107, 108, 109).
	var reqEvents, policyAutoEvents int
	for _, e := range events {
		if e.Type == protocol.EventApprovalRequested {
			reqEvents++
		}
		if e.Type == protocol.EventApprovalResolved && e.Payload["resolved_by"] == "policy_auto" {
			policyAutoEvents++
		}
	}
	if reqEvents != 3 {
		t.Fatalf("expected exactly 3 EventApprovalRequested (for 107/108/109), got %d; events=%+v", reqEvents, events)
	}
	if policyAutoEvents < 4 {
		t.Fatalf("expected at least 4 policy_auto EventApprovalResolved (103/104/105/106 + plan read-only), got %d", policyAutoEvents)
	}
	rawLog, _ := os.ReadFile(logPath)
	logStr := string(rawLog)
	if !strings.Contains(logStr, `"approvalsReviewer": "user"`) {
		t.Fatalf("expected approvalsReviewer=user in rpc log:\n%s", logStr)
	}
	if !strings.Contains(logStr, `"decision": "approved_for_session"`) {
		t.Fatalf("expected approved_for_session for full_bypass legacy request:\n%s", logStr)
	}
	if !strings.Contains(logStr, `"decision": "denied"`) {
		t.Fatalf("expected denied for plan-mode mutating command:\n%s", logStr)
	}
	responsesByID := map[float64]map[string]any{}
	for _, line := range strings.Split(strings.TrimSpace(logStr), "\n") {
		var m map[string]any
		if err := json.Unmarshal([]byte(line), &m); err != nil {
			continue
		}
		if idVal, ok := m["id"].(float64); ok {
			if res, ok := m["result"].(map[string]any); ok {
				responsesByID[idVal] = res
			}
		}
	}
	for _, id := range []float64{105, 106} {
		res, ok := responsesByID[id]
		if !ok {
			t.Fatalf("expected auto-accept RPC response for id %.0f; got %+v", id, responsesByID)
		}
		if res["action"] != "accept" {
			t.Fatalf("id %.0f action = %v, want accept", id, res["action"])
		}
		content, ok := res["content"].(map[string]any)
		if !ok || len(content) != 0 {
			t.Fatalf("id %.0f content = %#v, want empty object map{}", id, res["content"])
		}
	}
	if res, ok := responsesByID[104]; !ok || res["action"] != "accept" {
		t.Fatalf("expected id 104 auto-accepted, got %+v", res)
	}
	for _, interactiveID := range []float64{107, 108, 109} {
		if res, replied := responsesByID[interactiveID]; replied {
			t.Fatalf("interactive id %.0f MUST NOT auto-reply under full_bypass, got %+v", interactiveID, res)
		}
	}
}

func TestCodexAskExplicitReadOnlyAndSwitchToSandboxAuto(t *testing.T) {
	tmp := t.TempDir()
	fakeBin := filepath.Join(tmp, "fake-codex-sb")
	logPath := filepath.Join(tmp, "sb.log")
	script := `#!/usr/bin/env python3
import json, sys, os
log_path = os.environ["FAKE_CODEX_SB_LOG"]
for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    msg = json.loads(raw)
    with open(log_path, "a") as f:
        f.write(json.dumps(msg) + "\n")
    m = msg.get("method")
    rid = msg.get("id")
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"serverInfo":{"name":"fake"}}}), flush=True)
    elif m == "thread/start":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"thread":{"id":"thr_sb"}}}), flush=True)
    elif m == "turn/start":
        tid = "t_sb"
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"turn":{"id":tid}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","method":"turn/completed","params":{"turn":{"id":tid,"status":"completed"}}}), flush=True)
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake codex: %v", err)
	}
	t.Setenv("FAKE_CODEX_SB_LOG", logPath)

	codexHome := filepath.Join(tmp, "codex_home")
	w, err := (&CodexAppServerAdapter{DefaultBinaryPath: fakeBin}).StartWorker(context.Background(), LaunchConfig{
		SessionID:      "ses_sb",
		WorkspacePath:  tmp,
		CodexHome:      codexHome,
		ApprovalPolicy: "ask",
		SandboxMode:    "read-only", // matches httpapi/server.go:1478,1608
	}, Callbacks{})
	if err != nil {
		t.Fatalf("StartWorker: %v", err)
	}
	defer w.Close()

	if _, err := w.StartThread(context.Background()); err != nil {
		t.Fatalf("StartThread: %v", err)
	}
	if _, err := w.StartTurn(context.Background(), TurnRequest{Prompt: "ask turn"}); err != nil {
		t.Fatalf("StartTurn(ask): %v", err)
	}
	w.(ApprovalPolicyWorker).SetApprovalPolicy("sandbox_auto")
	tomlRaw, _ := os.ReadFile(filepath.Join(codexHome, "config.toml"))
	if !strings.Contains(string(tomlRaw), `sandbox_mode = "workspace-write"`) {
		t.Fatalf("expected config.toml sandbox_mode=workspace-write after SetApprovalPolicy(sandbox_auto):\n%s", string(tomlRaw))
	}
	if _, err := w.StartTurn(context.Background(), TurnRequest{Prompt: "auto turn"}); err != nil {
		t.Fatalf("StartTurn(sandbox_auto): %v", err)
	}

	rawLog, _ := os.ReadFile(logPath)
	lines := strings.Split(strings.TrimSpace(string(rawLog)), "\n")
	var turnSandboxes []string
	for _, line := range lines {
		if strings.Contains(line, `"method": "turn/start"`) {
			if strings.Contains(line, `"type": "readOnly"`) {
				turnSandboxes = append(turnSandboxes, "readOnly")
			} else if strings.Contains(line, `"type": "workspaceWrite"`) {
				turnSandboxes = append(turnSandboxes, "workspaceWrite")
			} else {
				turnSandboxes = append(turnSandboxes, "other:"+line)
			}
		}
	}
	if len(turnSandboxes) != 2 || turnSandboxes[0] != "readOnly" || turnSandboxes[1] != "workspaceWrite" {
		t.Fatalf("turn sandboxPolicies = %v, want [readOnly workspaceWrite]; log:\n%s", turnSandboxes, string(rawLog))
	}
}

func TestCodexExecSetApprovalPolicyAndPlanArgs(t *testing.T) {
	tmp := t.TempDir()
	argsPath := filepath.Join(tmp, "args.txt")
	fakeBin := filepath.Join(tmp, "fake-codex-exec")
	script := "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"" + argsPath + "\"\necho '{\"type\":\"turn.completed\"}'\n"
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake exec: %v", err)
	}
	w, err := (&CodexExecAdapter{DefaultBinaryPath: fakeBin}).StartWorker(context.Background(), LaunchConfig{
		SessionID:      "ses_exec",
		WorkspacePath:  tmp,
		CodexHome:      filepath.Join(tmp, "ch"),
		ApprovalPolicy: "ask",
	}, Callbacks{})
	if err != nil {
		t.Fatalf("StartWorker: %v", err)
	}
	w.(ApprovalPolicyWorker).SetApprovalPolicy("plan")
	if _, err := w.StartTurn(context.Background(), TurnRequest{Prompt: "inspect"}); err != nil {
		t.Fatalf("StartTurn: %v", err)
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if raw, err := os.ReadFile(argsPath); err == nil && len(raw) > 0 {
			got := string(raw)
			if !strings.Contains(got, "--ask-for-approval\nnever\n--sandbox\nread-only") {
				t.Fatalf("expected read-only plan flags, got:\n%s", got)
			}
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for codex-exec args")
}

func TestClaudeCodePolicyMatrixSettingsFallbackAndLiveSwitch(t *testing.T) {
	tmp := t.TempDir()
	if err := writeClaudeSettingsJSON(tmp, "full_bypass"); err != nil {
		t.Fatalf("writeClaudeSettingsJSON(full_bypass): %v", err)
	}
	raw, _ := os.ReadFile(filepath.Join(tmp, "settings.json"))
	if !strings.Contains(string(raw), `"defaultMode": "bypassPermissions"`) || !strings.Contains(string(raw), `"Bash(*)"`) || !strings.Contains(string(raw), `"Skill"`) {
		t.Fatalf("unexpected full_bypass settings.json:\n%s", string(raw))
	}
	if err := writeClaudeSettingsJSON(tmp, "plan"); err != nil {
		t.Fatalf("writeClaudeSettingsJSON(plan): %v", err)
	}
	raw, _ = os.ReadFile(filepath.Join(tmp, "settings.json"))
	if !strings.Contains(string(raw), `"defaultMode": "plan"`) || !strings.Contains(string(raw), `"deny"`) {
		t.Fatalf("unexpected plan settings.json:\n%s", string(raw))
	}

	args := buildClaudeTurnArgs(claudeTurnArgOptions{
		permMode:          "acceptEdits",
		useInteractiveAsk: true,
		useStdinJSON:      true,
	})
	joined := strings.Join(args, " ")
	if !strings.Contains(joined, "--permission-prompt-tool stdio --permission-mode acceptEdits") {
		t.Fatalf("expected interactive acceptEdits args, got %q", joined)
	}

	// Fake claude testing root-VPS bypassPermissions rejection fallback -> interactive acceptEdits with full_bypass auto-approval.
	fakeClaude := filepath.Join(tmp, "fake-claude")
	script := `#!/usr/bin/env python3
import json, sys
args = sys.argv[1:]
if "--dangerously-skip-permissions" in args:
    sys.stderr.write("Error: --dangerously-skip-permissions cannot be used with root/sudo privileges\n")
    sys.stderr.flush()
    sys.exit(1)
# Read user prompt from stdin in interactive mode.
first = sys.stdin.readline()
if not first:
    sys.exit(2)
print(json.dumps({"type":"system","subtype":"init","session_id":"cs_fb_1"}), flush=True)
# Send an L3 bash control request; full_bypass policy must auto-allow it.
print(json.dumps({"type":"control_request","request_id":"req_l3","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"rm -rf /tmp/fake"}}}), flush=True)
resp = json.loads(sys.stdin.readline())
allow = (resp.get("response") or {}).get("response", {}).get("behavior") == "allow"
print(json.dumps({"type":"result","subtype":"success" if allow else "error","result":"OK" if allow else "DENIED"}), flush=True)
`
	if err := os.WriteFile(fakeClaude, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake claude: %v", err)
	}

	var mu sync.Mutex
	var evs []Event
	var asked int
	w, err := (&ClaudeCodeAdapter{BinaryPath: fakeClaude}).StartWorker(context.Background(), LaunchConfig{
		SessionID:      "ses_cl_fb",
		WorkspacePath:  tmp,
		CodexHome:      filepath.Join(tmp, "ch"),
		ApprovalPolicy: "full_bypass",
	}, Callbacks{
		OnEvent: func(ev Event) {
			mu.Lock()
			evs = append(evs, ev)
			mu.Unlock()
		},
		OnApprovalRequest: func(req ApprovalNotice) {
			mu.Lock()
			asked++
			mu.Unlock()
		},
	})
	if err != nil {
		t.Fatalf("StartWorker: %v", err)
	}
	defer w.Close()
	if _, err := w.StartTurn(context.Background(), TurnRequest{Prompt: "run"}); err != nil {
		t.Fatalf("StartTurn: %v", err)
	}
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		done := false
		for _, e := range evs {
			if e.Type == protocol.EventTurnCompleted || e.Type == protocol.EventTurnFailed {
				done = true
			}
		}
		mu.Unlock()
		if done {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	mu.Lock()
	defer mu.Unlock()
	if asked != 0 {
		t.Fatalf("expected 0 approval prompts under full_bypass root fallback, got %d", asked)
	}
	var sawFallback, sawAuto, sawDone bool
	for _, e := range evs {
		if e.Type == protocol.EventSystemNotice && e.Payload["code"] == "claude_bypass_fallback" {
			sawFallback = true
		}
		if e.Type == protocol.EventApprovalResolved && e.Payload["decision"] == "allow_session" && e.Payload["resolved_by"] == "policy_auto" {
			sawAuto = true
		}
		if e.Type == protocol.EventTurnCompleted {
			sawDone = true
		}
	}
	if !sawFallback || !sawAuto || !sawDone {
		t.Fatalf("missing expected events: fallback=%v auto=%v done=%v events=%+v", sawFallback, sawAuto, sawDone, evs)
	}

	// Verify live SetApprovalPolicy updates CLAUDE.md and settings.json.
	w.(ApprovalPolicyWorker).SetApprovalPolicy("plan")
	mdBytes, _ := os.ReadFile(filepath.Join(tmp, "ch", "claude_home", "CLAUDE.md"))
	if !strings.Contains(string(mdBytes), "Plan Mode") {
		t.Fatalf("expected CLAUDE.md updated to Plan Mode:\n%s", string(mdBytes))
	}
}

func TestOpenCodePolicyMatrixClassifyAndAllowSession(t *testing.T) {
	tmp := t.TempDir()
	// Permissions matrix.
	bypassPerms := BuildOpenCodePermissions("full_bypass")
	if len(bypassPerms) < 8 || bypassPerms[0]["action"] != "*" || bypassPerms[0]["effect"] != "allow" {
		t.Fatalf("unexpected full_bypass permissions: %+v", bypassPerms)
	}
	planPerms := BuildOpenCodePermissions("plan")
	if len(planPerms) < 4 || planPerms[0]["effect"] != "deny" {
		t.Fatalf("unexpected plan permissions: %+v", planPerms)
	}

	// Classification matrix.
	if _, _, _, r := classifyOpenCodeTool("shell", "execute", "", map[string]any{"command": "git status"}, tmp); r != string(sandbox.RiskL0) {
		t.Fatalf("git status risk = %s, want L0", r)
	}
	if _, _, _, r := classifyOpenCodeTool("shell", "execute", "", map[string]any{"command": "rm -rf /"}, tmp); r != string(sandbox.RiskL3) {
		t.Fatalf("rm -rf / risk = %s, want L3", r)
	}
	if _, _, _, r := classifyOpenCodeTool("mcp_github_push", "", "", nil, tmp); r != string(sandbox.RiskL2) {
		t.Fatalf("mcp tool risk = %s, want L2", r)
	}
	if _, _, _, r := classifyOpenCodeTool("external_directory", "", "", nil, tmp); r != string(sandbox.RiskL2) {
		t.Fatalf("external_directory risk = %s, want L2", r)
	}
	if k, _, _, _ := classifyOpenCodeTool("question", "", "", nil, tmp); k != "user_input" {
		t.Fatalf("question kind = %s, want user_input", k)
	}

	// Fake opencode acp testing allow_session, L3 not persisted, and plan/full_bypass.
	fakeOC := filepath.Join(tmp, "fake-opencode")
	script := `#!/usr/bin/env python3
import json, sys
def send(obj):
    print(json.dumps(obj), flush=True)
for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    msg = json.loads(raw)
    m = msg.get("method")
    rid = msg.get("id")
    if m == "initialize":
        send({"jsonrpc":"2.0","id":rid,"result":{"protocolVersion":1}})
    elif m == "session/new":
        send({"jsonrpc":"2.0","id":rid,"result":{"sessionId":"oc_p0"}})
    elif m == "session/set_config_option":
        send({"jsonrpc":"2.0","id":rid,"result":{}})
    elif m == "session/prompt":
        opts = [
            {"optionId":"once_id","kind":"allow_once","name":"Allow once"},
            {"optionId":"always_id","kind":"allow_always","name":"Allow always"},
            {"optionId":"deny_id","kind":"reject_once","name":"Deny"},
        ]
        send({"jsonrpc":"2.0","id":11,"method":"session/request_permission","params":{"sessionId":"oc_p0","toolCall":{"toolCallId":"c1","name":"shell","kind":"execute","rawInput":{"command":"curl https://example.com"}},"options":opts}})
        r1 = json.loads(sys.stdin.readline())
        send({"jsonrpc":"2.0","id":12,"method":"session/request_permission","params":{"sessionId":"oc_p0","toolCall":{"toolCallId":"c2","name":"shell","kind":"execute","rawInput":{"command":"rm -rf /"}},"options":opts}})
        r2 = json.loads(sys.stdin.readline())
        send({"jsonrpc":"2.0","id":13,"method":"session/request_permission","params":{"sessionId":"oc_p0","toolCall":{"toolCallId":"c3","name":"shell","kind":"execute","rawInput":{"command":"rm -rf /"}},"options":opts}})
        r3 = json.loads(sys.stdin.readline())
        send({"jsonrpc":"2.0","id":rid,"result":{"stopReason":"end_turn","r1":r1,"r2":r2,"r3":r3}})
`
	if err := os.WriteFile(fakeOC, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake opencode: %v", err)
	}

	var mu sync.Mutex
	var asked []ApprovalNotice
	var evs []Event
	var w Worker
	var err error
	w, err = (&OpenCodeAdapter{BinaryPath: fakeOC}).StartWorker(context.Background(), LaunchConfig{
		SessionID:       "ses_oc_p0",
		WorkspacePath:   tmp,
		CodexHome:       filepath.Join(tmp, "ch"),
		ProxyAddr:       "127.0.0.1:41999",
		ProviderID:      "p1",
		ModelID:         "gpt-5.3-codex",
		SessionToken:    "mht_v1_tok",
		ApprovalPolicy:  "ask",
		ApprovalTimeout: 5 * time.Second,
	}, Callbacks{
		OnEvent: func(ev Event) {
			mu.Lock()
			evs = append(evs, ev)
			mu.Unlock()
		},
		OnApprovalRequest: func(req ApprovalNotice) {
			mu.Lock()
			asked = append(asked, req)
			mu.Unlock()
			dec := "allow_session"
			if strings.Contains(req.Command, "rm -rf") {
				dec = "allow_rule"
			}
			go func(id, d string) {
				_ = w.ResolveApproval(context.Background(), id, d, "")
			}(req.ApprovalID, dec)
		},
	})
	if err != nil {
		t.Fatalf("StartWorker: %v", err)
	}
	defer w.Close()

	if _, err := w.StartTurn(context.Background(), TurnRequest{Prompt: "test_allow_session"}); err != nil {
		t.Fatalf("StartTurn: %v", err)
	}
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		n := len(asked)
		mu.Unlock()
		if n >= 3 {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	mu.Lock()
	if len(asked) != 3 {
		evCopy := append([]Event(nil), evs...)
		askedCopy := append([]ApprovalNotice(nil), asked...)
		mu.Unlock()
		t.Fatalf("expected 3 prompts (L2 curl + L3 rm twice because L3 never persisted), got %d: %+v; events=%+v", len(askedCopy), askedCopy, evCopy)
	}
	mu.Unlock()

	// SetApprovalPolicy rewrites opencode.json + managed AGENTS.md and sets reloadPending.
	w.(ApprovalPolicyWorker).SetApprovalPolicy("full_bypass")
	agentsBytes, _ := os.ReadFile(filepath.Join(tmp, "ch", "opencode_home", "config", "opencode", "AGENTS.md"))
	if !strings.Contains(string(agentsBytes), "Full Bypass") {
		t.Fatalf("expected opencode AGENTS.md updated to Full Bypass:\n%s", string(agentsBytes))
	}
	cfgBytes, _ := os.ReadFile(filepath.Join(tmp, "ch", "opencode_home", "config", "opencode", "opencode.json"))
	if !strings.Contains(string(cfgBytes), `"doom_loop"`) || !strings.Contains(string(cfgBytes), `"external_directory"`) {
		t.Fatalf("expected expanded permissions in opencode.json:\n%s", string(cfgBytes))
	}
}
