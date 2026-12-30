package httpapi

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/mizaawa/mewhub/server/internal/engine"
	"github.com/mizaawa/mewhub/server/internal/protocol"
)

func parseRPCLogResponses(t *testing.T, logPath string) map[float64]map[string]any {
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

func envPayload(ev protocol.EventEnvelope) map[string]any {
	if len(ev.Payload) == 0 {
		return map[string]any{}
	}
	var m map[string]any
	if err := json.Unmarshal(ev.Payload, &m); err != nil {
		return map[string]any{}
	}
	return m
}

func assertNoEventInversion(t *testing.T, evs []protocol.EventEnvelope) {
	t.Helper()
	resolvedSeq := map[string]int64{}
	for _, ev := range evs {
		p := envPayload(ev)
		aid, _ := p["approval_id"].(string)
		if aid == "" {
			continue
		}
		switch ev.Type {
		case protocol.EventApprovalResolved:
			if _, exists := resolvedSeq[aid]; !exists {
				resolvedSeq[aid] = ev.Seq
			}
		case protocol.EventApprovalRequested:
			if rSeq, seen := resolvedSeq[aid]; seen {
				t.Fatalf("event inversion for %s: approval.requested seq=%d after approval.resolved seq=%d", aid, ev.Seq, rSeq)
			}
		}
	}
}

func TestCodexMCPElicitationLiveFullBypassSwitch3Pending(t *testing.T) {
	tmp := t.TempDir()
	fakeBin := filepath.Join(tmp, "fake-codex-httpapi")
	logPath := filepath.Join(tmp, "codex-httpapi.log")
	doneFlag := filepath.Join(tmp, "complete.flag")
	script := `#!/usr/bin/env python3
import json, sys, os, time, threading
log_path = os.environ["FAKE_CODEX_HTTPAPI_LOG"]
done_flag = os.environ["FAKE_CODEX_DONE_FLAG"]
resolved_initial = set()
sent_fourth = False
def complete_when_ready():
    while not os.path.exists(done_flag):
        time.sleep(0.01)
    print(json.dumps({"jsonrpc":"2.0","method":"turn/completed","params":{"turn":{"id":"t_live_3","status":"completed"}}}), flush=True)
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
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"thread":{"id":"thr_live_3"}}}), flush=True)
    elif m == "turn/start":
        tid = "t_live_3"
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"turn":{"id":tid}}}), flush=True)
        for i in (101, 102, 103):
            print(json.dumps({
                "jsonrpc": "2.0",
                "id": i,
                "method": "mcpServer/elicitation/request",
                "params": {
                    "turnId": tid,
                    "serverName": "mewhub_web",
                    "message": "Allow the mewhub_web MCP server to run tool \"web_fetch\"?",
                    "requestedSchema": {"type": "object", "properties": {}}
                }
            }), flush=True)
    elif m is None and rid in (101, 102, 103):
        resolved_initial.add(rid)
        if len(resolved_initial) == 3 and not sent_fourth:
            sent_fourth = True
            print(json.dumps({
                "jsonrpc": "2.0",
                "id": 104,
                "method": "mcpServer/elicitation/request",
                "params": {
                    "turnId": "t_live_3",
                    "serverName": "mewhub_web",
                    "message": "Allow the mewhub_web MCP server to run tool \"web_fetch\"?",
                    "requestedSchema": {"type": "object", "properties": {}}
                }
            }), flush=True)
    elif m is None and rid == 104:
        threading.Thread(target=complete_when_ready, daemon=True).start()
    elif m == "turn/interrupt":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{}}), flush=True)
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake codex: %v", err)
	}
	t.Setenv("FAKE_CODEX_HTTPAPI_LOG", logPath)
	t.Setenv("FAKE_CODEX_DONE_FLAG", doneFlag)

	ad := &engine.CodexAppServerAdapter{DefaultBinaryPath: fakeBin}
	env := newQueueTestEnv(t, ad)
	defer env.cleanup()

	sess, err := env.srv.createSessionWithOpts("ws_q", "Live Bypass 3", engine.EngineCodexAppServer, "", "ask", "high", "standard", false)
	if err != nil {
		t.Fatalf("createSessionWithOpts: %v", err)
	}

	rStart := env.doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/turns", []byte(`{"prompt":"fetch 3 pages"}`))
	if rStart.StatusCode != http.StatusAccepted {
		t.Fatalf("start turn HTTP %d", rStart.StatusCode)
	}
	_ = decodeJSONBody(t, rStart)

	waitForCondition(t, 4*time.Second, "3 pending L2 MCP approvals and events", func() bool {
		pending, err := env.store.ListPendingApprovals(sess.SessionID)
		if err != nil {
			return false
		}
		count := 0
		for _, pa := range pending {
			if pa.Status == "pending" && pa.RiskLevel == "L2" {
				count++
			}
		}
		if count != 3 {
			return false
		}
		evs, _ := env.store.ListEventsAfter(sess.SessionID, 0, 200)
		evCount := 0
		for _, ev := range evs {
			if ev.Type == protocol.EventApprovalRequested && envPayload(ev)["risk_level"] == "L2" {
				evCount++
			}
		}
		return evCount == 3
	})

	evsBefore, _ := env.store.ListEventsAfter(sess.SessionID, 0, 200)
	reqBefore := 0
	for _, ev := range evsBefore {
		if ev.Type == protocol.EventApprovalRequested && envPayload(ev)["risk_level"] == "L2" {
			reqBefore++
		}
	}
	if reqBefore != 3 {
		t.Fatalf("expected 3 L2 EventApprovalRequested before bypass switch, got %d", reqBefore)
	}
	curBefore, _ := env.store.GetSession(sess.SessionID)
	if curBefore.State != protocol.SessionStateWaitingApproval {
		t.Fatalf("expected state=waiting_approval before bypass switch, got %q", curBefore.State)
	}

	// Switch live to full_bypass while all 3 are pending.
	rPatch := env.doAuthed(http.MethodPatch, "/api/v1/sessions/"+sess.SessionID, []byte(`{"approval_policy":"full_bypass"}`))
	if rPatch.StatusCode != http.StatusOK {
		t.Fatalf("PATCH full_bypass HTTP %d", rPatch.StatusCode)
	}
	patchBody := decodeJSONBody(t, rPatch)
	if patchBody["approval_policy"] != "full_bypass" {
		t.Fatalf("expected full_bypass in response, got %v", patchBody["approval_policy"])
	}
	if patchBody["state"] != protocol.SessionStateRunning {
		t.Fatalf("expected session state to return to running after releasing all 3 pending approvals, got %v", patchBody["state"])
	}
	if err := os.WriteFile(doneFlag, []byte("ok"), 0o600); err != nil {
		t.Fatalf("write doneFlag: %v", err)
	}

	// Wait for the 4th elicitation (sent in the same turn) to auto-approve and complete the turn.
	waitForCondition(t, 4*time.Second, "all 4 elicitations accepted and turn completed", func() bool {
		res := parseRPCLogResponses(t, logPath)
		if res[101] == nil || res[102] == nil || res[103] == nil || res[104] == nil {
			return false
		}
		evs, _ := env.store.ListEventsAfter(sess.SessionID, 0, 200)
		for _, ev := range evs {
			if ev.Type == protocol.EventTurnCompleted {
				return true
			}
		}
		return false
	})

	pendingAfter, _ := env.store.ListPendingApprovals(sess.SessionID)
	for _, pa := range pendingAfter {
		if pa.Status == "pending" {
			t.Fatalf("expected 0 pending approvals after full_bypass switch, found %+v", pa)
		}
	}

	res := parseRPCLogResponses(t, logPath)
	for _, id := range []float64{101, 102, 103, 104} {
		r := res[id]
		if r == nil || r["action"] != "accept" {
			t.Fatalf("expected id %.0f accepted, got %+v", id, r)
		}
		if c, ok := r["content"].(map[string]any); !ok || len(c) != 0 {
			t.Fatalf("expected id %.0f content={}, got %#v", id, r["content"])
		}
	}

	evsAfter, _ := env.store.ListEventsAfter(sess.SessionID, 0, 200)
	assertNoEventInversion(t, evsAfter)

	var reqAfterTotal, autoPolicyCount, allowSessionResolvedCount int
	var sawRunningAfterWaiting bool
	sawWaiting := false
	for _, ev := range evsAfter {
		p := envPayload(ev)
		if ev.Type == protocol.EventApprovalRequested {
			reqAfterTotal++
		}
		if ev.Type == protocol.EventApprovalResolved {
			if p["decision"] == "allow_session" {
				allowSessionResolvedCount++
			}
			if p["resolved_by"] == "policy_auto" {
				autoPolicyCount++
			}
		}
		if ev.Type == protocol.EventSessionStateChanged {
			st, _ := p["state"].(string)
			if st == protocol.SessionStateWaitingApproval {
				sawWaiting = true
			} else if sawWaiting && st == protocol.SessionStateRunning {
				sawRunningAfterWaiting = true
			}
		}
	}
	if reqAfterTotal != 3 {
		t.Fatalf("expected 4th elicitation to emit ZERO EventApprovalRequested (total still 3), got %d", reqAfterTotal)
	}
	if allowSessionResolvedCount != 4 {
		t.Fatalf("expected 4 allow_session EventApprovalResolved events (3 released + 4th auto), got %d", allowSessionResolvedCount)
	}
	if autoPolicyCount < 1 {
		t.Fatalf("expected policy_auto EventApprovalResolved for 4th elicitation, got %d", autoPolicyCount)
	}
	if len(pendingAfter) != 0 {
		t.Fatalf("expected 0 pending approvals after full_bypass switch, got %+v", pendingAfter)
	}
	if !sawRunningAfterWaiting {
		t.Fatalf("expected session.state_changed transition waiting_approval -> running")
	}
}

func TestInteractiveElicitationAndRequestUserInputSafetyUnderFullBypass(t *testing.T) {
	tmp := t.TempDir()
	fakeBin := filepath.Join(tmp, "fake-codex-safety")
	logPath := filepath.Join(tmp, "codex-safety.log")
	script := `#!/usr/bin/env python3
import json, sys, os
log_path = os.environ["FAKE_CODEX_SAFETY_LOG"]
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
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"thread":{"id":"thr_safety"}}}), flush=True)
    elif m == "turn/start":
        tid = "t_safety"
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"turn":{"id":tid}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","id":201,"method":"mcpServer/elicitation/request","params":{"turnId":tid,"serverName":"vault","message":"Enter key","requestedSchema":{"type":"object","properties":{"apiKey":{"type":"string"}}}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","id":202,"method":"mcpServer/elicitation/request","params":{"turnId":tid,"serverName":"oauth","mode":"url","url":"https://example.com/auth","message":"Authorize"}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","id":203,"method":"item/tool/requestUserInput","params":{"turnId":tid,"questions":[{"id":"q1","question":"Pick one"}]}}), flush=True)
    elif m == "turn/interrupt":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{}}), flush=True)
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake codex: %v", err)
	}
	t.Setenv("FAKE_CODEX_SAFETY_LOG", logPath)

	env := newQueueTestEnv(t, &engine.CodexAppServerAdapter{DefaultBinaryPath: fakeBin})
	defer env.cleanup()

	sess, err := env.srv.createSessionWithOpts("ws_q", "Safety Full Bypass", engine.EngineCodexAppServer, "", "full_bypass", "high", "standard", false)
	if err != nil {
		t.Fatalf("createSessionWithOpts: %v", err)
	}

	rStart := env.doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/turns", []byte(`{"prompt":"check safety"}`))
	if rStart.StatusCode != http.StatusAccepted {
		t.Fatalf("start turn HTTP %d", rStart.StatusCode)
	}
	_ = decodeJSONBody(t, rStart)

	waitForCondition(t, 4*time.Second, "all 3 interactive prompts stored pending under full_bypass", func() bool {
		pending, err := env.store.ListPendingApprovals(sess.SessionID)
		if err != nil {
			return false
		}
		count := 0
		for _, pa := range pending {
			if pa.Status == "pending" {
				count++
			}
		}
		return count == 3
	})

	// Give any errant auto-response a moment to show up.
	time.Sleep(150 * time.Millisecond)
	res := parseRPCLogResponses(t, logPath)
	for _, id := range []float64{201, 202, 203} {
		if res[id] != nil {
			t.Fatalf("interactive request %.0f MUST NOT auto-approve under full_bypass; got %+v", id, res[id])
		}
	}
}

