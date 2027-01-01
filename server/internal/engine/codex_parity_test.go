package engine

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/mizaawa/mewhub/server/internal/protocol"
)

func TestCodex0180ProtocolParityRPCs(t *testing.T) {
	codexHome := t.TempDir()
	skillDir := filepath.Join(codexHome, "skills", "security-audit")
	if err := os.MkdirAll(skillDir, 0o755); err != nil {
		t.Fatalf("mkdir skill: %v", err)
	}
	skillPath := filepath.Join(skillDir, "SKILL.md")
	if err := os.WriteFile(skillPath, []byte("# Security Audit\n"), 0o644); err != nil {
		t.Fatalf("write SKILL.md: %v", err)
	}
	logFile := filepath.Join(t.TempDir(), "rpc-log.jsonl")
	fakeBin := filepath.Join(t.TempDir(), "fake-codex-0180")
	script := `#!/usr/bin/env python3
import sys, json

log_path = ` + `"` + logFile + `"` + `
turn_n = 0

def log(obj):
    with open(log_path, "a") as f:
        f.write(json.dumps(obj) + "\n")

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
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"serverInfo":{"name":"fake-codex-0.180"}}}), flush=True)
    elif m in ("thread/start", "thread/resume"):
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"thread":{"id":"thr_p1"}}}), flush=True)
    elif m == "thread/compact/start":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"error":{"code":-32601,"message":"method not found"}}), flush=True)
    elif m == "thread/compact":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"ok":True}}), flush=True)
    elif m == "review/start":
        if "instructions" in params:
            print(json.dumps({"jsonrpc":"2.0","id":rid,"error":{"code":-32602,"message":"unexpected instructions"}}), flush=True)
            continue
        tgt = params.get("target") or {}
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"turn":{"id":"trn_rev_"+tgt.get("type","none")}}}), flush=True)
    elif m == "turn/start":
        turn_n += 1
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"turn":{"id":f"trn_{turn_n}"}}}), flush=True)
    elif m == "turn/steer":
        if "expectedTurnId" in params:
            print(json.dumps({"jsonrpc":"2.0","id":rid,"error":{"code":-32602,"message":"old binary expects turnId"}}), flush=True)
        elif "turnId" in params:
            print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"ok":True}}), flush=True)
    elif m == "thread/revert":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"ok":True}}), flush=True)
    elif m == "thread/shellCommand":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"ok":True}}), flush=True)
    elif m == "mcpServerStatus/list":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"data":[{"name":"github","authStatus":"authenticated","tools":{"search_code":{}}}]}}), flush=True)
    elif m == "config/mcpServer/reload":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"ok":True}}), flush=True)
    elif m == "thread/backgroundTerminals/list":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"data":[{"processId":"proc_1","command":"npm run dev","osPid":4242}]}}), flush=True)
    elif m == "thread/backgroundTerminals/terminate":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"ok":True}}), flush=True)
    elif m == "thread/backgroundTerminals/clean":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"ok":True}}), flush=True)
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake codex: %v", err)
	}

	wsDir := t.TempDir()
	var mu sync.Mutex
	var events []Event
	ad := &CodexAppServerAdapter{DefaultBinaryPath: fakeBin}
	w, err := ad.StartWorker(context.Background(), LaunchConfig{
		SessionID:        "ses_parity",
		WorkspacePath:    wsDir,
		CodexHome:        codexHome,
		ModelID:          "gpt-5.3-codex",
		ReasoningEffort:  "ultra",
		ApprovalPolicy:   "ask",
		SandboxNetwork:   true,
		IdleSleepTimeout: 30 * time.Second,
	}, Callbacks{
		OnEvent: func(ev Event) {
			mu.Lock()
			events = append(events, ev)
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

	// CompactThread falls back from thread/compact/start -> thread/compact on -32601.
	if err := w.(CompactableWorker).CompactThread(context.Background()); err != nil {
		t.Fatalf("CompactThread fallback: %v", err)
	}

	// StartReviewWithTarget priority: commit > baseBranch > custom > uncommittedChanges.
	rtw := w.(ReviewTargetWorker)
	if id, err := rtw.StartReviewWithTarget(context.Background(), "inst", "main", "abc123"); err != nil || id != "trn_rev_commit" {
		t.Fatalf("commit review = (%q, %v)", id, err)
	}
	if id, err := rtw.StartReviewWithTarget(context.Background(), "inst", "main", ""); err != nil || id != "trn_rev_baseBranch" {
		t.Fatalf("branch review = (%q, %v)", id, err)
	}
	if id, err := rtw.StartReviewWithTarget(context.Background(), "inst", "", ""); err != nil || id != "trn_rev_custom" {
		t.Fatalf("custom review = (%q, %v)", id, err)
	}
	if id, err := rtw.StartReviewWithTarget(context.Background(), "", "", ""); err != nil || id != "trn_rev_uncommittedChanges" {
		t.Fatalf("uncommitted review = (%q, %v)", id, err)
	}

	// Turn 1: plan mode + mixed images (url, data URI, local path) + $skill detection/dedup.
	if _, err := w.StartTurn(context.Background(), TurnRequest{
		Prompt:         "$security-audit check auth and repeat $security-audit plus $missing-skill",
		Images:         []string{"https://example.com/a.png", "data:image/png;base64,AA==", "/tmp/local.png"},
		ApprovalPolicy: "plan",
	}); err != nil {
		t.Fatalf("StartTurn plan: %v", err)
	}

	// Turn 2: leave plan mode -> collaborationMode mode=default + readOnly sandboxPolicy (ask mode).
	if _, err := w.StartTurn(context.Background(), TurnRequest{
		Prompt:         "apply fix",
		ApprovalPolicy: "ask",
	}); err != nil {
		t.Fatalf("StartTurn default: %v", err)
	}

	// Resume a potentially read-only thread without a local plan turn.
	resumeCtx, cancelResume := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancelResume()
	if err := w.ResumeThread(resumeCtx, "thr_saved_plan"); err != nil {
		t.Fatalf("ResumeThread: %v", err)
	}
	// Turn 3: full_bypass -> dangerFullAccess, explicitly leave any saved plan mode.
	if _, err := w.StartTurn(context.Background(), TurnRequest{
		Prompt:         "run all",
		ApprovalPolicy: "full_bypass",
	}); err != nil {
		t.Fatalf("StartTurn full_bypass: %v", err)
	}

	// Turn 4: sandbox_auto -> workspaceWrite, no collaborationMode.
	if _, err := w.StartTurn(context.Background(), TurnRequest{
		Prompt:         "auto edit",
		ApprovalPolicy: "sandbox_auto",
	}); err != nil {
		t.Fatalf("StartTurn sandbox_auto: %v", err)
	}

	// SteerTurn falls back from expectedTurnId -> turnId on -32602.
	if err := w.SteerTurn(context.Background(), "", "focus"); err != nil {
		t.Fatalf("SteerTurn fallback: %v", err)
	}

	// RevertThread defaults to latest recorded turn (trn_4) and emits thread_reverted notice.
	if err := w.(RevertibleWorker).RevertThread(context.Background(), ""); err != nil {
		t.Fatalf("RevertThread: %v", err)
	}

	// Shell, MCP, and background terminal RPCs.
	if err := w.(ShellWorker).RunShellCommand(context.Background(), "ls -la", 5000); err != nil {
		t.Fatalf("RunShellCommand: %v", err)
	}
	mcps, err := w.(MCPInspectableWorker).ListMCPStatus(context.Background())
	if err != nil || len(mcps) != 1 || mcps[0]["name"] != "github" {
		t.Fatalf("ListMCPStatus = (%+v, %v)", mcps, err)
	}
	if err := w.(MCPInspectableWorker).ReloadMCPServers(context.Background()); err != nil {
		t.Fatalf("ReloadMCPServers: %v", err)
	}
	bt := w.(BackgroundTerminalWorker)
	terms, err := bt.ListBackgroundTerminals(context.Background())
	if err != nil || len(terms) != 1 || terms[0]["processId"] != "proc_1" {
		t.Fatalf("ListBackgroundTerminals = (%+v, %v)", terms, err)
	}
	if err := bt.TerminateBackgroundTerminal(context.Background(), "proc_1"); err != nil {
		t.Fatalf("TerminateBackgroundTerminal: %v", err)
	}
	if err := bt.CleanBackgroundTerminals(context.Background()); err != nil {
		t.Fatalf("CleanBackgroundTerminals: %v", err)
	}

	rawLog, err := os.ReadFile(logFile)
	if err != nil {
		t.Fatalf("read rpc log: %v", err)
	}
	var calls []map[string]any
	for _, line := range strings.Split(strings.TrimSpace(string(rawLog)), "\n") {
		if line == "" {
			continue
		}
		var m map[string]any
		if err := json.Unmarshal([]byte(line), &m); err == nil {
			calls = append(calls, m)
		}
	}

	var threadStartCall map[string]any
	var turnCalls []map[string]any
	var sawCompactStart, sawCompactLegacy, sawSteerExpected, sawSteerLegacy, sawRevert bool
	var sawShell, sawMCPList, sawMCPReload, sawBGList, sawBGTerm, sawBGClean bool
	for _, c := range calls {
		method, _ := c["method"].(string)
		params, _ := c["params"].(map[string]any)
		switch method {
		case "thread/start":
			threadStartCall = params
		case "thread/compact/start":
			sawCompactStart = true
		case "thread/compact":
			sawCompactLegacy = true
		case "turn/start":
			turnCalls = append(turnCalls, params)
		case "turn/steer":
			if _, ok := params["expectedTurnId"]; ok {
				sawSteerExpected = true
			}
			if _, ok := params["turnId"]; ok {
				sawSteerLegacy = true
			}
		case "thread/revert":
			if params["beforeTurnId"] == "trn_4" {
				sawRevert = true
			}
		case "thread/shellCommand":
			if params["command"] == "ls -la" && params["timeoutMs"] == float64(5000) {
				sawShell = true
			}
		case "mcpServerStatus/list":
			sawMCPList = true
		case "config/mcpServer/reload":
			sawMCPReload = true
		case "thread/backgroundTerminals/list":
			sawBGList = true
		case "thread/backgroundTerminals/terminate":
			if params["processId"] == "proc_1" {
				sawBGTerm = true
			}
		case "thread/backgroundTerminals/clean":
			sawBGClean = true
		}
	}
	if !sawCompactStart || !sawCompactLegacy || !sawSteerExpected || !sawSteerLegacy || !sawRevert ||
		!sawShell || !sawMCPList || !sawMCPReload || !sawBGList || !sawBGTerm || !sawBGClean {
		t.Fatalf("missing expected RPC calls: compact=(%v,%v) steer=(%v,%v) revert=%v shell=%v mcp=(%v,%v) bg=(%v,%v,%v)",
			sawCompactStart, sawCompactLegacy, sawSteerExpected, sawSteerLegacy, sawRevert,
			sawShell, sawMCPList, sawMCPReload, sawBGList, sawBGTerm, sawBGClean)
	}
	if threadStartCall == nil || threadStartCall["approvalsReviewer"] != "user" {
		t.Fatalf("expected thread/start approvalsReviewer=user, got %#v", threadStartCall)
	}
	if len(turnCalls) != 4 {
		t.Fatalf("expected 4 turn/start calls, got %d", len(turnCalls))
	}
	for i, tc := range turnCalls {
		if tc["approvalsReviewer"] != "user" {
			t.Fatalf("turn %d expected approvalsReviewer=user, got %#v", i+1, tc)
		}
	}

	// Verify Turn 1 input (image, image, localImage, single deduplicated skill), sandboxPolicy, collaborationMode.
	in1, _ := turnCalls[0]["input"].([]any)
	if len(in1) != 5 {
		t.Fatalf("turn 1 expected 5 input items, got %d: %#v", len(in1), in1)
	}
	if in1[1].(map[string]any)["type"] != "image" || in1[2].(map[string]any)["type"] != "image" ||
		in1[3].(map[string]any)["type"] != "localImage" || in1[3].(map[string]any)["path"] != "/tmp/local.png" {
		t.Fatalf("unexpected image input mapping: %#v", in1)
	}
	sk := in1[4].(map[string]any)
	if sk["type"] != "skill" || sk["name"] != "security-audit" || sk["path"] != skillPath {
		t.Fatalf("unexpected skill item: %#v", sk)
	}
	cm1 := turnCalls[0]["collaborationMode"].(map[string]any)
	st1 := cm1["settings"].(map[string]any)
	if cm1["mode"] != "plan" || st1["reasoning_effort"] != "ultra" || st1["model"] != "gpt-5.3-codex" {
		t.Fatalf("unexpected plan collaborationMode: %#v", cm1)
	}
	if _, hasDevInst := st1["developer_instructions"]; !hasDevInst {
		t.Fatalf("collaborationMode settings missing developer_instructions key: %#v", st1)
	}
	sp1 := turnCalls[0]["sandboxPolicy"].(map[string]any)
	if sp1["type"] != "readOnly" || sp1["networkAccess"] != true {
		t.Fatalf("unexpected turn 1 sandboxPolicy: %#v", sp1)
	}

	// Verify Turn 2 leaves plan mode -> mode=default + readOnly (ask mode requires explicit user approval).
	cm2 := turnCalls[1]["collaborationMode"].(map[string]any)
	if cm2["mode"] != "default" {
		t.Fatalf("expected turn 2 collaborationMode=default, got %#v", cm2)
	}
	sp2 := turnCalls[1]["sandboxPolicy"].(map[string]any)
	if sp2["type"] != "readOnly" || sp2["networkAccess"] != true {
		t.Fatalf("unexpected turn 2 sandboxPolicy: %#v", sp2)
	}

	// A resumed thread can carry a plan even though the local worker was in default mode.
	if cm, _ := turnCalls[2]["collaborationMode"].(map[string]any); cm["mode"] != "default" {
		t.Fatalf("turn 3 should reset collaborationMode after resume: %#v", turnCalls[2])
	}
	sp3 := turnCalls[2]["sandboxPolicy"].(map[string]any)
	if sp3["type"] != "dangerFullAccess" {
		t.Fatalf("unexpected turn 3 sandboxPolicy: %#v", sp3)
	}

	// Verify Turn 4 sandbox_auto omits collaborationMode and sets workspaceWrite.
	if _, exists := turnCalls[3]["collaborationMode"]; exists {
		t.Fatalf("turn 4 should omit collaborationMode: %#v", turnCalls[3])
	}
	sp4 := turnCalls[3]["sandboxPolicy"].(map[string]any)
	if sp4["type"] != "workspaceWrite" || sp4["networkAccess"] != true {
		t.Fatalf("unexpected turn 4 sandboxPolicy: %#v", sp4)
	}

	mu.Lock()
	defer mu.Unlock()
	sawRevertedNotice := false
	for _, ev := range events {
		if ev.Type == protocol.EventSystemNotice && ev.Payload["code"] == "thread_reverted" && ev.Payload["severity"] == "info" {
			sawRevertedNotice = true
		}
	}
	if !sawRevertedNotice {
		t.Fatalf("expected thread_reverted system notice, got %+v", events)
	}
}

func TestCodexCompactDoesNotFallbackOnNon32601Error(t *testing.T) {
	fakeBin := filepath.Join(t.TempDir(), "fake-codex-compact-err")
	script := `#!/usr/bin/env python3
import sys, json
for raw in sys.stdin:
    msg = json.loads(raw)
    m, rid = msg.get("method"), msg.get("id")
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{}}), flush=True)
    elif m == "thread/start":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"thread":{"id":"thr_c1"}}}), flush=True)
    elif m == "thread/compact/start":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"error":{"code":-32000,"message":"busy"}}), flush=True)
    elif m == "thread/compact":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"ok":True}}), flush=True)
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake codex: %v", err)
	}
	ad := &CodexAppServerAdapter{DefaultBinaryPath: fakeBin}
	w, err := ad.StartWorker(context.Background(), LaunchConfig{
		SessionID:        "ses_ce",
		WorkspacePath:    t.TempDir(),
		CodexHome:        t.TempDir(),
		ApprovalPolicy:   "ask",
		IdleSleepTimeout: 30 * time.Second,
	}, Callbacks{})
	if err != nil {
		t.Fatalf("StartWorker: %v", err)
	}
	defer w.Close()
	_, _ = w.StartThread(context.Background())
	if err := w.(CompactableWorker).CompactThread(context.Background()); err == nil || !strings.Contains(err.Error(), "-32000") {
		t.Fatalf("expected -32000 error without fallback, got %v", err)
	}
}

