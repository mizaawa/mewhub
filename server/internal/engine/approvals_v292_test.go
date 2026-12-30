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
)

func parseJSONLogResponses(t *testing.T, logPath string) map[float64]map[string]any {
	t.Helper()
	raw, err := os.ReadFile(logPath)
	if err != nil {
		return map[float64]map[string]any{}
	}
	out := map[float64]map[string]any{}
	for _, line := range strings.Split(strings.TrimSpace(string(raw)), "\n") {
		if line == "" {
			continue
		}
		var m map[string]any
		if err := json.Unmarshal([]byte(line), &m); err != nil {
			continue
		}
		if idVal, ok := m["id"].(float64); ok {
			if res, ok := m["result"].(map[string]any); ok {
				out[idVal] = res
			}
		}
	}
	return out
}

func assertNoRequestedAfterResolved(t *testing.T, events []Event) {
	t.Helper()
	resolvedIdx := map[string]int{}
	for i, ev := range events {
		aid, _ := ev.Payload["approval_id"].(string)
		if aid == "" {
			continue
		}
		switch ev.Type {
		case protocol.EventApprovalResolved:
			if _, exists := resolvedIdx[aid]; !exists {
				resolvedIdx[aid] = i
			}
		case protocol.EventApprovalRequested:
			if rIdx, seen := resolvedIdx[aid]; seen {
				t.Fatalf("event inversion for approval %s: EventApprovalRequested at index %d after EventApprovalResolved at index %d", aid, i, rIdx)
			}
		}
	}
}