func TestPendingURLElicitationSurvivesLiveFullBypassSwitch(t *testing.T) {
	tmp := t.TempDir()
	fakeBin := filepath.Join(tmp, "fake-codex-url")
	logPath := filepath.Join(tmp, "codex-url.log")
	script := `#!/usr/bin/env python3
import json, sys, os
log_path = os.environ["FAKE_CODEX_URL_LOG"]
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
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"thread":{"id":"thr_url"}}}), flush=True)
    elif m == "turn/start":
        tid = "t_url"
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"turn":{"id":tid}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","id":210,"method":"mcpServer/elicitation/request","params":{"turnId":tid,"serverName":"oauth","mode":"url","url":"https://example.com/auth","message":"Authorize"}}), flush=True)
    elif m == "turn/interrupt":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{}}), flush=True)
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake codex: %v", err)
	}
	t.Setenv("FAKE_CODEX_URL_LOG", logPath)

	env := newQueueTestEnv(t, &engine.CodexAppServerAdapter{DefaultBinaryPath: fakeBin})
	defer env.cleanup()

	sess, err := env.srv.createSessionWithOpts("ws_q", "URL Live Switch", engine.EngineCodexAppServer, "", "ask", "high", "standard", false)
	if err != nil {
		t.Fatalf("createSessionWithOpts: %v", err)
	}
	rStart := env.doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/turns", []byte(`{"prompt":"oauth"}`))
	if rStart.StatusCode != http.StatusAccepted {
		t.Fatalf("start turn HTTP %d", rStart.StatusCode)
	}
	_ = decodeJSONBody(t, rStart)

	waitForCondition(t, 4*time.Second, "pending mode=url elicitation under ask", func() bool {
		pending, _ := env.store.ListPendingApprovals(sess.SessionID)
		return len(pending) == 1 && pending[0].Status == "pending"
	})

	rPatch := env.doAuthed(http.MethodPatch, "/api/v1/sessions/"+sess.SessionID, []byte(`{"approval_policy":"full_bypass"}`))
	if rPatch.StatusCode != http.StatusOK {
		t.Fatalf("PATCH full_bypass HTTP %d", rPatch.StatusCode)
	}
	_ = decodeJSONBody(t, rPatch)
	time.Sleep(150 * time.Millisecond)

	res := parseRPCLogResponses(t, logPath)
	if res[210] != nil {
		t.Fatalf("pending mode=url elicitation MUST NOT be auto-approved by live switch to full_bypass; got RPC response %+v", res[210])
	}
}

func TestRespondApprovalIdempotentAndTurnInterruptCancelCodex(t *testing.T) {
	tmp := t.TempDir()
	fakeBin := filepath.Join(tmp, "fake-codex-int")
	logPath := filepath.Join(tmp, "codex-int.log")
	script := `#!/usr/bin/env python3
import json, sys, os
log_path = os.environ["FAKE_CODEX_INT_LOG"]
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
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"thread":{"id":"thr_int"}}}), flush=True)
    elif m == "turn/start":
        tid = "t_int"
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"turn":{"id":tid}}}), flush=True)
        print(json.dumps({"jsonrpc":"2.0","id":301,"method":"mcpServer/elicitation/request","params":{"turnId":tid,"serverName":"mewhub_web","message":"Allow the mewhub_web MCP server to run tool \"web_fetch\"?","requestedSchema":{"type":"object","properties":{}}}}), flush=True)
    elif m == "turn/interrupt":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{}}), flush=True)
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake codex: %v", err)
	}
	t.Setenv("FAKE_CODEX_INT_LOG", logPath)

	env := newQueueTestEnv(t, &engine.CodexAppServerAdapter{DefaultBinaryPath: fakeBin})
	defer env.cleanup()

	sess, err := env.srv.createSessionWithOpts("ws_q", "Interrupt Cancel", engine.EngineCodexAppServer, "", "ask", "high", "standard", false)
	if err != nil {
		t.Fatalf("createSessionWithOpts: %v", err)
	}

	// 1. Stale row in SQLite with no active worker reconciles cleanly via approval.respond.
	_ = env.store.SavePendingApproval(protocol.PendingApproval{
		ApprovalID: "apr_stale_orphan",
		SessionID:  sess.SessionID,
		TurnID:     "t_old",
		Kind:       "mcp_tool",
		RiskLevel:  "L2",
		Status:     "pending",
		ExpiresAt:  time.Now().Add(time.Minute).UnixMilli(),
	})
	_ = env.store.UpdateSessionState(sess.SessionID, protocol.SessionStateWaitingApproval, "")

	rStale := env.doAuthed(http.MethodPost, "/api/v1/rpc", []byte(fmt.Sprintf(`{"id":"r1","method":"approval.respond","params":{"approval_id":"apr_stale_orphan","session_id":%q,"decision":"allow_once"}}`, sess.SessionID)))
	if rStale.StatusCode != http.StatusOK {
		t.Fatalf("approval.respond stale HTTP %d", rStale.StatusCode)
	}
	staleBody := decodeJSONBody(t, rStale)
	if okVal, _ := staleBody["ok"].(bool); !okVal {
		t.Fatalf("expected ok=true for stale approval.respond, got %+v", staleBody)
	}
	// Repeating approval.respond on the already-resolved approval is still idempotently OK.
	rRepeat := env.doAuthed(http.MethodPost, "/api/v1/rpc", []byte(fmt.Sprintf(`{"id":"r2","method":"approval.respond","params":{"approval_id":"apr_stale_orphan","session_id":%q,"decision":"allow_once"}}`, sess.SessionID)))
	repeatBody := decodeJSONBody(t, rRepeat)
	if okVal, _ := repeatBody["ok"].(bool); !okVal {
		t.Fatalf("expected ok=true on repeated approval.respond, got %+v", repeatBody)
	}
	afterStale, _ := env.store.GetSession(sess.SessionID)
	if afterStale.State == protocol.SessionStateWaitingApproval {
		t.Fatalf("expected stale reconcile to exit waiting_approval, got %q", afterStale.State)
	}

	// 2. Active turn with pending approval: turn.interrupt sends cancel RPC to Codex, resolves SQLite (turn_interrupted), emits EventApprovalResolved.
	rStart := env.doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/turns", []byte(`{"prompt":"wait"}`))
	if rStart.StatusCode != http.StatusAccepted {
		t.Fatalf("start turn HTTP %d", rStart.StatusCode)
	}
	_ = decodeJSONBody(t, rStart)

	var pendingID string
	waitForCondition(t, 4*time.Second, "pending approval before interrupt", func() bool {
		pending, _ := env.store.ListPendingApprovals(sess.SessionID)
		for _, pa := range pending {
			if pa.Status == "pending" {
				pendingID = pa.ApprovalID
				return true
			}
		}
		return false
	})

	rInt := env.doAuthed(http.MethodPost, "/api/v1/rpc", []byte(fmt.Sprintf(`{"id":"r3","method":"turn.interrupt","params":{"session_id":%q}}`, sess.SessionID)))
	intBody := decodeJSONBody(t, rInt)
	if okVal, _ := intBody["ok"].(bool); !okVal {
		t.Fatalf("expected ok=true on turn.interrupt, got %+v", intBody)
	}

	waitForCondition(t, 4*time.Second, "cancel RPC sent to codex", func() bool {
		res := parseRPCLogResponses(t, logPath)
		return res[301] != nil
	})
	res := parseRPCLogResponses(t, logPath)
	if res[301]["action"] != "cancel" {
		t.Fatalf("expected cancel action sent to Codex on turn.interrupt, got %+v", res[301])
	}

	allPending, _ := env.store.ListPendingApprovals(sess.SessionID)
	for _, pa := range allPending {
		if pa.ApprovalID == pendingID && pa.Status == "pending" {
			t.Fatalf("expected pending approval %s resolved in SQLite after interrupt, got %+v", pendingID, pa)
		}
	}
	// Verify EventApprovalResolved with turn_interrupted was emitted.
	evs, _ := env.store.ListEventsAfter(sess.SessionID, 0, 200)
	sawInterrupted := false
	for _, ev := range evs {
		p := envPayload(ev)
		if ev.Type == protocol.EventApprovalResolved && p["approval_id"] == pendingID && p["resolved_by"] == "turn_interrupted" {
			sawInterrupted = true
		}
	}
	if !sawInterrupted {
		t.Fatalf("expected EventApprovalResolved(turn_interrupted) for %s", pendingID)
	}

	// Responding late to the interrupted approval also succeeds idempotently.
	rLate := env.doAuthed(http.MethodPost, "/api/v1/rpc", []byte(fmt.Sprintf(`{"id":"r4","method":"approval.respond","params":{"approval_id":%q,"session_id":%q,"decision":"allow_once"}}`, pendingID, sess.SessionID)))
	lateBody := decodeJSONBody(t, rLate)
	if okVal, _ := lateBody["ok"].(bool); !okVal {
		t.Fatalf("expected ok=true on late approval.respond after interrupt, got %+v", lateBody)
	}
}