func TestCodexServerRequestsAndInteractiveResponses(t *testing.T) {
	outFile := filepath.Join(t.TempDir(), "responses.jsonl")
	fakeBin := filepath.Join(t.TempDir(), "fake-codex-sr")
	script := `#!/usr/bin/env python3
import sys, json
out_path = ` + `"` + outFile + `"` + `
for raw in sys.stdin:
    msg = json.loads(raw)
    if "method" not in msg and "id" in msg:
        with open(out_path, "a") as f:
            f.write(json.dumps(msg) + "\n")
        continue
    m, rid = msg.get("method"), msg.get("id")
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{}}), flush=True)
    elif m == "thread/start":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"thread":{"id":"thr_sr"}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","id":"dyn1","method":"item/tool/call","params":{"tool":"foo"}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","id":"ui1","method":"item/tool/requestUserInput","params":{"turnId":"t1","questions":[{"id":"q1","header":"Env","question":"Which env?","options":[{"label":"staging"},{"label":"prod"}]}]}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","id":"perm1","method":"item/permissions/requestApproval","params":{"turnId":"t1","reason":"need net","cwd":"/repo","permissions":{"network":True}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","id":"el1","method":"mcpServer/elicitation/request","params":{"turnId":"t1","serverName":"gh","message":"Enter token"}}), flush=True)
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake codex: %v", err)
	}

	var mu sync.Mutex
	approvals := make(map[string]ApprovalNotice)
	var events []Event
	ad := &CodexAppServerAdapter{DefaultBinaryPath: fakeBin}
	w, err := ad.StartWorker(context.Background(), LaunchConfig{
		SessionID:        "ses_sr",
		WorkspacePath:    t.TempDir(),
		CodexHome:        t.TempDir(),
		ApprovalPolicy:   "full_bypass", // user_input MUST still pause!
		IdleSleepTimeout: 30 * time.Second,
	}, Callbacks{
		OnApprovalRequest: func(req ApprovalNotice) {
			mu.Lock()
			approvals[req.Method] = req
			mu.Unlock()
		},
		OnEvent: func(ev Event) {
			mu.Lock()
			events = append(events, ev)
			mu.Unlock()
		},
	})
	if err != nil {
		t.Fatalf("StartWorker: %v", err)
	}
	defer w.Close()
	_, _ = w.StartThread(context.Background())

	waitFor(t, 2*time.Second, func() bool {
		mu.Lock()
		defer mu.Unlock()
		_, ok := approvals["item/tool/requestUserInput"]
		return ok
	}, "user_input approval")

	mu.Lock()
	uiReq := approvals["item/tool/requestUserInput"]
	mu.Unlock()
	if uiReq.Kind != "user_input" || len(uiReq.Questions) != 1 || !strings.Contains(uiReq.Title, "Which env?") {
		t.Fatalf("unexpected user_input ApprovalNotice: %+v", uiReq)
	}

	iw := w.(InteractiveApprovalWorker)
	if err := iw.ResolveApprovalWithAnswers(context.Background(), uiReq.ApprovalID, "allow_once", "", map[string][]string{
		"q1": {"staging"},
	}); err != nil {
		t.Fatalf("ResolveApprovalWithAnswers: %v", err)
	}

	waitFor(t, 2*time.Second, func() bool {
		raw, _ := os.ReadFile(outFile)
		return len(strings.Split(strings.TrimSpace(string(raw)), "\n")) >= 4
	}, "4 server request responses")

	raw, _ := os.ReadFile(outFile)
	resps := map[string]map[string]any{}
	for _, line := range strings.Split(strings.TrimSpace(string(raw)), "\n") {
		var r map[string]any
		_ = json.Unmarshal([]byte(line), &r)
		id, _ := r["id"].(string)
		resps[id] = r["result"].(map[string]any)
	}
	if resps["dyn1"]["success"] != false || resps["dyn1"]["errorMessage"] != "client dynamic tools are not supported" {
		t.Fatalf("unexpected dyn1 response: %#v", resps["dyn1"])
	}
	wantUI := map[string]any{"answers": map[string]any{"q1": map[string]any{"answers": []any{"staging"}}}}
	if !reflect.DeepEqual(resps["ui1"], wantUI) {
		t.Fatalf("ui1 = %#v, want %#v", resps["ui1"], wantUI)
	}
	if resps["perm1"]["scope"] != "session" || resps["perm1"]["permissions"].(map[string]any)["network"] != true {
		t.Fatalf("unexpected perm1 auto-response: %#v", resps["perm1"])
	}
	if resps["el1"]["action"] != "accept" {
		t.Fatalf("unexpected el1 auto-response: %#v", resps["el1"])
	}

	// Unit-test remaining buildServerRequestResponse schemas.
	if got := buildServerRequestResponse("item/tool/requestUserInput", nil, "deny", map[string][]string{"q1": {"x"}}); len(got["answers"].(map[string]any)) != 0 {
		t.Fatalf("denied userInput must return empty answers map, got %#v", got)
	}
	if got := buildServerRequestResponse("item/permissions/requestApproval", map[string]any{"permissions": map[string]any{"fs": true}}, "allow_session", nil); got["scope"] != "session" {
		t.Fatalf("allow_session permissions scope = %#v", got)
	}
	if got := buildServerRequestResponse("item/permissions/requestApproval", map[string]any{"permissions": map[string]any{"fs": true}}, "deny", nil); len(got["permissions"].(map[string]any)) != 0 || got["scope"] != "turn" {
		t.Fatalf("deny permissions = %#v", got)
	}
	elAccept := buildServerRequestResponse("mcpServer/elicitation/request", nil, "allow_once", map[string][]string{"token": {"abc"}, "tags": {"a", "b"}})
	content := elAccept["content"].(map[string]any)
	if elAccept["action"] != "accept" || content["token"] != "abc" || !reflect.DeepEqual(content["tags"], []string{"a", "b"}) {
		t.Fatalf("elicitation accept = %#v", elAccept)
	}
	if got := buildServerRequestResponse("mcpServer/elicitation/request", nil, "cancel", nil); got["action"] != "cancel" || got["content"] != nil {
		t.Fatalf("elicitation cancel = %#v", got)
	}
	if mapDecisionToCodex("cancel") != "cancel" {
		t.Fatalf("mapDecisionToCodex(cancel) != cancel")
	}
}

func TestCodexNotificationsAndCollabExtensions(t *testing.T) {
	var events []Event
	w := &codexAppServerWorker{
		cfg:          LaunchConfig{SessionID: "ses_notif"},
		pendingTurns: make(map[string]*pendingTurnMeta),
		cb: Callbacks{
			OnEvent: func(ev Event) { events = append(events, ev) },
		},
	}

	w.handleNotification("item/commandExecution/outputDelta", []byte(`{"turnId":"t1","itemId":"c1","delta":"hi\n","stream":"stdout"}`))
	w.handleNotification("item/commandExecution/terminalInteraction", []byte(`{"turnId":"t1","itemId":"c1","stdin":"y\n"}`))
	w.handleNotification("item/fileChange/outputDelta", []byte(`{"turnId":"t1","itemId":"f1","delta":"patch"}`))
	w.handleNotification("item/mcpToolCall/progress", []byte(`{"turnId":"t1","itemId":"m1","message":"50%"}`))
	w.handleNotification("item/plan/delta", []byte(`{"turnId":"t1","itemId":"p1","delta":"- step"}`))
	w.handleNotification("thread/compacted", []byte(`{"turnId":"t1"}`))
	w.handleNotification("model/rerouted", []byte(`{"turnId":"t1","fromModel":"gpt-a","toModel":"gpt-b","reason":"quota"}`))
	w.handleNotification("warning", []byte(`{"message":"warn1"}`))
	w.handleNotification("configWarning", []byte(`{"summary":"cfgwarn"}`))
	w.handleNotification("deprecationNotice", []byte(`{"message":"dep"}`))
	w.handleNotification("item/started", []byte(`{"turnId":"t1","item":{"id":"iv1","type":"imageView","path":"/a.png"}}`))
	w.handleNotification("item/started", []byte(`{"turnId":"t1","item":{"id":"ig1","type":"imageGeneration"}}`))
	w.handleNotification("item/started", []byte(`{"turnId":"t1","item":{"id":"dt1","type":"dynamicToolCall","tool":"t"}}`))
	w.handleNotification("item/started", []byte(`{"turnId":"t1","item":{"id":"sl1","type":"sleep"}}`))
	w.handleNotification("item/started", []byte(`{"turnId":"t1","item":{"id":"sa1","type":"subAgentActivity","agentPath":"/root/worker","model":"gpt-5.3-codex","reasoningEffort":"high","receiverThreadIds":["t2"],"agentsStates":{"t2":"running"}}}`))
	w.handleNotification("item/completed", []byte(`{"turnId":"t1","item":{"id":"pl1","type":"plan","text":"1. First step\n- [x] Done step\n- Third step"}}`))
	w.handleNotification("item/completed", []byte(`{"turnId":"t1","item":{"id":"cc1","type":"contextCompaction"}}`))
	w.handleNotification("item/completed", []byte(`{"turnId":"t1","item":{"id":"er1","type":"enteredReviewMode","review":"PR #42"}}`))
	w.handleNotification("item/completed", []byte(`{"turnId":"t1","item":{"id":"xr1","type":"exitedReviewMode","review":"done"}}`))
	w.handleNotification("item/completed", []byte(`{"turnId":"t1","item":{"id":"fc1","type":"functionCallOutput"}}`))
	w.handleNotification("item/completed", []byte(`{"turnId":"t1","item":{"id":"hp1","type":"hookPrompt"}}`))

	if !IsCollabItemType("subAgentActivity") || !IsCollabItemType("sub_agent_activity") {
		t.Fatal("expected subAgentActivity to be recognized as collab item")
	}
	if mapCodexItemKind("imageView") != "image_view" || mapCodexItemKind("imageGeneration") != "image_gen" ||
		mapCodexItemKind("dynamicToolCall") != "dynamic_tool" || mapCodexItemKind("sleep") != "sleep" {
		t.Fatal("unexpected mapCodexItemKind mapping")
	}

	var countType = func(typ string) int {
		n := 0
		for _, ev := range events {
			if ev.Type == typ {
				n++
			}
		}
		return n
	}
	if countType(protocol.EventTerminalChunk) != 2 {
		t.Fatalf("expected 2 terminal.chunk events, got %d", countType(protocol.EventTerminalChunk))
	}
	if countType(protocol.EventToolOutputDelta) != 3 {
		t.Fatalf("expected 3 tool.output_delta events, got %d", countType(protocol.EventToolOutputDelta))
	}
	if countType(protocol.EventMessageDelta) != 1 || countType(protocol.EventMessageCompleted) != 1 {
		t.Fatalf("expected 1 message.delta and 1 message.completed, got %d/%d", countType(protocol.EventMessageDelta), countType(protocol.EventMessageCompleted))
	}
	if countType(protocol.EventSystemNotice) != 7 {
		t.Fatalf("expected 7 system.notice events (compacted+rerouted+2 warnings+contextCompaction+entered/exited review), got %d", countType(protocol.EventSystemNotice))
	}
	if countType(protocol.EventToolCompleted) != 0 {
		t.Fatalf("functionCallOutput and hookPrompt must be ignored, got %d tool.completed", countType(protocol.EventToolCompleted))
	}

	var sawPlanSteps, sawSubAgentMeta bool
	for _, ev := range events {
		if ev.Type == protocol.EventPlanUpdated && ev.ItemID == "pl1" {
			steps, _ := ev.Payload["steps"].([]map[string]any)
			if len(steps) == 3 && steps[0]["title"] == "First step" && steps[1]["status"] == "completed" && steps[2]["status"] == "pending" {
				sawPlanSteps = true
			}
		}
		if ev.Type == protocol.EventAgentSpawned && ev.ItemID == "sa1" {
			if ev.Payload["agent_path"] == "/root/worker" && ev.Payload["model"] == "gpt-5.3-codex" && ev.Payload["reasoning_effort"] == "high" && ev.Payload["receiver_thread_ids"] != nil && ev.Payload["agents_states"] != nil {
				sawSubAgentMeta = true
			}
		}
	}
	if !sawPlanSteps || !sawSubAgentMeta {
		t.Fatalf("missing parsed plan steps (%v) or subAgent metadata (%v)", sawPlanSteps, sawSubAgentMeta)
	}
}

func TestCodexTokenUsageNormalization(t *testing.T) {
	var events []Event
	w := &codexAppServerWorker{
		cfg: LaunchConfig{SessionID: "ses_usage"},
		cb: Callbacks{
			OnEvent: func(ev Event) { events = append(events, ev) },
		},
	}

	// 1. Both last and total present -> prefer last, preserve raw tokenUsage.
	w.handleNotification("thread/tokenUsage/updated", []byte(`{
		"turnId":"t1",
		"tokenUsage":{
			"total":{"inputTokens":1000,"outputTokens":200,"cachedInputTokens":300,"reasoningOutputTokens":50},
			"last":{"inputTokens":400,"outputTokens":80,"cachedInputTokens":100,"reasoningOutputTokens":20},
			"modelContextWindow":200000
		}
	}`))

	// 2. Total only -> emit delta from previous total (1000/200/300/50 -> +500/+120/+150/+30).
	w.handleNotification("thread/tokenUsage/updated", []byte(`{
		"turnId":"t1",
		"tokenUsage":{
			"total":{"inputTokens":1500,"outputTokens":320,"cachedInputTokens":450,"reasoningOutputTokens":80}
		}
	}`))

	// 3. Empty notification -> suppressed.
	w.handleNotification("thread/tokenUsage/updated", []byte(`{"turnId":"t1"}`))

	if len(events) != 2 {
		t.Fatalf("expected 2 usage.metrics events, got %d: %+v", len(events), events)
	}
	p0 := events[0].Payload
	if p0["source"] != "codex_appserver" || p0["input_tokens"] != int64(400) || p0["output_tokens"] != int64(80) ||
		p0["cached_tokens"] != int64(100) || p0["reasoning_tokens"] != int64(20) {
		t.Fatalf("unexpected first usage payload: %+v", p0)
	}
	if p0["tokenUsage"] == nil {
		t.Fatalf("raw tokenUsage must be preserved: %+v", p0)
	}
	p1 := events[1].Payload
	if p1["source"] != "codex_appserver" || p1["input_tokens"] != int64(500) || p1["output_tokens"] != int64(120) ||
		p1["cached_tokens"] != int64(150) || p1["reasoning_tokens"] != int64(30) {
		t.Fatalf("unexpected delta usage payload: %+v", p1)
	}
}

func TestCodexElicitationRequestedSchemaAndCoercion(t *testing.T) {
	outFile := filepath.Join(t.TempDir(), "elicit-resp.jsonl")
	fakeBin := filepath.Join(t.TempDir(), "fake-codex-elicit")
	script := `#!/usr/bin/env python3
import sys, json
out_path = ` + `"` + outFile + `"` + `
for raw in sys.stdin:
    msg = json.loads(raw)
    if "method" not in msg and "id" in msg:
        with open(out_path, "a") as f:
            f.write(json.dumps(msg) + "\n")
        continue
    m, rid = msg.get("method"), msg.get("id")
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{}}), flush=True)
    elif m == "thread/start":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"thread":{"id":"thr_el"}}}), flush=True)
        print(json.dumps({
            "jsonrpc":"2.0",
            "id":"el_schema_1",
            "method":"mcpServer/elicitation/request",
            "params":{
                "turnId":"t_el",
                "serverName":"deploy-mcp",
                "message":"Provide deploy settings",
                "requestedSchema":{
                    "type":"object",
                    "required":["env","api_key"],
                    "properties":{
                        "env":{"type":"string","title":"Environment","description":"Target env","enum":["staging","prod"]},
                        "api_key":{"type":"string","title":"API Key","format":"password"},
                        "dry_run":{"type":"boolean","description":"Simulate only"},
                        "retries":{"type":"integer","description":"Retry count"},
                        "threshold":{"type":"number"},
                        "tags":{"type":"array","items":{"type":"string","enum":["fast","safe"]}}
                    }
                }
            }
        }), flush=True)
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake codex: %v", err)
	}

	var mu sync.Mutex
	var gotNotice *ApprovalNotice
	var gotEvent *Event
	ad := &CodexAppServerAdapter{DefaultBinaryPath: fakeBin}
	w, err := ad.StartWorker(context.Background(), LaunchConfig{
		SessionID:        "ses_el",
		WorkspacePath:    t.TempDir(),
		CodexHome:        t.TempDir(),
		ApprovalPolicy:   "full_bypass", // schema-bearing elicitation MUST NOT auto-approve
		IdleSleepTimeout: 30 * time.Second,
	}, Callbacks{
		OnApprovalRequest: func(req ApprovalNotice) {
			mu.Lock()
			cp := req
			gotNotice = &cp
			mu.Unlock()
		},
		OnEvent: func(ev Event) {
			if ev.Type == protocol.EventApprovalRequested {
				mu.Lock()
				cp := ev
				gotEvent = &cp
				mu.Unlock()
			}
		},
	})
	if err != nil {
		t.Fatalf("StartWorker: %v", err)
	}
	defer w.Close()
	_, _ = w.StartThread(context.Background())

	waitFor(t, 2*time.Second, func() bool {
		mu.Lock()
		defer mu.Unlock()
		return gotNotice != nil && gotEvent != nil
	}, "elicitation schema approval")

	mu.Lock()
	notice := *gotNotice
	ev := *gotEvent
	mu.Unlock()

	if len(notice.Questions) != 6 {
		t.Fatalf("expected 6 normalized questions, got %d: %+v", len(notice.Questions), notice.Questions)
	}
	// Required fields come first (api_key, env).
	if notice.Questions[0]["id"] != "api_key" || notice.Questions[0]["isSecret"] != true || notice.Questions[0]["required"] != true {
		t.Fatalf("unexpected first required question: %+v", notice.Questions[0])
	}
	if notice.Questions[1]["id"] != "env" || notice.Questions[1]["isOther"] != false {
		t.Fatalf("unexpected second required question: %+v", notice.Questions[1])
	}
	if notice.RawParams["requested_schema"] == nil || ev.Payload["requested_schema"] == nil {
		t.Fatalf("expected requested_schema on both RawParams and evPayload")
	}

	iw := w.(InteractiveApprovalWorker)
	if err := iw.ResolveApprovalWithAnswers(context.Background(), notice.ApprovalID, "allow_once", "", map[string][]string{
		"env":       {"prod"},
		"api_key":   {"tok-demo"},
		"dry_run":   {"true"},
		"retries":   {"3"},
		"threshold": {"0.75"},
		"tags":      {"fast"},
	}); err != nil {
		t.Fatalf("ResolveApprovalWithAnswers: %v", err)
	}

	waitFor(t, 2*time.Second, func() bool {
		raw, _ := os.ReadFile(outFile)
		return strings.TrimSpace(string(raw)) != ""
	}, "elicitation response")

	raw, _ := os.ReadFile(outFile)
	var resp map[string]any
	if err := json.Unmarshal(raw, &resp); err != nil {
		t.Fatalf("unmarshal response: %v", err)
	}
	res := resp["result"].(map[string]any)
	content := res["content"].(map[string]any)
	if res["action"] != "accept" || content["env"] != "prod" || content["api_key"] != "tok-demo" ||
		content["dry_run"] != true || content["retries"] != float64(3) || content["threshold"] != float64(0.75) {
		t.Fatalf("unexpected coerced elicitation content: %#v", res)
	}
	if !reflect.DeepEqual(content["tags"], []any{"fast"}) {
		t.Fatalf("array property must remain slice, got %#v", content["tags"])
	}

	// Empty accept with schema must send {} instead of null.
	emptyAccept := buildServerRequestResponse("mcpServer/elicitation/request", map[string]any{
		"requestedSchema": map[string]any{"type": "object", "properties": map[string]any{"x": map[string]any{"type": "string"}}},
	}, "allow_once", nil)
	if m, ok := emptyAccept["content"].(map[string]any); !ok || len(m) != 0 {
		t.Fatalf("expected non-null empty content map for schema accept, got %#v", emptyAccept)
	}
}

