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

func TestNormalizeAndIsTerminalToolStatus(t *testing.T) {
	terminal := []string{
		"completed", "DONE", "success", "succeeded", "finished", "ok", "skipped",
		"failed", "error", "errored", "timeout", "timed_out",
		"denied", "declined", "rejected",
		"cancelled", "canceled", "aborted", "stopped", "interrupted",
	}
	for _, s := range terminal {
		if !isTerminalToolStatus(s) {
			t.Errorf("isTerminalToolStatus(%q) = false, want true", s)
		}
	}
	nonTerminal := []string{"", "running", "in_progress", "inProgress", "pending", "started", "queued", "active", "executing"}
	for _, s := range nonTerminal {
		if isTerminalToolStatus(s) {
			t.Errorf("isTerminalToolStatus(%q) = true, want false", s)
		}
		if got := normalizeTerminalToolStatus(s, false); got != "completed" {
			t.Errorf("normalizeTerminalToolStatus(%q, false) = %q, want completed", s, got)
		}
		if got := normalizeTerminalToolStatus(s, true); got != "failed" {
			t.Errorf("normalizeTerminalToolStatus(%q, true) = %q, want failed", s, got)
		}
	}

	cases := []struct {
		raw   string
		isErr bool
		want  string
	}{
		{"canceled", false, "cancelled"},
		{"cancelled", false, "cancelled"},
		{"aborted", false, "cancelled"},
		{"stopped", false, "cancelled"},
		{"interrupted", false, "cancelled"},
		{"rejected", false, "declined"},
		{"declined", false, "declined"},
		{"denied", false, "denied"},
		{"error", false, "failed"},
		{"errored", false, "failed"},
		{"timeout", false, "failed"},
		{"timed_out", false, "failed"},
		{"done", false, "completed"},
		{"success", false, "completed"},
		{"succeeded", false, "completed"},
		{"finished", false, "completed"},
		{"ok", false, "completed"},
		{"skipped", false, "completed"},
		{"completed", true, "failed"},
		{"unknown_state", false, "completed"},
		{"unknown_state", true, "failed"},
	}
	for _, tc := range cases {
		if got := normalizeTerminalToolStatus(tc.raw, tc.isErr); got != tc.want {
			t.Errorf("normalizeTerminalToolStatus(%q, %v) = %q, want %q", tc.raw, tc.isErr, got, tc.want)
		}
	}
}