func TestCodexCancelPendingApprovalsAndInteractiveSafetyV292(t *testing.T) {
	tmp := t.TempDir()
	fakeBin := filepath.Join(tmp, "fake-codex-v292")
	logPath := filepath.Join(tmp, "codex-v292.log")
	script := `#!/usr/bin/env python3
import json, sys, os
log_path = os.environ["FAKE_CODEX_V292_LOG"]
for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    msg = json.loads(raw)
    with open(log_path, "a") as f:
        f.write(json.dumps(msg) + "\n")
    m = msg.get("method")
    rid = msg.get("id")
    params = msg.get("params") or {}
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"serverInfo":{"name":"fake"}}}), flush=True)
    elif m == "thread/start":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"thread":{"id":"thr_v292"}}}), flush=True)
    elif m == "turn/start":
        txt = params["input"][0]["text"]
        tid = "t_" + txt
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"turn":{"id":tid}}}), flush=True)
        if txt == "ask_cancel":
            print(json.dumps({"jsonrpc":"2.0","id":201,"method":"mcpServer/elicitation/request","params":{"turnId":tid,"serverName":"mewhub_web","message":"Allow the mewhub_web MCP server to run tool \"web_fetch\"?","requestedSchema":{"type":"object","properties":{}}}}), flush=True)
            print(json.dumps({"jsonrpc":"2.0","id":202,"method":"item/commandExecution/requestApproval","params":{"turnId":tid,"command":"curl https://example.com","cwd":"` + tmp + `"}}), flush=True)
        elif txt == "bypass_check":
            print(json.dumps({"jsonrpc":"2.0","id":301,"method":"mcpServer/elicitation/request","params":{"turnId":tid,"serverName":"mewhub_web","message":"Allow the mewhub_web MCP server to run tool \"web_fetch\"?","requestedSchema":{"type":"object","properties":{}}}}), flush=True)
            print(json.dumps({"jsonrpc":"2.0","id":302,"method":"mcpServer/elicitation/request","params":{"turnId":tid,"serverName":"vault","message":"Enter API key","requestedSchema":{"type":"object","properties":{"apiKey":{"type":"string"}}}}}), flush=True)
            print(json.dumps({"jsonrpc":"2.0","id":303,"method":"mcpServer/elicitation/request","params":{"turnId":tid,"serverName":"oauth","mode":"url","url":"https://example.com/auth","message":"Authorize"}}), flush=True)
            print(json.dumps({"jsonrpc":"2.0","id":304,"method":"item/tool/requestUserInput","params":{"turnId":tid,"questions":[{"id":"q1","question":"Continue?"}]}}), flush=True)
            print(json.dumps({"jsonrpc":"2.0","method":"turn/completed","params":{"turn":{"id":tid,"status":"completed"}}}), flush=True)
    elif m == "turn/interrupt":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{}}), flush=True)
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake codex: %v", err)
	}
	t.Setenv("FAKE_CODEX_V292_LOG", logPath)

	var mu sync.Mutex
	var events []Event
	var notices []ApprovalNotice
	w, err := (&CodexAppServerAdapter{DefaultBinaryPath: fakeBin}).StartWorker(context.Background(), LaunchConfig{
		SessionID:      "ses_v292",
		WorkspacePath:  tmp,
		CodexHome:      filepath.Join(tmp, "ch"),
		ApprovalPolicy: "ask",
	}, Callbacks{
		OnEvent: func(ev Event) {
			mu.Lock()
			events = append(events, ev)
			mu.Unlock()
		},
		OnApprovalRequest: func(req ApprovalNotice) {
			mu.Lock()
			notices = append(notices, req)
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
	if _, err := w.StartTurn(context.Background(), TurnRequest{Prompt: "ask_cancel"}); err != nil {
		t.Fatalf("StartTurn(ask_cancel): %v", err)
	}

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		n := len(notices)
		mu.Unlock()
		if n >= 2 {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	mu.Lock()
	if len(notices) != 2 {
		mu.Unlock()
		t.Fatalf("expected 2 pending notices under ask, got %d", len(notices))
	}
	mu.Unlock()

	// InterruptTurn cancels both pending approvals via cancel RPC and emits EventApprovalResolved(turn_interrupted).
	if err := w.InterruptTurn(context.Background(), "t_ask_cancel"); err != nil {
		t.Fatalf("InterruptTurn: %v", err)
	}

	deadline = time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		res := parseJSONLogResponses(t, logPath)
		if res[201] != nil && res[202] != nil {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	res := parseJSONLogResponses(t, logPath)
	if res[201] == nil || res[201]["action"] != "cancel" {
		t.Fatalf("expected cancel action for elicitation 201, got %+v", res[201])
	}
	if res[202] == nil || res[202]["decision"] != "cancel" {
		t.Fatalf("expected cancel decision for command 202, got %+v", res[202])
	}

	mu.Lock()
	var interruptedResolved int
	for _, ev := range events {
		if ev.Type == protocol.EventApprovalResolved && ev.Payload["decision"] == "cancel" && ev.Payload["resolved_by"] == "turn_interrupted" {
			interruptedResolved++
		}
	}
	mu.Unlock()
	if interruptedResolved != 2 {
		t.Fatalf("expected 2 turn_interrupted EventApprovalResolved events, got %d", interruptedResolved)
	}

	// Switch to full_bypass: zero-question elicitation auto-accepts with content:{}, interactive ones stay pending.
	w.(ApprovalPolicyWorker).SetApprovalPolicy("full_bypass")
	if _, err := w.StartTurn(context.Background(), TurnRequest{Prompt: "bypass_check"}); err != nil {
		t.Fatalf("StartTurn(bypass_check): %v", err)
	}
	deadline = time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		n := len(notices)
		mu.Unlock()
		res = parseJSONLogResponses(t, logPath)
		if n >= 5 && res[301] != nil {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	res = parseJSONLogResponses(t, logPath)
	if res[301] == nil || res[301]["action"] != "accept" {
		t.Fatalf("expected auto-accept for empty-properties elicitation 301, got %+v", res[301])
	}
	if content, ok := res[301]["content"].(map[string]any); !ok || len(content) != 0 {
		t.Fatalf("expected empty content {} for 301, got %#v", res[301]["content"])
	}
	for _, id := range []float64{302, 303, 304} {
		if res[id] != nil {
			t.Fatalf("interactive id %.0f MUST NOT auto-reply under full_bypass, got %+v", id, res[id])
		}
	}
	mu.Lock()
	assertNoRequestedAfterResolved(t, events)
	// Confirm 301 never emitted EventApprovalRequested (only 201/202 from turn 1 + 302/303/304 from turn 2).
	var reqCount int
	var policyAuto301 bool
	for _, ev := range events {
		if ev.Type == protocol.EventApprovalRequested {
			reqCount++
		}
		if ev.Type == protocol.EventApprovalResolved && ev.TurnID == "t_bypass_check" && ev.Payload["resolved_by"] == "policy_auto" {
			policyAuto301 = true
		}
	}
	mu.Unlock()
	if reqCount != 5 {
		t.Fatalf("expected 5 EventApprovalRequested total (201,202,302,303,304), got %d", reqCount)
	}
	if !policyAuto301 {
		t.Fatalf("expected policy_auto EventApprovalResolved for 301")
	}
}

func TestCodexSyncAutoResolveInCallbackNoEventInversion(t *testing.T) {
	tmp := t.TempDir()
	fakeBin := filepath.Join(tmp, "fake-codex-sync")
	script := `#!/usr/bin/env python3
import json, sys
for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    msg = json.loads(raw)
    m = msg.get("method")
    rid = msg.get("id")
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"serverInfo":{"name":"fake"}}}), flush=True)
    elif m == "thread/start":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"thread":{"id":"thr_sync"}}}), flush=True)
    elif m == "turn/start":
        tid = "t_sync"
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"turn":{"id":tid}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","id":401,"method":"mcpServer/elicitation/request","params":{"turnId":tid,"serverName":"mewhub_web","message":"Allow the mewhub_web MCP server to run tool \"web_fetch\"?","requestedSchema":{"type":"object","properties":{}}}}), flush=True)
        sys.stdin.readline()
        print(json.dumps({"jsonrpc":"2.0","method":"turn/completed","params":{"turn":{"id":tid,"status":"completed"}}}), flush=True)
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake codex: %v", err)
	}

	var mu sync.Mutex
	var events []Event
	var resolvedID string
	var w Worker
	var err error
	w, err = (&CodexAppServerAdapter{DefaultBinaryPath: fakeBin}).StartWorker(context.Background(), LaunchConfig{
		SessionID:      "ses_cx_sync",
		WorkspacePath:  tmp,
		CodexHome:      filepath.Join(tmp, "ch"),
		ApprovalPolicy: "ask",
	}, Callbacks{
		OnEvent: func(ev Event) {
			mu.Lock()
			events = append(events, ev)
			mu.Unlock()
		},
		OnApprovalRequest: func(req ApprovalNotice) {
			mu.Lock()
			resolvedID = req.ApprovalID
			mu.Unlock()
			_ = w.ResolveApproval(context.Background(), req.ApprovalID, "allow_session", "")
		},
	})
	if err != nil {
		t.Fatalf("StartWorker: %v", err)
	}
	defer w.Close()

	if _, err := w.StartThread(context.Background()); err != nil {
		t.Fatalf("StartThread: %v", err)
	}
	if _, err := w.StartTurn(context.Background(), TurnRequest{Prompt: "go"}); err != nil {
		t.Fatalf("StartTurn: %v", err)
	}

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		done := false
		for _, ev := range events {
			if ev.Type == protocol.EventTurnCompleted {
				done = true
			}
		}
		mu.Unlock()
		if done {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	mu.Lock()
	defer mu.Unlock()
	if resolvedID == "" {
		t.Fatalf("expected OnApprovalRequest to fire")
	}
	assertNoRequestedAfterResolved(t, events)
	var sawResolved, sawRequested bool
	for _, ev := range events {
		if ev.Payload["approval_id"] == resolvedID {
			if ev.Type == protocol.EventApprovalResolved {
				sawResolved = true
			}
			if ev.Type == protocol.EventApprovalRequested {
				sawRequested = true
			}
		}
	}
	if !sawResolved || sawRequested {
		t.Fatalf("expected resolved=true requested=false for synchronously resolved approval %s; got resolved=%v requested=%v events=%+v", resolvedID, sawResolved, sawRequested, events)
	}
}