func TestCodexFileChangeApprovalUsesCachedItem(t *testing.T) {
	var mu sync.Mutex
	var events []Event
	var notice ApprovalNotice
	w := &codexAppServerWorker{
		cfg:             LaunchConfig{SessionID: "ses_fc", ApprovalPolicy: "ask", ApprovalTimeout: 5 * time.Second},
		activePolicy:    "ask",
		pendingApproval: make(map[string]*activeApproval),
		cb: Callbacks{
			OnApprovalRequest: func(req ApprovalNotice) {
				mu.Lock()
				notice = req
				mu.Unlock()
			},
			OnEvent: func(ev Event) {
				mu.Lock()
				events = append(events, ev)
				mu.Unlock()
			},
		},
	}

	// 1. item/started caches fileChange details.
	w.handleNotification("item/started", []byte(`{
		"turnId":"t_fc",
		"item":{
			"id":"fc_item_1",
			"type":"fileChange",
			"changes":[{"path":"calc.py","kind":"update","diff":"@@ -1 +1 @@\n-return 0\n+return 1"}]
		}
	}`))
	// 2. Approval request omits changes and carries only itemId + reason.
	w.handleServerRequest(incomingJSONRPC{
		ID:     json.RawMessage(`"fc_apr_1"`),
		Method: "item/fileChange/requestApproval",
		Params: json.RawMessage(`{"turnId":"t_fc","itemId":"fc_item_1","reason":"Apply bug fix"}`),
	})

	mu.Lock()
	gotNotice := notice
	eventsCopy := append([]Event(nil), events...)
	mu.Unlock()
	if gotNotice.Kind != "file_change" || !strings.Contains(gotNotice.Title, "calc.py") || !strings.Contains(gotNotice.Title, "Apply bug fix") ||
		gotNotice.Command != "calc.py" || !strings.Contains(gotNotice.DiffPreview, "+return 1") {
		t.Fatalf("unexpected cached fileChange ApprovalNotice: %+v", gotNotice)
	}
	var sawEv bool
	for _, ev := range eventsCopy {
		if ev.Type == protocol.EventApprovalRequested && ev.Payload["command"] == "calc.py" &&
			strings.Contains(firstString(ev.Payload, "diff_preview"), "+return 1") {
			sawEv = true
		}
	}
	if !sawEv {
		t.Fatalf("expected enriched approval.requested event, got %+v", eventsCopy)
	}

	// Clean up timer and verify item/completed clears cache.
	w.apprMu.Lock()
	if a := w.pendingApproval[gotNotice.ApprovalID]; a != nil && a.timer != nil {
		a.timer.Stop()
	}
	w.apprMu.Unlock()
	w.handleNotification("item/completed", []byte(`{"turnId":"t_fc","item":{"id":"fc_item_1","type":"fileChange","status":"completed"}}`))
	w.procMu.Lock()
	_, stillCached := w.pendingFileChanges["fc_item_1"]
	w.procMu.Unlock()
	if stillCached {
		t.Fatal("expected pendingFileChanges entry cleared after item/completed")
	}

	// Also verify direct params.changes (no prior item/started) populates fields.
	var directNotice ApprovalNotice
	w2 := &codexAppServerWorker{
		cfg:             LaunchConfig{SessionID: "ses_fc2", ApprovalPolicy: "ask", ApprovalTimeout: 5 * time.Second},
		activePolicy:    "ask",
		pendingApproval: make(map[string]*activeApproval),
		cb: Callbacks{
			OnApprovalRequest: func(req ApprovalNotice) { directNotice = req },
		},
	}
	w2.handleServerRequest(incomingJSONRPC{
		ID:     json.RawMessage(`"fc_apr_2"`),
		Method: "item/fileChange/requestApproval",
		Params: json.RawMessage(`{"turnId":"t_fc","changes":[{"path":"notes.txt","kind":"add","diff":"+hello"}]}`),
	})
	w2.apprMu.Lock()
	if a := w2.pendingApproval[directNotice.ApprovalID]; a != nil && a.timer != nil {
		a.timer.Stop()
	}
	w2.apprMu.Unlock()
	if directNotice.Command != "notes.txt" || !strings.Contains(directNotice.Title, "notes.txt") || !strings.Contains(directNotice.DiffPreview, "+hello") {
		t.Fatalf("unexpected direct fileChange ApprovalNotice: %+v", directNotice)
	}
}