type chaosTestWorker struct {
	mu       sync.Mutex
	policy   string
	pending  map[string]string
	cb       engine.Callbacks
	turnSeq  atomic.Int64
	resolved atomic.Int64
}

func (w *chaosTestWorker) EngineID() string                            { return "chaos-mock" }
func (w *chaosTestWorker) StartThread(context.Context) (string, error) { return "thr_chaos", nil }
func (w *chaosTestWorker) ResumeThread(context.Context, string) error  { return nil }
func (w *chaosTestWorker) ForkThread(context.Context, string) (string, error) {
	return "thr_chaos_fork", nil
}
func (w *chaosTestWorker) StartTurn(_ context.Context, req engine.TurnRequest) (string, error) {
	id := req.TurnID
	if id == "" {
		id = fmt.Sprintf("trn_chaos_%d", w.turnSeq.Add(1))
	}
	return id, nil
}
func (w *chaosTestWorker) SteerTurn(context.Context, string, string) error { return nil }
func (w *chaosTestWorker) InterruptTurn(context.Context, string) error {
	w.CancelPendingApprovals("", "turn_interrupted")
	return nil
}
func (w *chaosTestWorker) SetApprovalPolicy(policy string) {
	w.mu.Lock()
	w.policy = policy
	w.mu.Unlock()
}
func (w *chaosTestWorker) ResolveApproval(_ context.Context, approvalID, decision, _ string) error {
	w.mu.Lock()
	turnID, ok := w.pending[approvalID]
	if ok {
		delete(w.pending, approvalID)
	}
	cb := w.cb
	w.mu.Unlock()
	if !ok {
		return fmt.Errorf("approval %s not pending", approvalID)
	}
	w.resolved.Add(1)
	if cb.OnEvent != nil {
		cb.OnEvent(engine.Event{
			TurnID: turnID,
			Type:   protocol.EventApprovalResolved,
			Payload: map[string]any{
				"approval_id": approvalID,
				"decision":    decision,
				"resolved_by": "chaos_resolve",
			},
		})
	}
	return nil
}
func (w *chaosTestWorker) CancelPendingApprovals(turnID, reason string) {
	w.mu.Lock()
	var ids []string
	for id, tid := range w.pending {
		if turnID == "" || tid == "" || tid == turnID {
			ids = append(ids, id)
			delete(w.pending, id)
		}
	}
	cb := w.cb
	w.mu.Unlock()
	for _, id := range ids {
		if cb.OnEvent != nil {
			cb.OnEvent(engine.Event{
				TurnID: turnID,
				Type:   protocol.EventApprovalResolved,
				Payload: map[string]any{
					"approval_id": id,
					"decision":    "cancel",
					"resolved_by": reason,
				},
			})
		}
	}
}
func (w *chaosTestWorker) PID() int     { return 0 }
func (w *chaosTestWorker) Close() error { w.CancelPendingApprovals("", "worker_closed"); return nil }

