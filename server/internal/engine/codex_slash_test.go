package engine

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestCodexAppServerCompactAndReviewSlashCommands(t *testing.T) {
	fakeBin := filepath.Join(t.TempDir(), "fake-codex-slash")
	script := `#!/usr/bin/env python3
import sys, json

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    msg = json.loads(raw)
    m = msg.get("method")
    rid = msg.get("id")
    params = msg.get("params") or {}
    if m == "initialize":
        if params.get("clientInfo", {}).get("version") != "2.10.1":
            print(json.dumps({"jsonrpc":"2.0","id":rid,"error":{"code":-32602,"message":"bad version"}}), flush=True)
            continue
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"serverInfo":{"name":"fake-codex"}}}), flush=True)
    elif m == "thread/start":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"thread":{"id":"thr_slash_1"}}}), flush=True)
    elif m == "thread/compact/start":
        if params.get("threadId") == "thr_slash_1":
            print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"ok":True}}), flush=True)
        else:
            print(json.dumps({"jsonrpc":"2.0","id":rid,"error":{"code":-32601,"message":"not found"}}), flush=True)
    elif m == "thread/compact":
        print(json.dumps({"jsonrpc":"2.0","id":rid,"error":{"code":-32600,"message":"should not call legacy thread/compact"}}), flush=True)
    elif m == "review/start":
        if "instructions" in params:
            print(json.dumps({"jsonrpc":"2.0","id":rid,"error":{"code":-32602,"message":"unexpected top-level instructions"}}), flush=True)
            continue
        if params.get("delivery") == "inline" and params.get("threadId") == "thr_slash_1":
            br = (params.get("target") or {}).get("branch", "")
            print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"turn":{"id":"trn_rev_"+br}}}), flush=True)
        else:
            print(json.dumps({"jsonrpc":"2.0","id":rid,"error":{"code":-32601,"message":"unsupported"}}), flush=True)
    elif m == "turn/steer":
        if "expectedTurnId" in params and params.get("expectedTurnId") == "trn_rev_main":
            print(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"ok":True}}), flush=True)
        else:
            print(json.dumps({"jsonrpc":"2.0","id":rid,"error":{"code":-32602,"message":"missing expectedTurnId"}}), flush=True)
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake codex: %v", err)
	}

	adapter := &CodexAppServerAdapter{DefaultBinaryPath: fakeBin}
	w, err := adapter.StartWorker(context.Background(), LaunchConfig{
		SessionID:        "ses_slash",
		WorkspacePath:    t.TempDir(),
		CodexHome:        t.TempDir(),
		ProxyAddr:        "127.0.0.1:41901",
		ProviderID:       "p-openai",
		SessionToken:     "mht_v1.s1.slash",
		ApprovalPolicy:   "ask",
		IdleSleepTimeout: 30 * time.Second,
	}, Callbacks{})
	if err != nil {
		t.Fatalf("StartWorker: %v", err)
	}
	defer w.Close()

	if _, err := w.StartThread(context.Background()); err != nil {
		t.Fatalf("StartThread: %v", err)
	}

	cw, ok := w.(CompactableWorker)
	if !ok {
		t.Fatalf("expected codexAppServerWorker to implement CompactableWorker")
	}
	if err := cw.CompactThread(context.Background()); err != nil {
		t.Fatalf("CompactThread: %v", err)
	}

	rw, ok := w.(ReviewableWorker)
	if !ok {
		t.Fatalf("expected codexAppServerWorker to implement ReviewableWorker")
	}
	turnID, err := rw.StartReview(context.Background(), "focus on auth", "main")
	if err != nil {
		t.Fatalf("StartReview: %v", err)
	}
	if turnID != "trn_rev_main" {
		t.Fatalf("expected turn_id trn_rev_main, got %q", turnID)
	}
	if err := w.SteerTurn(context.Background(), turnID, "also check CSRF"); err != nil {
		t.Fatalf("SteerTurn: %v", err)
	}
}