func TestCodexAppServerToolLifecycleAndFlush(t *testing.T) {
	var (
		mu     sync.Mutex
		events []Event
	)
	w := &codexAppServerWorker{
		cfg:            LaunchConfig{SessionID: "ses_codex_tools"},
		threadID:       "thr_1",
		activeTools:    make(map[string]codexActiveTool),
		completedTools: make(map[string]bool),
		pendingTurns:   make(map[string]*pendingTurnMeta),
		stopIdleCh:     make(chan struct{}),
		cb: Callbacks{OnEvent: func(ev Event) {
			mu.Lock()
			events = append(events, ev)
			mu.Unlock()
		}},
	}
	getEvents := func() []Event {
		mu.Lock()
		defer mu.Unlock()
		cp := make([]Event, len(events))
		copy(cp, events)
		return cp
	}

	// 1. callId fallback + non-terminal completion status normalized to completed (and failed on exitCode != 0).
	w.handleNotification("item/started", []byte(`{"turnId":"t1","item":{"callId":"c_prog","type":"commandExecution","command":"echo hi"}}`))
	w.handleNotification("item/completed", []byte(`{"turnId":"t1","item":{"callId":"c_prog","type":"commandExecution","status":"inProgress","exitCode":0,"aggregatedOutput":"hi"}}`))
	// Duplicate item/started after completion must be skipped.
	w.handleNotification("item/started", []byte(`{"turnId":"t1","item":{"callId":"c_prog","type":"commandExecution","command":"echo hi"}}`))

	w.handleNotification("item/started", []byte(`{"turnId":"t1","item":{"call_id":"c_fc","type":"fileChange","path":"a.go"}}`))
	w.handleNotification("item/completed", []byte(`{"turnId":"t1","item":{"call_id":"c_fc","type":"fileChange","status":"running","exitCode":1}}`))

	// 2. enteredReviewMode / exitedReviewMode emit tool.completed when preceded by item/started.
	w.handleNotification("item/started", []byte(`{"turnId":"t1","item":{"toolCallId":"rev_1","type":"enteredReviewMode","review":"check diff"}}`))
	w.handleNotification("item/completed", []byte(`{"turnId":"t1","item":{"toolCallId":"rev_1","type":"enteredReviewMode","review":"check diff","status":"in_progress"}}`))

	// 3. Unclosed tool on turn/completed is flushed BEFORE turn.completed; other turn's tool untouched.
	w.handleNotification("item/started", []byte(`{"turnId":"t1","item":{"id":"c_open_t1","type":"mcpToolCall","tool":"lookup"}}`))
	w.handleNotification("item/started", []byte(`{"turnId":"t2","item":{"id":"c_open_t2","type":"webSearch","query":"golang"}}`))
	w.handleNotification("turn/completed", []byte(`{"turnId":"t1","status":"completed"}`))

	// 4. turn/failed flushes t2's open tool as failed BEFORE turn.failed.
	w.handleNotification("turn/failed", []byte(`{"turnId":"t2","error":{"message":"boom"}}`))

	evs := getEvents()
	startCount := 0
	doneByID := make(map[string]Event)
	idxOf := func(evType, itemID string) int {
		for i, ev := range evs {
			if ev.Type == evType && ev.ItemID == itemID {
				return i
			}
		}
		return -1
	}
	for _, ev := range evs {
		if ev.Type == protocol.EventToolStarted && ev.ItemID == "c_prog" {
			startCount++
		}
		if ev.Type == protocol.EventToolCompleted {
			doneByID[ev.ItemID] = ev
		}
	}
	if startCount != 1 {
		t.Fatalf("expected duplicate item/started for completed c_prog to be ignored, got %d", startCount)
	}
	if ev := doneByID["c_prog"]; ev.Payload["status"] != "completed" || ev.Payload["is_error"] != false {
		t.Fatalf("expected c_prog normalized completed, got %+v", ev)
	} else if _, hasDur := ev.Payload["duration_ms"]; !hasDur {
		t.Fatalf("expected duration_ms on c_prog, got %+v", ev)
	}
	if ev := doneByID["c_fc"]; ev.Payload["status"] != "failed" || ev.Payload["is_error"] != true || ev.Payload["exit_code"] != int64(1) {
		t.Fatalf("expected c_fc failed with exit_code=1, got %+v", ev)
	}
	if ev := doneByID["rev_1"]; ev.Payload["status"] != "completed" || ev.Payload["kind"] != "review" {
		t.Fatalf("expected rev_1 review tool.completed, got %+v", ev)
	}
	if ev := doneByID["c_open_t1"]; ev.Payload["status"] != "completed" {
		t.Fatalf("expected c_open_t1 flushed completed, got %+v", ev)
	}
	if idxOf(protocol.EventToolCompleted, "c_open_t1") >= idxOf(protocol.EventTurnCompleted, "") {
		t.Fatalf("expected c_open_t1 flushed BEFORE turn.completed: %+v", evs)
	}
	if ev := doneByID["c_open_t2"]; ev.Payload["status"] != "failed" || ev.Payload["is_error"] != true {
		t.Fatalf("expected c_open_t2 flushed failed, got %+v", ev)
	}
	if idxOf(protocol.EventToolCompleted, "c_open_t2") >= idxOf(protocol.EventTurnFailed, "") {
		t.Fatalf("expected c_open_t2 flushed BEFORE turn.failed: %+v", evs)
	}

	// 5. Close() flushes remaining activeTools as cancelled.
	w.handleNotification("item/started", []byte(`{"turnId":"t3","item":{"id":"c_close","type":"commandExecution","command":"sleep 10"}}`))
	_ = w.Close()
	evs = getEvents()
	var closedEv Event
	for _, ev := range evs {
		if ev.Type == protocol.EventToolCompleted && ev.ItemID == "c_close" {
			closedEv = ev
		}
	}
	if closedEv.Payload["status"] != "cancelled" || closedEv.Payload["is_error"] != true {
		t.Fatalf("expected c_close flushed cancelled on Close, got %+v", closedEv)
	}
}