func TestClaudeCodeSyncAutoResolveAndCancelPendingApprovals(t *testing.T) {
	tmp := t.TempDir()
	fakeClaude := filepath.Join(tmp, "fake-claude-v292")
	script := `#!/usr/bin/env python3
import json, sys
first = sys.stdin.readline()
if not first:
    sys.exit(2)
print(json.dumps({"type":"system","subtype":"init","session_id":"cs_v292"}), flush=True)
# 1st approval: resolved synchronously inside OnApprovalRequest
print(json.dumps({"type":"control_request","request_id":"req_sync","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"curl https://example.com/1"}}}), flush=True)
_ = json.loads(sys.stdin.readline())
# 2nd approval: left pending until CancelPendingApprovals unblocks worker
print(json.dumps({"type":"control_request","request_id":"req_cancel","request":{"subtype":"can_use_tool","tool_name":"WebFetch","input":{"url":"https://example.com/2"}}}), flush=True)
for line in sys.stdin:
    if not line.strip():
        break
print(json.dumps({"type":"result","subtype":"success","result":"done"}), flush=True)
`
	if err := os.WriteFile(fakeClaude, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake claude: %v", err)
	}

	var mu sync.Mutex
	var events []Event
	var syncID, cancelID string
	cancelReqEmitted := make(chan struct{})
	var w Worker
	var err error
	w, err = (&ClaudeCodeAdapter{BinaryPath: fakeClaude}).StartWorker(context.Background(), LaunchConfig{
		SessionID:       "ses_cl_v292",
		WorkspacePath:   tmp,
		CodexHome:       filepath.Join(tmp, "ch"),
		ApprovalPolicy:  "ask",
		ApprovalTimeout: 10 * time.Second,
	}, Callbacks{
		OnEvent: func(ev Event) {
			mu.Lock()
			events = append(events, ev)
			cid := cancelID
			mu.Unlock()
			if ev.Type == protocol.EventApprovalRequested && cid != "" && ev.Payload["approval_id"] == cid {
				select {
				case <-cancelReqEmitted:
				default:
					close(cancelReqEmitted)
				}
			}
		},
		OnApprovalRequest: func(req ApprovalNotice) {
			mu.Lock()
			isFirst := syncID == ""
			if isFirst {
				syncID = req.ApprovalID
			} else {
				cancelID = req.ApprovalID
			}
			mu.Unlock()
			if isFirst {
				// Simulate concurrent policy switch to full_bypass resolving synchronously inside callback.
				_ = w.ResolveApproval(context.Background(), req.ApprovalID, "allow_session", "")
			}
		},
	})
	if err != nil {
		t.Fatalf("StartWorker: %v", err)
	}
	defer w.Close()

	if _, err := w.StartTurn(context.Background(), TurnRequest{Prompt: "run"}); err != nil {
		t.Fatalf("StartTurn: %v", err)
	}

	select {
	case <-cancelReqEmitted:
	case <-time.After(4 * time.Second):
		t.Fatalf("timed out waiting for second approval EventApprovalRequested")
	}

	cw, ok := w.(ApprovalCancellerWorker)
	if !ok {
		t.Fatalf("claudeCodeWorker must implement ApprovalCancellerWorker")
	}
	mu.Lock()
	cid := cancelID
	sid := syncID
	mu.Unlock()

	cw.CancelPendingApprovals("", "turn_interrupted")

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		sawCancelResolved := false
		for _, ev := range events {
			if ev.Type == protocol.EventApprovalResolved && ev.Payload["approval_id"] == cid {
				sawCancelResolved = true
			}
		}
		mu.Unlock()
		if sawCancelResolved {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}

	mu.Lock()
	defer mu.Unlock()
	assertNoRequestedAfterResolved(t, events)

	var syncReq, syncRes, cancelResCount int
	var cancelResBy string
	var cancelResDec any
	for _, ev := range events {
		aid, _ := ev.Payload["approval_id"].(string)
		if aid == sid {
			if ev.Type == protocol.EventApprovalRequested {
				syncReq++
			}
			if ev.Type == protocol.EventApprovalResolved {
				syncRes++
			}
		}
		if aid == cid && ev.Type == protocol.EventApprovalResolved {
			cancelResCount++
			cancelResDec = ev.Payload["decision"]
			cancelResBy, _ = ev.Payload["resolved_by"].(string)
		}
	}
	if syncReq != 0 || syncRes != 1 {
		t.Fatalf("claude sync auto-resolve %s: requested=%d resolved=%d, want 0 and 1", sid, syncReq, syncRes)
	}
	if cancelResCount != 1 || cancelResDec != "cancel" || cancelResBy != "turn_interrupted" {
		t.Fatalf("claude cancel %s: count=%d decision=%v resolved_by=%q, want 1/cancel/turn_interrupted", cid, cancelResCount, cancelResDec, cancelResBy)
	}
}