func TestCodexCollabSingleAgentReconciliationAndWaitSuppression(t *testing.T) {
	var events []Event
	w := &codexAppServerWorker{
		cfg:          LaunchConfig{SessionID: "ses_collab_fix"},
		threadID:     "thr_root",
		activeTurnID: "trn_root",
		cb: Callbacks{
			OnEvent: func(ev Event) { events = append(events, ev) },
		},
	}

	// 1. spawn_agent starts with agentPath only (no receiverThreadIds yet).
	w.handleNotification("item/started", []byte(`{
		"threadId":"thr_root","turnId":"trn_root",
		"item":{"id":"call_spawn","type":"collabAgentToolCall","tool":"spawn_agent","agentPath":"/root/clamp_review","prompt":"review clamp"}
	}`))
	// 2. Child thread streams before spawn_agent item/completed arrives -> must reconcile to collab:root/clamp_review!
	w.handleNotification("item/agentMessage/delta", []byte(`{"threadId":"01a2c02f-child","turnId":"trn_c","delta":"Summary: "}`))
	w.handleNotification("item/completed", []byte(`{"threadId":"01a2c02f-child","turnId":"trn_c","item":{"id":"cm1","type":"agentMessage","text":"Summary: app.js looks clean"}}`))
	// 3. spawn_agent item/completed arrives with receiverThreadIds -> stays running (EventAgentUpdated).
	w.handleNotification("item/completed", []byte(`{
		"threadId":"thr_root","turnId":"trn_root",
		"item":{"id":"call_spawn","type":"collabAgentToolCall","tool":"spawn_agent","agentPath":"/root/clamp_review","status":"completed","receiverThreadIds":["01a2c02f-child"]}
	}`))
	// 4. Unbound wait tool call -> MUST be suppressed completely.
	w.handleNotification("item/started", []byte(`{"threadId":"thr_root","turnId":"trn_root","item":{"id":"call_wait_phantom","type":"collabAgentToolCall","tool":"wait"}}`))
	w.handleNotification("item/completed", []byte(`{"threadId":"thr_root","turnId":"trn_root","item":{"id":"call_wait_phantom","type":"collabAgentToolCall","tool":"wait","status":"completed"}}`))
	// 5. Bound wait tool call -> EventAgentUpdated only, never overwrites name with "wait", never marks completed.
	w.handleNotification("item/started", []byte(`{"threadId":"thr_root","turnId":"trn_root","item":{"id":"call_wait_bound","type":"collabAgentToolCall","tool":"wait","receiverThreadIds":["01a2c02f-child"]}}`))
	w.handleNotification("item/completed", []byte(`{"threadId":"thr_root","turnId":"trn_root","item":{"id":"call_wait_bound","type":"collabAgentToolCall","tool":"wait","status":"completed","receiverThreadIds":["01a2c02f-child"]}}`))
	// 6. Child turn/completed -> authoritative EventAgentCompleted with output_preview and consistent timestamps.
	w.handleNotification("turn/completed", []byte(`{"threadId":"01a2c02f-child","turn":{"id":"trn_c","status":"completed"}}`))

	ids := make(map[string]int)
	var spawned, completed int
	var finalEv Event
	for _, ev := range events {
		aid, _ := ev.Payload["agent_id"].(string)
		ids[aid]++
		if name, ok := ev.Payload["name"].(string); ok && name == "wait" {
			t.Fatalf("collab agent name must never be overwritten with wait: %+v", ev)
		}
		if ev.Type == protocol.EventAgentSpawned {
			spawned++
		}
		if ev.Type == protocol.EventAgentCompleted {
			completed++
			finalEv = ev
		}
	}
	if len(ids) != 1 || ids["collab:root/clamp_review"] == 0 {
		t.Fatalf("expected exactly 1 reconciled agent (collab:root/clamp_review), got ids=%+v events=%+v", ids, events)
	}
	if spawned != 1 || completed != 1 {
		t.Fatalf("expected 1 spawned and 1 completed, got spawned=%d completed=%d events=%+v", spawned, completed, events)
	}
	if finalEv.Payload["output_preview"] != "Summary: app.js looks clean" {
		t.Fatalf("expected output_preview preserved on completed event, got %+v", finalEv.Payload)
	}
	startedAt, _ := finalEv.Payload["started_at"].(int64)
	completedAt, _ := finalEv.Payload["completed_at"].(int64)
	updatedAt, _ := finalEv.Payload["updated_at"].(int64)
	if startedAt <= 0 || completedAt < startedAt || updatedAt < startedAt {
		t.Fatalf("invalid agent timestamps: started=%d completed=%d updated=%d", startedAt, completedAt, updatedAt)
	}
}