func TestCodexAppServerStartCompactSyncWakeAndGraceTimer(t *testing.T) {
	// 1. Sync compact emitting thread/compacted wakes immediately (well before 1500ms probe).
	syncBin := filepath.Join(t.TempDir(), "fake-codex-compact-done")
	syncScript := `#!/usr/bin/env python3
import json, sys, threading, time
for raw in sys.stdin:
    raw = raw.strip()
    if not raw: continue
    msg = json.loads(raw)
    m, rid = msg.get("method"), msg.get("id")
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"serverInfo":{"name":"fake"}}}), flush=True)
    elif m == "thread/start":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"thread":{"id":"thr_c_sync"}}}), flush=True)
    elif m == "thread/compact/start":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{}}), flush=True)
        def emit_done():
            time.sleep(0.03)
            print(json.dumps({"jsonrpc":"2.0","method":"thread/compacted","params":{"threadId":"thr_c_sync"}}), flush=True)
        threading.Thread(target=emit_done, daemon=True).start()
`
	if err := os.WriteFile(syncBin, []byte(syncScript), 0o755); err != nil {
		t.Fatalf("write sync script: %v", err)
	}
	wSync, err := (&CodexAppServerAdapter{DefaultBinaryPath: syncBin}).StartWorker(context.Background(), LaunchConfig{
		SessionID: "ses_c_sync", WorkspacePath: t.TempDir(), CodexHome: t.TempDir(), ApprovalPolicy: "full_bypass",
	}, Callbacks{})
	if err != nil {
		t.Fatalf("StartWorker sync: %v", err)
	}
	defer wSync.Close()
	if _, err := wSync.StartThread(context.Background()); err != nil {
		t.Fatalf("StartThread sync: %v", err)
	}
	start := time.Now()
	tid, async, err := wSync.(AsyncCompactableWorker).StartCompact(context.Background())
	if err != nil || async || tid != "" {
		t.Fatalf("StartCompact sync = (%q, %v, %v), want (\"\", false, nil)", tid, async, err)
	}
	if elapsed := time.Since(start); elapsed > 800*time.Millisecond {
		t.Fatalf("expected compactDoneCh wake well before 1500ms probe, took %v", elapsed)
	}

	// 2. Async compact emitting turn/started + thread/compacted with NO trailing turn/completed emits synthetic turn.completed after ~2s.
	noEndBin := filepath.Join(t.TempDir(), "fake-codex-compact-noend")
	noEndScript := `#!/usr/bin/env python3
import json, sys, threading, time
for raw in sys.stdin:
    raw = raw.strip()
    if not raw: continue
    msg = json.loads(raw)
    m, rid = msg.get("method"), msg.get("id")
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"serverInfo":{"name":"fake"}}}), flush=True)
    elif m == "thread/start":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"thread":{"id":"thr_c_noend"}}}), flush=True)
    elif m == "thread/compact/start":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"turn":{"id":"trn_noend_1"}}}), flush=True)
        def emit_compacted():
            time.sleep(0.03)
            print(json.dumps({"jsonrpc":"2.0","method":"thread/compacted","params":{"threadId":"thr_c_noend","turnId":"trn_noend_1"}}), flush=True)
        threading.Thread(target=emit_compacted, daemon=True).start()
`
	if err := os.WriteFile(noEndBin, []byte(noEndScript), 0o755); err != nil {
		t.Fatalf("write noend script: %v", err)
	}
	completedCh := make(chan Event, 2)
	wNoEnd, err := (&CodexAppServerAdapter{DefaultBinaryPath: noEndBin}).StartWorker(context.Background(), LaunchConfig{
		SessionID: "ses_c_noend", WorkspacePath: t.TempDir(), CodexHome: t.TempDir(), ApprovalPolicy: "full_bypass",
	}, Callbacks{
		OnEvent: func(ev Event) {
			if ev.Type == protocol.EventTurnCompleted {
				completedCh <- ev
			}
		},
	})
	if err != nil {
		t.Fatalf("StartWorker noend: %v", err)
	}
	defer wNoEnd.Close()
	if _, err := wNoEnd.StartThread(context.Background()); err != nil {
		t.Fatalf("StartThread noend: %v", err)
	}
	tid, async, err = wNoEnd.(AsyncCompactableWorker).StartCompact(context.Background())
	if err != nil || !async || tid != "trn_noend_1" {
		t.Fatalf("StartCompact noend = (%q, %v, %v), want (trn_noend_1, true, nil)", tid, async, err)
	}
	select {
	case ev := <-completedCh:
		if ev.TurnID != "trn_noend_1" || ev.Payload["synthetic"] != true {
			t.Fatalf("unexpected synthetic turn.completed: %+v", ev)
		}
	case <-time.After(3500 * time.Millisecond):
		t.Fatalf("timed out waiting for synthetic EventTurnCompleted after thread/compacted")
	}
}