type chaosTestAdapter struct {
	mu     sync.Mutex
	worker *chaosTestWorker
}

func (a *chaosTestAdapter) ID() string { return "chaos-mock" }
func (a *chaosTestAdapter) Capabilities() engine.EngineCapabilities {
	return engine.EngineCapabilities{ID: "chaos-mock", Name: "Chaos Mock", GranularApproval: true, Available: true}
}
func (a *chaosTestAdapter) StartWorker(_ context.Context, _ engine.LaunchConfig, cb engine.Callbacks) (engine.Worker, error) {
	w := &chaosTestWorker{
		pending: map[string]string{},
		cb:      cb,
	}
	a.mu.Lock()
	a.worker = w
	a.mu.Unlock()
	return w, nil
}

func TestApprovalAndSessionPatchChaosStress(t *testing.T) {
	ad := &chaosTestAdapter{}
	env := newQueueTestEnv(t, ad)
	defer env.cleanup()

	sess, err := env.srv.createSessionWithOpts("ws_q", "Chaos Stress", "chaos-mock", "p1/m1", "ask", "high", "standard", false)
	if err != nil {
		t.Fatalf("createSessionWithOpts: %v", err)
	}

	rStart := env.doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/turns", []byte(`{"prompt":"init"}`))
	if rStart.StatusCode != http.StatusAccepted {
		t.Fatalf("initial start turn HTTP %d", rStart.StatusCode)
	}
	_ = decodeJSONBody(t, rStart)

	ad.mu.Lock()
	w := ad.worker
	ad.mu.Unlock()
	if w == nil {
		t.Fatalf("expected active chaos worker")
	}

	// Enqueue one message with explicit config fields to verify PATCH propagation.
	rQ := env.doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/queue", []byte(`{"prompt":"queued","model_ref":"p1/m1","reasoning_effort":"high","execution_tier":"standard","approval_policy":"ask"}`))
	qBody := decodeJSONBody(t, rQ)
	qID := qBody["queue_item"].(map[string]any)["queue_id"].(string)

	policies := []string{"ask", "sandbox_auto", "full_bypass", "plan"}
	efforts := []string{"low", "medium", "high", "xhigh"}
	tiers := []string{"standard", "ultra"}
	models := []string{"p1/m1", "p1/m2", "p1/m3"}
	risks := []string{"L1", "L2", "L3"}

	var wg sync.WaitGroup
	// 4 goroutines firing 60 rapid PATCH updates total.
	for g := 0; g < 4; g++ {
		wg.Add(1)
		go func(gid int) {
			defer wg.Done()
			for i := 0; i < 15; i++ {
				payload := fmt.Sprintf(`{"approval_policy":%q,"reasoning_effort":%q,"execution_tier":%q,"model_ref":%q}`,
					policies[(gid+i)%len(policies)],
					efforts[(gid*2+i)%len(efforts)],
					tiers[(gid+i)%len(tiers)],
					models[(gid+i)%len(models)],
				)
				r := env.doAuthed(http.MethodPatch, "/api/v1/sessions/"+sess.SessionID, []byte(payload))
				_ = r.Body.Close()
			}
		}(g)
	}

	// 2 goroutines firing incoming approvals (including zero-question elicitation and user_input).
	for g := 0; g < 2; g++ {
		wg.Add(1)
		go func(gid int) {
			defer wg.Done()
			for i := 0; i < 20; i++ {
				aid := fmt.Sprintf("apr_chaos_%d_%d", gid, i)
				turnID := fmt.Sprintf("trn_chaos_%d", i%3)
				w.mu.Lock()
				w.pending[aid] = turnID
				w.mu.Unlock()
				kind := "mcp_tool"
				method := "mcpServer/elicitation/request"
				if i%5 == 0 {
					kind = "user_input"
					method = "item/tool/requestUserInput"
				} else if i%3 == 0 {
					kind = "command"
					method = "item/commandExecution/requestApproval"
				}
				env.srv.handleEngineApprovalRequest(engine.ApprovalNotice{
					ApprovalID: aid,
					SessionID:  sess.SessionID,
					TurnID:     turnID,
					Kind:       kind,
					Method:     method,
					RiskLevel:  risks[(gid+i)%len(risks)],
					Command:    "curl https://example.com",
				})
				if i%4 == 0 {
					_ = env.srv.respondApprovalFull(context.Background(), aid, sess.SessionID, "allow_once", "", "dev_chaos", nil, "")
				}
			}
		}(g)
	}

	// 1 goroutine alternating turn.interrupt and turn.start.
	wg.Add(1)
	go func() {
		defer wg.Done()
		for i := 0; i < 12; i++ {
			if i%2 == 0 {
				r := env.doAuthed(http.MethodPost, "/api/v1/rpc", []byte(fmt.Sprintf(`{"id":"int_%d","method":"turn.interrupt","params":{"session_id":%q}}`, i, sess.SessionID)))
				_ = r.Body.Close()
			} else {
				r := env.doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/turns", []byte(fmt.Sprintf(`{"prompt":"chaos_%d"}`, i)))
				_ = r.Body.Close()
			}
		}
	}()

	done := make(chan struct{})
	go func() {
		wg.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(20 * time.Second):
		t.Fatalf("chaos stress test deadlocked")
	}

	// Final deterministic PATCH + interrupt should leave queued item synced and no stuck waiting_approval state.
	rFinal := env.doAuthed(http.MethodPatch, "/api/v1/sessions/"+sess.SessionID, []byte(`{"approval_policy":"full_bypass","reasoning_effort":"medium","execution_tier":"standard","model_ref":"p1/m_final"}`))
	if rFinal.StatusCode != http.StatusOK {
		t.Fatalf("final PATCH HTTP %d", rFinal.StatusCode)
	}
	_ = decodeJSONBody(t, rFinal)

	qAfter, err := env.store.GetQueuedMessage(sess.SessionID, qID)
	if err != nil {
		t.Fatalf("GetQueuedMessage: %v", err)
	}
	if qAfter.ApprovalPolicy != "full_bypass" || qAfter.ReasoningEffort != "medium" || qAfter.ExecutionTier != "standard" || qAfter.ModelRef != "p1/m_final" {
		t.Fatalf("queued message did not converge to final patched config: %+v", qAfter)
	}

	rIntFinal := env.doAuthed(http.MethodPost, "/api/v1/rpc", []byte(fmt.Sprintf(`{"id":"final_int","method":"turn.interrupt","params":{"session_id":%q}}`, sess.SessionID)))
	_ = decodeJSONBody(t, rIntFinal)

	// Recompute state after final interrupt and confirm session is not stuck in waiting_approval.
	env.srv.recomputeSessionApprovalState(sess.SessionID)
	finalSess, _ := env.store.GetSession(sess.SessionID)
	if finalSess.State == protocol.SessionStateWaitingApproval {
		t.Fatalf("session stuck in waiting_approval after final full_bypass + interrupt: %+v", finalSess)
	}
}