func TestCodexRawTurnDiffAndTurnIDAndReviewConsistency(t *testing.T) {
	var events []Event
	w := &codexAppServerWorker{
		cfg:               LaunchConfig{SessionID: "ses_diff_rev"},
		pendingTurns:      make(map[string]*pendingTurnMeta),
		turnIDToSynthetic: make(map[string]string),
		cb: Callbacks{
			OnEvent: func(ev Event) { events = append(events, ev) },
		},
	}

	// 1. Raw git diff (no files array).
	w.handleNotification("turn/diff/updated", []byte(`{
		"turnId":"t_d1",
		"diff":"diff --git a/app.js b/app.js\n--- a/app.js\n+++ b/app.js\n@@ -1 +1 @@\n-old\n+new\n"
	}`))
	// 2. Bare non-git unified diff (no diff --git header).
	w.handleNotification("turn/diff/updated", []byte(`{
		"turnId":"t_d2",
		"diff":"--- /dev/null\n+++ notes.txt\n@@ -0,0 +1,2 @@\n+line1\n+line2\n"
	}`))
	// 3. Empty diff -> suppressed.
	w.handleNotification("turn/diff/updated", []byte(`{"turnId":"t_d3","diff":"   "}`))

	// 4. codex_turn_id <-> synthetic_turn_id signal on turn/started and turn/completed.
	meta := &pendingTurnMeta{prompt: "review", syntheticTurnID: "trn_synth_123"}
	w.pendingTurns["01a2-codex-uuid"] = meta
	w.handleNotification("turn/started", []byte(`{"turn":{"id":"01a2-codex-uuid"}}`))
	// 5. /review message.completed without delta carries full text and distinct item_id.
	w.handleNotification("item/completed", []byte(`{"turnId":"01a2-codex-uuid","item":{"id":"rev_msg_1","type":"agentMessage","text":"Review verdict: LGTM"}}`))
	w.handleNotification("item/completed", []byte(`{"turnId":"01a2-codex-uuid","item":{"id":"rev_msg_2","type":"agentMessage","text":"Follow-up note"}}`))
	w.handleNotification("item/completed", []byte(`{"turnId":"01a2-codex-uuid","item":{"id":"rev_msg_blank","type":"agentMessage","text":"   "}}`))
	// 6. commandExecution outputDelta with empty stream defaults to stdout.
	w.handleNotification("item/commandExecution/outputDelta", []byte(`{"turnId":"01a2-codex-uuid","itemId":"cmd_1","delta":"SHELL_OK"}`))
	w.handleNotification("turn/completed", []byte(`{"turn":{"id":"01a2-codex-uuid","status":"completed"}}`))

	var diffs []Event
	var msgs []Event
	var sawTurnStartMap, sawTurnEndMap, sawStdoutDefault bool
	for _, ev := range events {
		switch ev.Type {
		case protocol.EventFileDiffUpdated:
			diffs = append(diffs, ev)
		case protocol.EventMessageCompleted:
			msgs = append(msgs, ev)
		case protocol.EventTurnStarted:
			if ev.Payload["codex_turn_id"] == "01a2-codex-uuid" && ev.Payload["synthetic_turn_id"] == "trn_synth_123" {
				sawTurnStartMap = true
			}
		case protocol.EventTurnCompleted:
			if ev.Payload["codex_turn_id"] == "01a2-codex-uuid" && ev.Payload["synthetic_turn_id"] == "trn_synth_123" {
				sawTurnEndMap = true
			}
		case protocol.EventToolOutputDelta:
			if ev.Payload["stream"] == "stdout" {
				sawStdoutDefault = true
			}
		}
	}
	if len(diffs) != 2 {
		t.Fatalf("expected 2 non-empty file.diff_updated events, got %d: %+v", len(diffs), diffs)
	}
	f0 := diffs[0].Payload["files"].([]map[string]any)
	if len(f0) != 1 || f0[0]["path"] != "app.js" || diffs[0].Payload["total_additions"] != 1 || diffs[0].Payload["total_deletions"] != 1 || diffs[0].Payload["raw_diff"] == "" {
		t.Fatalf("unexpected git turn diff payload: %+v", diffs[0].Payload)
	}
	f1 := diffs[1].Payload["files"].([]map[string]any)
	if len(f1) != 1 || f1[0]["path"] != "notes.txt" || f1[0]["status"] != "added" || diffs[1].Payload["total_additions"] != 2 {
		t.Fatalf("unexpected bare non-git turn diff payload: %+v", diffs[1].Payload)
	}
	if len(msgs) != 2 || msgs[0].ItemID != "rev_msg_1" || msgs[0].Payload["item_id"] != "rev_msg_1" || msgs[0].Payload["text"] != "Review verdict: LGTM" ||
		msgs[1].ItemID != "rev_msg_2" || msgs[1].Payload["item_id"] != "rev_msg_2" {
		t.Fatalf("unexpected message.completed events: %+v", msgs)
	}
	if !sawTurnStartMap || !sawTurnEndMap || !sawStdoutDefault {
		t.Fatalf("missing flags: turnStartMap=%v turnEndMap=%v stdoutDefault=%v", sawTurnStartMap, sawTurnEndMap, sawStdoutDefault)
	}
}