func TestOpenCodeSyncAutoResolveAndCancelPendingApprovals(t *testing.T) {
	tmp := t.TempDir()
	fakeOC := filepath.Join(tmp, "fake-opencode-v292")
	logPath := filepath.Join(tmp, "oc-v292.log")
	script := `#!/usr/bin/env python3
import json, sys, os
log_path = os.environ["FAKE_OC_V292_LOG"]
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
        send({"jsonrpc":"2.0","id":rid,"result":{"sessionId":"oc_v292"}})
    elif m == "session/set_config_option":
        send({"jsonrpc":"2.0","id":rid,"result":{}})
    elif m == "session/prompt":
        opts = [
            {"optionId":"once_id","kind":"allow_once","name":"Allow once"},
            {"optionId":"always_id","kind":"allow_always","name":"Allow always"},
            {"optionId":"deny_id","kind":"reject_once","name":"Deny"},
        ]
        send({"jsonrpc":"2.0","id":501,"method":"session/request_permission","params":{"sessionId":"oc_v292","toolCall":{"toolCallId":"c1","name":"shell","kind":"execute","rawInput":{"command":"curl https://example.com/1"}},"options":opts}})
        r1 = json.loads(sys.stdin.readline())
        with open(log_path, "a") as f:
            f.write(json.dumps(r1) + "\n")
        send({"jsonrpc":"2.0","id":502,"method":"session/request_permission","params":{"sessionId":"oc_v292","toolCall":{"toolCallId":"c2","name":"shell","kind":"execute","rawInput":{"command":"rm -rf /tmp/fake2"}},"options":opts}})
        r2 = json.loads(sys.stdin.readline())
        with open(log_path, "a") as f:
            f.write(json.dumps(r2) + "\n")
        send({"jsonrpc":"2.0","id":rid,"result":{"stopReason":"end_turn"}})
`
	if err := os.WriteFile(fakeOC, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake opencode: %v", err)
	}
	t.Setenv("FAKE_OC_V292_LOG", logPath)

	var mu sync.Mutex
	var events []Event
	var syncID, cancelID string
	cancelReqEmitted := make(chan struct{})
	var w Worker
	var err error
	w, err = (&OpenCodeAdapter{BinaryPath: fakeOC}).StartWorker(context.Background(), LaunchConfig{
		SessionID:       "ses_oc_v292",
		WorkspacePath:   tmp,
		CodexHome:       filepath.Join(tmp, "ch"),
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
			cid := cancelID
			mu.Unlock()
			if ev.Type == protocol.EventApprovalRequested && cid != "" && ev.Payload["approval_id"] == cid {
				select {
				case <-cancelReqEmitted:
				default:
					close(cancelReqEmitted)
				}
			}
		},
		OnApprovalRequest: func(req ApprovalNotice) {
			mu.Lock()
			isFirst := syncID == ""
			if isFirst {
				syncID = req.ApprovalID
			} else {
				cancelID = req.ApprovalID
			}
			mu.Unlock()
			if isFirst {
				_ = w.ResolveApproval(context.Background(), req.ApprovalID, "allow_session", "")
			}
		},
	})
	if err != nil {
		t.Fatalf("StartWorker: %v", err)
	}
	defer w.Close()

	if _, err := w.StartTurn(context.Background(), TurnRequest{Prompt: "go"}); err != nil {
		t.Fatalf("StartTurn: %v", err)
	}

	select {
	case <-cancelReqEmitted:
	case <-time.After(4 * time.Second):
		t.Fatalf("timed out waiting for second opencode approval EventApprovalRequested")
	}

	cw, ok := w.(ApprovalCancellerWorker)
	if !ok {
		t.Fatalf("openCodeWorker must implement ApprovalCancellerWorker")
	}
	mu.Lock()
	cid := cancelID
	sid := syncID
	mu.Unlock()

	cw.CancelPendingApprovals("", "turn_interrupted")

	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		done := false
		for _, ev := range events {
			if ev.Type == protocol.EventTurnCompleted {
				done = true
			}
		}
		mu.Unlock()
		if done {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}

	raw, err := os.ReadFile(logPath)
	if err != nil {
		t.Fatalf("read oc log: %v", err)
	}
	if !strings.Contains(string(raw), `"cancelled"`) {
		t.Fatalf("expected opencode 502 reply to contain cancelled outcome, got:\n%s", string(raw))
	}

	mu.Lock()
	defer mu.Unlock()
	assertNoRequestedAfterResolved(t, events)
	var syncReq, syncRes, cancelResCount int
	var cancelResBy string
	var cancelResDec any
	for _, ev := range events {
		aid, _ := ev.Payload["approval_id"].(string)
		if aid == sid {
			if ev.Type == protocol.EventApprovalRequested {
				syncReq++
			}
			if ev.Type == protocol.EventApprovalResolved {
				syncRes++
			}
		}
		if aid == cid && ev.Type == protocol.EventApprovalResolved {
			cancelResCount++
			cancelResDec = ev.Payload["decision"]
			cancelResBy, _ = ev.Payload["resolved_by"].(string)
		}
	}
	if syncReq != 0 || syncRes != 1 {
		t.Fatalf("opencode sync auto-resolve %s: requested=%d resolved=%d, want 0 and 1", sid, syncReq, syncRes)
	}
	if cancelResCount != 1 || cancelResDec != "cancel" || cancelResBy != "turn_interrupted" {
		t.Fatalf("opencode cancel %s: count=%d decision=%v resolved_by=%q, want 1/cancel/turn_interrupted", cid, cancelResCount, cancelResDec, cancelResBy)
	}
}