func TestCodexExecToolLifecycleAndFlush(t *testing.T) {
	fakeBin := filepath.Join(t.TempDir(), "fake-codex-exec")
	script := `#!/usr/bin/env python3
import json
events = [
    {"type": "thread.started", "thread_id": "thr_exec_1"},
    {"type": "item.started", "item": {"id": "m1", "type": "agent_message"}},
    {"type": "item.started", "item": {"id": "m2", "type": "agentMessage"}},
    {"type": "item.started", "item": {"id": "r1", "type": "reasoning"}},
    {"type": "item.started", "item": {"id": "u1", "type": "user_message"}},
    {"type": "item.started", "item": {"id": "u2", "type": "userMessage"}},
    {"type": "item.started", "item": {"id": "h1", "type": "hook_prompt"}},
    {"type": "item.started", "item": {"id": "h2", "type": "hookPrompt"}},
    {"type": "item.started", "item": {"id": "cc1", "type": "context_compaction"}},
    {"type": "item.started", "item": {"id": "cc2", "type": "contextCompaction"}},
    {"type": "item.started", "item": {"id": "cmd_done", "type": "command_execution", "command": "ls"}},
    {"type": "item.completed", "item": {"id": "cmd_done", "type": "command_execution", "status": "in_progress", "exitCode": 0, "aggregatedOutput": "ok"}},
    {"type": "item.started", "item": {"id": "cmd_open", "type": "command_execution", "command": "sleep 1"}},
    {"type": "item.completed", "item": {"id": "m1", "type": "agent_message", "text": "hello"}},
]
for ev in events:
    print(json.dumps(ev), flush=True)
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake codex exec: %v", err)
	}
	var (
		mu     sync.Mutex
		events []Event
	)
	doneCh := make(chan struct{})
	w := &codexExecWorker{
		cfg: LaunchConfig{SessionID: "ses_exec_t", CodexBinary: fakeBin, WorkspacePath: t.TempDir(), ApprovalPolicy: "full_bypass"},
		cb: Callbacks{OnEvent: func(ev Event) {
			mu.Lock()
			events = append(events, ev)
			mu.Unlock()
			if ev.Type == protocol.EventTurnCompleted {
				close(doneCh)
			}
		}},
	}
	if _, err := w.StartTurn(context.Background(), TurnRequest{Prompt: "go"}); err != nil {
		t.Fatalf("StartTurn: %v", err)
	}
	select {
	case <-doneCh:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for codex exec turn completion")
	}

	mu.Lock()
	defer mu.Unlock()
	var startedIDs []string
	doneByID := make(map[string]Event)
	for _, ev := range events {
		if ev.Type == protocol.EventToolStarted {
			startedIDs = append(startedIDs, ev.ItemID)
			if ev.Payload["call_id"] != ev.ItemID || ev.Payload["kind"] != "shell" {
				t.Fatalf("expected normalized tool.started payload, got %+v", ev)
			}
		}
		if ev.Type == protocol.EventToolCompleted {
			doneByID[ev.ItemID] = ev
		}
	}
	if strings.Join(startedIDs, ",") != "cmd_done,cmd_open" {
		t.Fatalf("expected only real tool items in tool.started, got %v", startedIDs)
	}
	if ev := doneByID["cmd_done"]; ev.Payload["status"] != "completed" || ev.Payload["is_error"] != false || ev.Payload["exit_code"] != int64(0) || ev.Payload["output"] != "ok" {
		t.Fatalf("unexpected cmd_done tool.completed: %+v", ev)
	} else if _, hasDur := ev.Payload["duration_ms"]; !hasDur {
		t.Fatalf("expected duration_ms on cmd_done, got %+v", ev)
	}
	if ev := doneByID["cmd_open"]; ev.Payload["status"] != "completed" || ev.Payload["is_error"] != false {
		t.Fatalf("expected cmd_open flushed completed on turn exit, got %+v", ev)
	}
}

func TestClaudeCodeToolLifecycleAndAsyncCompact(t *testing.T) {
	var events []Event
	cw := &claudeCodeWorker{
		cfg: LaunchConfig{SessionID: "ses_cl_tools", WorkspacePath: t.TempDir()},
		cb:  Callbacks{OnEvent: func(ev Event) { events = append(events, ev) }},
	}
	st := newClaudeStreamState()

	// 1. Main-thread msg_1 emits regular tool, server_tool_use, mcp_tool_use, empty-id tool (skipped), and subagent.
	cw.handleAssistantEvent("t1", st, map[string]any{
		"message": map[string]any{
			"id": "msg_1",
			"content": []any{
				map[string]any{"type": "tool_use", "id": "", "name": "Read", "input": map[string]any{"file_path": "skip.go"}},
				map[string]any{"type": "tool_use", "id": "tu_stale", "name": "Bash", "input": map[string]any{"command": "pwd"}},
				map[string]any{"type": "server_tool_use", "id": "srv_ws", "name": "WebSearch", "input": map[string]any{"query": "go"}},
				map[string]any{"type": "mcp_tool_use", "id": "mcp_1", "name": "mcp__demo__ping", "input": map[string]any{}},
				map[string]any{"type": "tool_use", "id": "sub_1", "name": "Task", "input": map[string]any{"description": "Inspect"}},
			},
		},
	})
	// Child tool inside sub_1.
	cw.handleAssistantEvent("t1", st, map[string]any{
		"parent_tool_use_id": "sub_1",
		"message": map[string]any{
			"id": "msg_sub",
			"content": []any{
				map[string]any{"type": "tool_use", "id": "sub_child_1", "name": "Read", "input": map[string]any{"file_path": "a.go"}},
			},
		},
	})
	// Return *_tool_result for srv_ws and mcp_1.
	cw.handleUserEvent("t1", st, map[string]any{
		"message": map[string]any{
			"content": []any{
				map[string]any{"type": "web_search_tool_result", "tool_use_id": "srv_ws", "content": []any{map[string]any{"text": "found"}}},
				map[string]any{"type": "mcp_tool_result", "tool_use_id": "mcp_1", "content": "pong"},
			},
		},
	})
	// Duplicate tool_use for completed srv_ws must NOT re-emit tool.started.
	cw.handleAssistantEvent("t1", st, map[string]any{
		"message": map[string]any{
			"id": "msg_1",
			"content": []any{
				map[string]any{"type": "server_tool_use", "id": "srv_ws", "name": "WebSearch", "input": map[string]any{"query": "go"}},
			},
		},
	})
	// Rollover to msg_2 MUST flush tu_stale (main-thread non-subagent from msg_1) without closing sub_1 or sub_child_1.
	cw.handleAssistantEvent("t1", st, map[string]any{
		"message": map[string]any{
			"id":      "msg_2",
			"content": []any{map[string]any{"type": "text", "text": "continuing"}},
		},
	})
	if _, stillOpen := st.activeTools["tu_stale"]; stillOpen {
		t.Fatalf("expected tu_stale flushed on msgID rollover")
	}
	if _, subOpen := st.activeTools["sub_1"]; !subOpen {
		t.Fatalf("sub_1 must remain open across msgID rollover")
	}
	if _, childOpen := st.activeTools["sub_child_1"]; !childOpen {
		t.Fatalf("sub_child_1 must remain open across msgID rollover")
	}
	// Completing sub_1 flushes sub_child_1 BEFORE emitting agent.completed.
	cw.handleUserEvent("t1", st, map[string]any{
		"message": map[string]any{
			"content": []any{
				map[string]any{"type": "tool_result", "tool_use_id": "sub_1", "content": "done"},
			},
		},
	})

	srvStartCount := 0
	var childDoneIdx, subDoneIdx int = -1, -1
	for i, ev := range events {
		if ev.Type == protocol.EventToolStarted && ev.ItemID == "" {
			t.Fatalf("empty id tool_use must be skipped: %+v", ev)
		}
		if ev.Type == protocol.EventToolStarted && ev.ItemID == "srv_ws" {
			srvStartCount++
		}
		if ev.Type == protocol.EventToolCompleted && ev.ItemID == "sub_child_1" {
			childDoneIdx = i
		}
		if ev.Type == protocol.EventAgentCompleted && ev.ItemID == "sub_1" {
			subDoneIdx = i
		}
	}
	if srvStartCount != 1 {
		t.Fatalf("expected completed srv_ws not re-emitted, got %d tool.started", srvStartCount)
	}
	if childDoneIdx < 0 || subDoneIdx < 0 || childDoneIdx >= subDoneIdx {
		t.Fatalf("expected sub_child_1 completed BEFORE sub_1 agent.completed (child=%d sub=%d)", childDoneIdx, subDoneIdx)
	}

	// 2. Async StartCompact survives canceled HTTP ctx and emits context_compacted even without compact_boundary.
	fakeBin := writeMockClaudeScript(t, `#!/usr/bin/env python3
import json, time
print(json.dumps({"type": "system", "subtype": "init", "session_id": "cs_async_cmp"}), flush=True)
time.sleep(0.15)
print(json.dumps({"type": "result", "subtype": "success", "session_id": "cs_async_cmp", "is_error": False}), flush=True)
`)
	var (
		cMu    sync.Mutex
		cEvs   []Event
		doneCh = make(chan struct{})
	)
	w, err := (&ClaudeCodeAdapter{BinaryPath: fakeBin}).StartWorker(context.Background(), LaunchConfig{
		SessionID: "ses_cl_cmp", WorkspacePath: t.TempDir(), CodexHome: t.TempDir(), ApprovalPolicy: "full_bypass",
	}, Callbacks{
		OnEvent: func(ev Event) {
			cMu.Lock()
			cEvs = append(cEvs, ev)
			cMu.Unlock()
			if ev.Type == protocol.EventTurnCompleted {
				close(doneCh)
			}
		},
	})
	if err != nil {
		t.Fatalf("StartWorker: %v", err)
	}
	defer w.Close()
	if err := w.ResumeThread(context.Background(), "cs_async_cmp"); err != nil {
		t.Fatalf("ResumeThread: %v", err)
	}
	reqCtx, reqCancel := context.WithCancel(context.Background())
	cmpTurn, async, err := w.(AsyncCompactableWorker).StartCompact(reqCtx)
	if err != nil || !async || cmpTurn == "" {
		reqCancel()
		t.Fatalf("StartCompact = (%q, %v, %v), want async turn", cmpTurn, async, err)
	}
	reqCancel() // HTTP disconnect must NOT cancel async compact!
	select {
	case <-doneCh:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for async Claude compact completion")
	}
	cMu.Lock()
	defer cMu.Unlock()
	compactNotices := 0
	for _, ev := range cEvs {
		if ev.Type == protocol.EventSystemNotice && ev.Payload["code"] == "context_compacted" {
			compactNotices++
		}
	}
	if compactNotices != 1 {
		t.Fatalf("expected 1 context_compacted notice when compact_boundary omitted, got %d (%+v)", compactNotices, cEvs)
	}
}

func TestOpenCodeToolLifecycleAndAsyncCompact(t *testing.T) {
	var (
		mu   sync.Mutex
		evs  []Event
	)
	w := &openCodeWorker{
		cfg: LaunchConfig{SessionID: "ses_oc_tools", WorkspacePath: t.TempDir()},
		cb: Callbacks{OnEvent: func(ev Event) {
			mu.Lock()
			evs = append(evs, ev)
			mu.Unlock()
		}},
	}
	turn := newOpenCodeTurnState("trn_oc_1", "gpt-5", "ask")

	// 1. Expanded callID fallback + nested rawOutput.status + non-standard terminal status ("done", "canceled").
	w.handleACPToolUpdate(turn, "ses_main", map[string]any{
		"call_id": "oc_1", "name": "read", "rawInput": map[string]any{"path": "a.go"},
		"rawOutput": map[string]any{"status": "done", "output": "content"},
	})
	// Duplicate/late update for already-completed callID MUST be ignored.
	w.handleACPToolUpdate(turn, "ses_main", map[string]any{
		"call_id": "oc_1", "name": "read", "status": "in_progress",
	})
	w.handleACPToolUpdate(turn, "ses_main", map[string]any{
		"tool_call_id": "oc_2", "name": "shell", "status": "canceled",
		"rawInput": map[string]any{"command": "echo bye"},
	})

	// 2. run-JSON explicit non-terminal emits ONLY tool.started; terminal update emits tool.completed; unclosed flushes on EOF.
	w.handleRunJSONToolUse(turn, map[string]any{
		"call_id": "rj_1", "tool": "shell",
		"state": map[string]any{"status": "running", "input": map[string]any{"command": "go test"}},
	})
	if _, open := turn.activeTools["rj_1"]; !open {
		t.Fatalf("expected rj_1 tracked in activeTools while running")
	}
	w.handleRunJSONToolUse(turn, map[string]any{
		"call_id": "rj_1", "tool": "shell",
		"state": map[string]any{"status": "succeeded", "input": map[string]any{"command": "go test"}, "output": "PASS"},
	})
	w.handleRunJSONToolUse(turn, map[string]any{
		"call_id": "rj_open", "tool": "read",
		"state": map[string]any{"status": "pending", "input": map[string]any{"path": "b.go"}},
	})
	// Empty status emits start + completed immediately.
	w.handleRunJSONToolUse(turn, map[string]any{
		"call_id": "rj_empty", "tool": "read",
		"state": map[string]any{"input": map[string]any{"path": "c.go"}, "output": "ok"},
	})
	w.flushActiveTools(turn, "completed", false)

	mu.Lock()
	oc1Starts := 0
	rj1Starts := 0
	doneByID := make(map[string]Event)
	for _, ev := range evs {
		if ev.Type == protocol.EventToolStarted && ev.ItemID == "oc_1" {
			oc1Starts++
		}
		if ev.Type == protocol.EventToolStarted && ev.ItemID == "rj_1" {
			rj1Starts++
		}
		if ev.Type == protocol.EventToolCompleted {
			doneByID[ev.ItemID] = ev
		}
	}
	mu.Unlock()
	if oc1Starts != 1 || doneByID["oc_1"].Payload["status"] != "completed" {
		t.Fatalf("unexpected oc_1 lifecycle: starts=%d done=%+v", oc1Starts, doneByID["oc_1"])
	}
	if doneByID["oc_2"].Payload["status"] != "cancelled" {
		t.Fatalf("expected oc_2 normalized cancelled, got %+v", doneByID["oc_2"])
	}
	if rj1Starts != 1 || doneByID["rj_1"].Payload["status"] != "completed" {
		t.Fatalf("unexpected rj_1 lifecycle: starts=%d done=%+v", rj1Starts, doneByID["rj_1"])
	}
	if doneByID["rj_open"].Payload["status"] != "completed" {
		t.Fatalf("expected rj_open flushed completed, got %+v", doneByID["rj_open"])
	}
	if doneByID["rj_empty"].Payload["status"] != "completed" {
		t.Fatalf("expected rj_empty completed immediately, got %+v", doneByID["rj_empty"])
	}

	// 3. Async StartCompact in run-JSON mode survives canceled HTTP ctx and emits context_compacted before turn.completed.
	fakeOC := filepath.Join(t.TempDir(), "fake-opencode")
	ocScript := `#!/usr/bin/env python3
import json, time
print(json.dumps({"type": "tool_use", "sessionID": "ses_oc_cmp", "part": {"id": "p_open", "tool": "read", "state": {"status": "running", "input": {"path": "x.go"}}}}), flush=True)
time.sleep(0.15)
print(json.dumps({"type": "text", "sessionID": "ses_oc_cmp", "part": {"id": "m1", "text": "compacted"}}), flush=True)
`
	if err := os.WriteFile(fakeOC, []byte(ocScript), 0o755); err != nil {
		t.Fatalf("write fake opencode: %v", err)
	}
	doneCh := make(chan struct{})
	var (
		cMu  sync.Mutex
		cEvs []Event
	)
	adapter := &OpenCodeAdapter{BinaryPath: fakeOC, ProtocolMode: opencodeProtocolRunJSONV2, MewHubHome: t.TempDir()}
	wk, err := adapter.StartWorker(context.Background(), LaunchConfig{
		SessionID: "ses_oc_cmp_s", WorkspacePath: t.TempDir(), CodexHome: t.TempDir(), ApprovalPolicy: "full_bypass",
	}, Callbacks{
		OnEvent: func(ev Event) {
			cMu.Lock()
			cEvs = append(cEvs, ev)
			cMu.Unlock()
			if ev.Type == protocol.EventTurnCompleted {
				close(doneCh)
			}
		},
	})
	if err != nil {
		t.Fatalf("StartWorker opencode: %v", err)
	}
	defer wk.Close()
	if err := wk.ResumeThread(context.Background(), "ses_oc_cmp"); err != nil {
		t.Fatalf("ResumeThread: %v", err)
	}
	reqCtx, reqCancel := context.WithCancel(context.Background())
	cmpTurn, async, err := wk.(AsyncCompactableWorker).StartCompact(reqCtx)
	if err != nil || !async || cmpTurn == "" {
		reqCancel()
		t.Fatalf("StartCompact opencode = (%q, %v, %v), want async turn", cmpTurn, async, err)
	}
	reqCancel()
	select {
	case <-doneCh:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for async OpenCode compact completion")
	}

	cMu.Lock()
	defer cMu.Unlock()
	toolIdx, noticeIdx, turnIdx := -1, -1, -1
	for i, ev := range cEvs {
		if ev.Type == protocol.EventToolCompleted && ev.ItemID == "p_open" {
			toolIdx = i
		}
		if ev.Type == protocol.EventSystemNotice && ev.Payload["code"] == "context_compacted" {
			noticeIdx = i
		}
		if ev.Type == protocol.EventTurnCompleted {
			turnIdx = i
		}
	}
	if toolIdx < 0 || noticeIdx < 0 || turnIdx < 0 || !(toolIdx < turnIdx && noticeIdx < turnIdx) {
		raw, _ := json.Marshal(cEvs)
		t.Fatalf("expected p_open flushed and context_compacted emitted BEFORE turn.completed (tool=%d notice=%d turn=%d): %s", toolIdx, noticeIdx, turnIdx, string(raw))
	}
}