func TestCodexWave31Hotfixes(t *testing.T) {
	// 1. Live-like Codex 0.180.0 mock: userShell emits outputDelta + exitCode 7, StartCompact emits turn/started.
	liveBin := filepath.Join(t.TempDir(), "fake-codex-live-w31")
	liveScript := `#!/usr/bin/env python3
import json, sys, threading, time
for raw in sys.stdin:
    raw = raw.strip()
    if not raw: continue
    msg = json.loads(raw)
    m, rid = msg.get("method"), msg.get("id")
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"serverInfo":{"name":"fake-codex-live"}}}), flush=True)
    elif m == "thread/start":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"thread":{"id":"thr_live_1"}}}), flush=True)
    elif m == "thread/shellCommand":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{}}), flush=True)
        def emit_shell():
            time.sleep(0.02)
            print(json.dumps({"jsonrpc":"2.0","method":"item/started","params":{"threadId":"thr_live_1","turnId":"t_sh","item":{"id":"ush_1","type":"commandExecution","source":"userShell","command":"fail"}}}), flush=True)
            print(json.dumps({"jsonrpc":"2.0","method":"item/commandExecution/outputDelta","params":{"threadId":"thr_live_1","turnId":"t_sh","itemId":"ush_1","stream":"stdout","delta":"out1\n"}}), flush=True)
            print(json.dumps({"jsonrpc":"2.0","method":"item/commandExecution/outputDelta","params":{"threadId":"thr_live_1","turnId":"t_sh","itemId":"ush_1","stream":"stderr","delta":"err1\n"}}), flush=True)
            print(json.dumps({"jsonrpc":"2.0","method":"item/completed","params":{"threadId":"thr_live_1","turnId":"t_sh","item":{"id":"ush_1","type":"commandExecution","source":"userShell","exitCode":7,"aggregatedOutput":"out1\nerr1\n"}}}), flush=True)
        threading.Thread(target=emit_shell, daemon=True).start()
    elif m == "thread/compact/start":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{}}), flush=True)
        def emit_compact():
            time.sleep(0.02)
            print(json.dumps({"jsonrpc":"2.0","method":"turn/started","params":{"threadId":"thr_live_1","turn":{"id":"trn_cmp_99"}}}), flush=True)
        threading.Thread(target=emit_compact, daemon=True).start()
`
	if err := os.WriteFile(liveBin, []byte(liveScript), 0o755); err != nil {
		t.Fatalf("write live mock: %v", err)
	}
	wLive, err := (&CodexAppServerAdapter{DefaultBinaryPath: liveBin}).StartWorker(context.Background(), LaunchConfig{
		SessionID: "ses_live_w31", WorkspacePath: t.TempDir(), CodexHome: t.TempDir(), ApprovalPolicy: "full_bypass",
	}, Callbacks{})
	if err != nil {
		t.Fatalf("StartWorker live: %v", err)
	}
	defer wLive.Close()
	if _, err := wLive.StartThread(context.Background()); err != nil {
		t.Fatalf("StartThread live: %v", err)
	}

	shRes, err := wLive.(DetailedShellWorker).RunShellCommandDetailed(context.Background(), "fail", 5000)
	if err != nil {
		t.Fatalf("RunShellCommandDetailed live: %v", err)
	}
	if shRes.ExitCode != 7 || shRes.Stdout != "out1\n" || shRes.Stderr != "err1\n" || shRes.Output != "out1\nerr1\n" {
		t.Fatalf("unexpected live shell result: %+v", shRes)
	}
	if err := wLive.(ShellWorker).RunShellCommand(context.Background(), "fail", 5000); err == nil || !strings.Contains(err.Error(), "exit status 7") {
		t.Fatalf("expected exit status 7 from RunShellCommand, got %v", err)
	}

	cmpTurn, async, err := wLive.(AsyncCompactableWorker).StartCompact(context.Background())
	if err != nil || !async || cmpTurn != "trn_cmp_99" {
		t.Fatalf("StartCompact live = (%q, %v, %v), want (trn_cmp_99, true, nil)", cmpTurn, async, err)
	}

	// 2. Sync mock returning {"ok": true} returns quickly (~250ms) with ExitCode 0 and async=false.
	syncBin := filepath.Join(t.TempDir(), "fake-codex-sync-w31")
	syncScript := `#!/usr/bin/env python3
import json, sys
for raw in sys.stdin:
    raw = raw.strip()
    if not raw: continue
    msg = json.loads(raw)
    m, rid = msg.get("method"), msg.get("id")
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"serverInfo":{"name":"fake-codex-sync"}}}), flush=True)
    elif m == "thread/start":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"thread":{"id":"thr_sync_1"}}}), flush=True)
    elif m in ("thread/shellCommand", "thread/compact/start"):
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"ok":True}}), flush=True)
`
	if err := os.WriteFile(syncBin, []byte(syncScript), 0o755); err != nil {
		t.Fatalf("write sync mock: %v", err)
	}
	wSync, err := (&CodexAppServerAdapter{DefaultBinaryPath: syncBin}).StartWorker(context.Background(), LaunchConfig{
		SessionID: "ses_sync_w31", WorkspacePath: t.TempDir(), CodexHome: t.TempDir(), ApprovalPolicy: "full_bypass",
	}, Callbacks{})
	if err != nil {
		t.Fatalf("StartWorker sync: %v", err)
	}
	defer wSync.Close()
	if _, err := wSync.StartThread(context.Background()); err != nil {
		t.Fatalf("StartThread sync: %v", err)
	}
	start := time.Now()
	syncRes, err := wSync.(DetailedShellWorker).RunShellCommandDetailed(context.Background(), "echo ok", 5000)
	if err != nil || syncRes.ExitCode != 0 || time.Since(start) > 2*time.Second {
		t.Fatalf("sync RunShellCommandDetailed = (%+v, %v) in %v", syncRes, err, time.Since(start))
	}
	syncTurn, syncAsync, err := wSync.(AsyncCompactableWorker).StartCompact(context.Background())
	if err != nil || syncAsync || syncTurn != "" {
		t.Fatalf("sync StartCompact = (%q, %v, %v), want (\"\", false, nil)", syncTurn, syncAsync, err)
	}

	// 3. multi_agent_v2 sequence reconciles to 1 record (collab:root/summarize_clamp) with exactly 1 agent.completed.
	var events []Event
	wc := &codexAppServerWorker{
		cfg:                   LaunchConfig{SessionID: "ses_mv2"},
		threadID:              "thr_root",
		seenCollabAgents:      make(map[string]struct{}),
		completedCollabAgents: make(map[string]bool),
		threadToAgentID:       make(map[string]string),
		agentPathToAgentID:    make(map[string]string),
		agentStartedAt:        make(map[string]int64),
		subagentOutputs:       make(map[string]string),
		cb:                    Callbacks{OnEvent: func(ev Event) { events = append(events, ev) }},
	}
	wc.handleNotification("item/started", []byte(`{"threadId":"thr_root","turnId":"trn_r","item":{"id":"call_mv2_1","type":"collabAgentToolCall","tool":"","agentPath":"/root/summarize_clamp","receiverThreadIds":[]}}`))
	wc.handleNotification("item/completed", []byte(`{"threadId":"thr_root","turnId":"trn_r","item":{"id":"call_mv2_1","type":"collabAgentToolCall","tool":"","status":"completed","agentPath":"/root/summarize_clamp","receiverThreadIds":[]}}`))
	wc.handleNotification("item/agentMessage/delta", []byte(`{"threadId":"01a2c082-53a3-child","turnId":"trn_c","delta":"Clamped summary ok"}`))
	wc.handleNotification("turn/completed", []byte(`{"threadId":"01a2c082-53a3-child","turnId":"trn_c","turn":{"id":"trn_c","status":"completed"}}`))
	wc.handleNotification("item/started", []byte(`{"threadId":"thr_root","turnId":"trn_r","item":{"id":"subagent-completed-trn_c","type":"collabAgentToolCall","agentPath":"/root/summarize_clamp"}}`))
	wc.handleNotification("item/completed", []byte(`{"threadId":"thr_root","turnId":"trn_r","item":{"id":"subagent-completed-trn_c","type":"collabAgentToolCall","status":"completed","agentPath":"/root/summarize_clamp"}}`))

	ids := make(map[string]int)
	var completedCount int
	var finalName, finalOut string
	var finalStarted, finalCompleted, finalUpdated int64
	for _, ev := range events {
		if !strings.HasPrefix(ev.Type, "agent.") {
			continue
		}
		aid, _ := ev.Payload["agent_id"].(string)
		ids[aid]++
		if n, _ := ev.Payload["name"].(string); n != "" {
			finalName = n
		}
		if o, _ := ev.Payload["output_preview"].(string); o != "" {
			finalOut = o
		}
		if ev.Type == protocol.EventAgentCompleted {
			completedCount++
			if v, ok := ev.Payload["started_at"].(int64); ok {
				finalStarted = v
			}
			if v, ok := ev.Payload["completed_at"].(int64); ok {
				finalCompleted = v
			}
			if v, ok := ev.Payload["updated_at"].(int64); ok {
				finalUpdated = v
			}
		}
	}
	if len(ids) != 1 || ids["collab:root/summarize_clamp"] == 0 || completedCount != 1 ||
		finalName != "summarize_clamp" || finalOut != "Clamped summary ok" ||
		finalCompleted < finalStarted || finalUpdated < finalCompleted {
		t.Fatalf("unexpected multi_agent_v2 reconciliation: ids=%v completed=%d name=%q out=%q ts=(%d,%d,%d) events=%+v",
			ids, completedCount, finalName, finalOut, finalStarted, finalCompleted, finalUpdated, events)
	}

	// Verify singular thread ID keys in extractReceiverThreadIDs.
	for _, key := range []string{"receiverThreadId", "receiver_thread_id", "threadId", "thread_id", "agentThreadId", "agent_thread_id"} {
		if got := extractReceiverThreadIDs(map[string]any{key: "thr_x"}); !reflect.DeepEqual(got, []string{"thr_x"}) {
			t.Fatalf("extractReceiverThreadIDs(%s) = %v, want [thr_x]", key, got)
		}
	}

	// 4. diff_preview strips leading slashes (no a//tmp/ or b//tmp/), preserving /dev/null.
	_, preview, _ := summarizeFileChange(map[string]any{
		"changes": []any{map[string]any{"path": "/tmp/foo", "diff": "@@ -1 +1 @@\n-a\n+b\n"}},
	}, nil)
	if strings.Contains(preview, "a//") || strings.Contains(preview, "b//") ||
		!strings.Contains(preview, "--- a/tmp/foo\n+++ b/tmp/foo\n") {
		t.Fatalf("unexpected summarizeFileChange preview: %q", preview)
	}
	synthMod := synthesizeGitDiffHeaders("--- /tmp/foo\n+++ /tmp/foo\n@@ -1 +1 @@\n-a\n+b\n")
	if strings.Contains(synthMod, "a//") || strings.Contains(synthMod, "b//") ||
		!strings.Contains(synthMod, "diff --git a/tmp/foo b/tmp/foo\n--- a/tmp/foo\n+++ b/tmp/foo\n") {
		t.Fatalf("unexpected synthesizeGitDiffHeaders mod: %q", synthMod)
	}
	synthAdd := synthesizeGitDiffHeaders("--- /dev/null\n+++ /tmp/bar\n@@ -0,0 +1 @@\n+hi\n")
	if !strings.Contains(synthAdd, "--- /dev/null\n") || !strings.Contains(synthAdd, "+++ b/tmp/bar\n") || strings.Contains(synthAdd, "b//") {
		t.Fatalf("unexpected synthesizeGitDiffHeaders add: %q", synthAdd)
	}
}
