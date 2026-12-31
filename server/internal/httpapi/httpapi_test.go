package httpapi

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"

	"github.com/mizaawa/mewhub/server/internal/auth"
	"github.com/mizaawa/mewhub/server/internal/bridge"
	"github.com/mizaawa/mewhub/server/internal/config"
	"github.com/mizaawa/mewhub/server/internal/engine"
	"github.com/mizaawa/mewhub/server/internal/notify"
	"github.com/mizaawa/mewhub/server/internal/protocol"
	"github.com/mizaawa/mewhub/server/internal/sandbox"
	"github.com/mizaawa/mewhub/server/internal/updater"
	"github.com/mizaawa/mewhub/server/internal/vault"
	"github.com/mizaawa/mewhub/server/internal/workspace"
)

func TestEndToEndAuthE2EESyncSessionTurnApprovalAndWipe(t *testing.T) {
	tmp := t.TempDir()
	paths := config.ResolvePathsWithEnv(tmp, "linux", 1000)
	if err := paths.EnsureDirs(); err != nil {
		t.Fatalf("EnsureDirs: %v", err)
	}
	wsDir := filepath.Join(tmp, "repo")
	_ = os.MkdirAll(wsDir, 0o755)
	_ = os.WriteFile(filepath.Join(wsDir, "README.md"), []byte("# Demo Repo\n"), 0o644)

	cfg := config.DefaultConfig()
	cfg.NodeName = "e2e-node"
	cfg.Workspaces = []config.WorkspaceConfig{
		{ID: "ws_demo", Name: "Demo", Path: wsDir, DefaultEngine: engine.EngineMock},
	}
	if err := config.EnsureNodeKeys(cfg); err != nil {
		t.Fatalf("EnsureNodeKeys: %v", err)
	}
	secret, err := auth.GenerateAccessSecret()
	if err != nil {
		t.Fatalf("GenerateAccessSecret: %v", err)
	}
	cfg.AccessSecretHash, _ = auth.HashAccessSecret(secret)
	_ = config.Save(paths.ConfigFile, cfg)

	store, err := protocol.OpenStore(protocol.StoreOptions{
		DBPath:   paths.DBFile,
		NodeID:   cfg.NodeID,
		BlobsDir: paths.BlobsDir,
	})
	if err != nil {
		t.Fatalf("OpenStore: %v", err)
	}
	defer store.Close()

	hub := protocol.NewHub(store, protocol.HubOptions{CoalesceWindow: 15 * time.Millisecond})
	defer hub.Close()

	vaultStore, err := vault.NewStore(paths.VaultDir, "machine_sealed")
	if err != nil {
		t.Fatalf("vault.NewStore: %v", err)
	}
	tokMgr := vault.NewTokenManager()
	br := bridge.NewProxy(vaultStore, tokMgr, "", nil)
	proxyCtx, proxyCancel := context.WithCancel(context.Background())
	defer proxyCancel()
	proxyAddr, err := br.Start(proxyCtx)
	if err != nil {
		t.Fatalf("bridge.Start: %v", err)
	}

	upd := updater.NewManager(paths.HomeDir, "2.0.0", "0.180.0", "stable", "", nil, nil)
	var apiSrv *Server
	authMgr, err := auth.NewManager(auth.ManagerOptions{
		Config:       cfg,
		ConfigPath:   paths.ConfigFile,
		DB:           store.DB(),
		CertPin:      "sha256/TESTPIN",
		CertPinShort: "A1B2-C3D4-E5F6-7890",
		Capabilities: func() map[string]any { return apiSrv.CapabilitiesPayload() },
	})
	if err != nil {
		t.Fatalf("auth.NewManager: %v", err)
	}

	reg := engine.NewRegistry()
	reg.Register(&engine.MockAdapter{})
	reg.Register(&engine.ShellAdapter{})

	apiSrv = NewServer(Options{
		Config:       cfg,
		ConfigPath:   paths.ConfigFile,
		Paths:        paths,
		Auth:         authMgr,
		Store:        store,
		Hub:          hub,
		Vault:        vaultStore,
		Tokens:       tokMgr,
		Bridge:       br,
		ProxyAddr:    proxyAddr,
		Updater:      upd,
		Engines:      reg,
		Notifier:     notify.NewDispatcher(cfg.NodeName, nil, hub.IsAcked),
		Previews:     workspace.NewPreviewManager(cfg.ListenPort),
		SandboxProbe: sandbox.ProbeSandbox(context.Background()),
		PackVersion:  "2.0.0",
		CodexVersion: "0.180.0",
	})
	defer apiSrv.Shutdown(context.Background())

	ts := httptest.NewServer(apiSrv.Handler())
	defer ts.Close()

	// 1. Device generates Ed25519 + X25519 keys and connects with access_secret.
	devEdPub, devEdPriv, _ := ed25519.GenerateKey(rand.Reader)
	devXPriv, _ := ecdh.X25519().GenerateKey(rand.Reader)
	devID := "dev_iphone_e2e"

	connBody, _ := json.Marshal(auth.ConnectRequest{
		AccessSecret: secret,
		DeviceID:     devID,
		Name:         "iPhone 16",
		Platform:     "ios",
		Ed25519Pub:   base64.RawURLEncoding.EncodeToString(devEdPub),
		X25519Pub:    base64.RawURLEncoding.EncodeToString(devXPriv.PublicKey().Bytes()),
	})
	resp, err := http.Post(ts.URL+"/api/v1/auth/connect", "application/json", bytes.NewReader(connBody))
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("connect failed: resp=%v err=%v", resp, err)
	}
	var connResp auth.ConnectResponse
	_ = json.NewDecoder(resp.Body).Decode(&connResp)
	_ = resp.Body.Close()

	doAuthed := func(method, path string, body []byte) *http.Response {
		t.Helper()
		req, err := http.NewRequest(method, ts.URL+path, bytes.NewReader(body))
		if err != nil {
			t.Fatalf("new req: %v", err)
		}
		if len(body) > 0 {
			req.Header.Set("Content-Type", "application/json")
		}
		dpop, err := auth.SignDPoPHeader(devID, devEdPriv, method, req.URL.Path, time.Now().Unix(), "")
		if err != nil {
			t.Fatalf("SignDPoPHeader: %v", err)
		}
		req.Header.Set("Authorization", "Bearer "+connResp.AccessToken)
		req.Header.Set(auth.DPoPHeaderName, dpop)
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("do %s %s: %v", method, path, err)
		}
		return r
	}

	// 2. E2EE Snapshot Sync into Vault using vault.SealEnvelope!
	nodeXPubRaw, _ := base64.RawURLEncoding.DecodeString(connResp.E2EEPub)
	nodeXPub, err := ecdh.X25519().NewPublicKey(nodeXPubRaw)
	if err != nil {
		t.Fatalf("parse node x25519 pub: %v", err)
	}
	providerJSON, _ := json.Marshal(vault.ProviderEntry{
		ID:      "p-openai",
		Kind:    "openai",
		Name:    "OpenAI",
		BaseURL: "https://api.openai.com/v1",
		Keys:    []string{"sk-live-secret-1234567890"},
	})
	syncPayload, _ := json.Marshal(map[string]any{
		"entities": []vault.SyncEntity{{
			EntityID: "provider:p-openai",
			Kind:     "provider",
			HLC:      "1000:1:" + devID,
			Payload:  providerJSON,
		}},
	})
	env, err := vault.SealEnvelope(syncPayload, cfg.NodeID+":"+devID+":sync:v1", devID, nodeXPub, devEdPriv)
	if err != nil {
		t.Fatalf("SealEnvelope: %v", err)
	}
	envBytes, _ := json.Marshal(env)
	syncResp := doAuthed(http.MethodPost, "/api/v1/sync/snapshot", envBytes)
	if syncResp.StatusCode != 200 {
		t.Fatalf("sync snapshot status %d", syncResp.StatusCode)
	}
	_ = syncResp.Body.Close()

	if _, ok := vaultStore.GetProvider("p-openai"); !ok {
		t.Fatalf("expected p-openai in vault after E2EE snapshot sync")
	}

	// 3. Create Session & Verify Workspace File Read.
	sessResp := doAuthed(http.MethodPost, "/api/v1/sessions", []byte(`{"workspace_id":"ws_demo","title":"E2E Test","engine_id":"mock"}`))
	if sessResp.StatusCode != http.StatusCreated {
		t.Fatalf("create session status %d", sessResp.StatusCode)
	}
	var sess protocol.Session
	_ = json.NewDecoder(sessResp.Body).Decode(&sess)
	_ = sessResp.Body.Close()

	fileResp := doAuthed(http.MethodGet, "/api/v1/workspaces/ws_demo/file?path=README.md", nil)
	if fileResp.StatusCode != 200 {
		t.Fatalf("read README.md status %d", fileResp.StatusCode)
	}
	_ = fileResp.Body.Close()

	// 4. Connect WSS with DPoP, subscribe, trigger approval turn, approve it, and verify turn.completed!
	wsCtx, wsCancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer wsCancel()
	wsDPoP, _ := auth.SignDPoPHeader(devID, devEdPriv, http.MethodGet, "/api/v1/ws", time.Now().Unix(), "")
	wsHeaders := http.Header{}
	wsHeaders.Set("Authorization", "Bearer "+connResp.AccessToken)
	wsHeaders.Set(auth.DPoPHeaderName, wsDPoP)
	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/api/v1/ws"
	wsConn, _, err := websocket.Dial(wsCtx, wsURL, &websocket.DialOptions{HTTPHeader: wsHeaders})
	if err != nil {
		t.Fatalf("WS dial: %v", err)
	}
	defer wsConn.CloseNow()

	_ = wsjson.Write(wsCtx, wsConn, map[string]any{
		"id":     "s1",
		"method": "session.subscribe",
		"params": map[string]any{"session_id": sess.SessionID, "last_seq": 0},
	})
	_ = wsjson.Write(wsCtx, wsConn, map[string]any{
		"id":            "t1",
		"client_msg_id": "turn-uuid-1",
		"method":        "turn.start",
		"params":        map[string]any{"session_id": sess.SessionID, "prompt": "[approve:npm install foo]"},
	})

	var sawCompleted bool
	for !sawCompleted {
		var raw map[string]any
		if err := wsjson.Read(wsCtx, wsConn, &raw); err != nil {
			t.Fatalf("ws read waiting for turn.completed: %v", err)
		}
		typ, _ := raw["type"].(string)
		if typ == protocol.EventApprovalRequested {
			p, _ := raw["payload"].(map[string]any)
			aprID, _ := p["approval_id"].(string)
			_ = wsjson.Write(wsCtx, wsConn, map[string]any{
				"id":     "apr_ans",
				"method": "approval.respond",
				"params": map[string]any{
					"approval_id": aprID,
					"session_id":  sess.SessionID,
					"decision":    "allow_once",
				},
			})
		}
		if typ == protocol.EventTurnCompleted {
			sawCompleted = true
		}
	}

	// 5. Remote Wipe clears vault secrets and returns signed receipt!
	wipeResp := doAuthed(http.MethodPost, "/api/v1/admin/wipe", []byte(`{"scope":"secrets_only"}`))
	if wipeResp.StatusCode != 200 {
		t.Fatalf("wipe status %d", wipeResp.StatusCode)
	}
	var wipeOut map[string]any
	_ = json.NewDecoder(wipeResp.Body).Decode(&wipeOut)
	_ = wipeResp.Body.Close()
	if vaultStore.Summary().ProviderCount != 0 {
		t.Fatalf("expected 0 providers after wipe, got %+v", vaultStore.Summary())
	}
}

type recordingWorker struct {
	providerID   string
	modelID      string
	sessionToken string
	closed       bool
	resumed      []string
	turns        []engine.TurnRequest
	threadID     string
}

func (w *recordingWorker) EngineID() string { return "rec" }
func (w *recordingWorker) StartThread(context.Context) (string, error) {
	if w.threadID == "" {
		w.threadID = "thr_rec_1"
	}
	return w.threadID, nil
}
func (w *recordingWorker) ResumeThread(_ context.Context, tid string) error {
	w.resumed = append(w.resumed, tid)
	w.threadID = tid
	return nil
}
func (w *recordingWorker) ForkThread(context.Context, string) (string, error) {
	return "thr_rec_fork", nil
}
func (w *recordingWorker) StartTurn(_ context.Context, req engine.TurnRequest) (string, error) {
	w.turns = append(w.turns, req)
	return req.TurnID, nil
}
func (w *recordingWorker) SteerTurn(context.Context, string, string) error               { return nil }
func (w *recordingWorker) InterruptTurn(context.Context, string) error                   { return nil }
func (w *recordingWorker) ResolveApproval(context.Context, string, string, string) error { return nil }
func (w *recordingWorker) PID() int                                                      { return 0 }
func (w *recordingWorker) Close() error                                                  { w.closed = true; return nil }

type recordingAdapter struct {
	workers []*recordingWorker
}

func (a *recordingAdapter) ID() string { return "rec" }
func (a *recordingAdapter) Capabilities() engine.EngineCapabilities {
	return engine.EngineCapabilities{ID: "rec", Name: "Recorder", Available: true}
}
func (a *recordingAdapter) StartWorker(_ context.Context, cfg engine.LaunchConfig, _ engine.Callbacks) (engine.Worker, error) {
	w := &recordingWorker{providerID: cfg.ProviderID, modelID: cfg.ModelID, sessionToken: cfg.SessionToken}
	a.workers = append(a.workers, w)
	return w, nil
}

func TestModelResolutionProviderSwitchSessionBroadcastsAndPagination(t *testing.T) {
	const (
		uuidAnthropic = "aaaaaaaa-1111-4111-8111-111111111111"
		uuidOpenAI    = "137baddb-6691-4d9e-9ac1-98d407821d64"
		uuidUnknown   = "99999999-9999-4999-8999-999999999999"
	)

	tmp := t.TempDir()
	paths := config.ResolvePathsWithEnv(tmp, "linux", 1000)
	_ = paths.EnsureDirs()
	wsDir := filepath.Join(tmp, "repo")
	_ = os.MkdirAll(wsDir, 0o755)

	cfg := config.DefaultConfig()
	cfg.NodeName = "sync-node"
	cfg.Workspaces = []config.WorkspaceConfig{
		{ID: "ws_sync", Name: "SyncWS", Path: wsDir, DefaultEngine: "rec"},
	}
	_ = config.EnsureNodeKeys(cfg)
	secret, _ := auth.GenerateAccessSecret()
	cfg.AccessSecretHash, _ = auth.HashAccessSecret(secret)
	_ = config.Save(paths.ConfigFile, cfg)

	store, err := protocol.OpenStore(protocol.StoreOptions{DBPath: paths.DBFile, NodeID: cfg.NodeID})
	if err != nil {
		t.Fatalf("OpenStore: %v", err)
	}
	defer store.Close()

	hub := protocol.NewHub(store, protocol.HubOptions{CoalesceWindow: 10 * time.Millisecond})
	defer hub.Close()

	vaultStore, err := vault.NewStore("", vault.ModeRAMOnly)
	if err != nil {
		t.Fatalf("vault.NewStore: %v", err)
	}
	pAnthJSON, _ := json.Marshal(vault.ProviderEntry{
		ID:     "p-anthropic",
		Kind:   "anthropic",
		Models: []vault.ModelEntry{{ID: "claude-sonnet-4-6", LocalID: uuidAnthropic}},
	})
	pOaiJSON, _ := json.Marshal(vault.ProviderEntry{
		ID:     "p-openai",
		Kind:   "openai",
		Models: []vault.ModelEntry{{ID: "gpt-5.3-codex", LocalID: uuidOpenAI}},
	})
	if _, err := vaultStore.ApplySnapshot([]vault.SyncEntity{
		{EntityID: "provider:p-anthropic", Kind: "provider", Payload: pAnthJSON},
		{EntityID: "provider:p-openai", Kind: "provider", Payload: pOaiJSON},
	}); err != nil {
		t.Fatalf("ApplySnapshot: %v", err)
	}

	tokMgr := vault.NewTokenManager()
	var apiSrv *Server
	authMgr, err := auth.NewManager(auth.ManagerOptions{
		Config:       cfg,
		ConfigPath:   paths.ConfigFile,
		DB:           store.DB(),
		CertPin:      "sha256/TESTPIN",
		CertPinShort: "A1B2-C3D4",
		Capabilities: func() map[string]any { return apiSrv.CapabilitiesPayload() },
	})
	if err != nil {
		t.Fatalf("auth.NewManager: %v", err)
	}

	recAdapter := &recordingAdapter{}
	reg := engine.NewRegistry()
	reg.Register(recAdapter)

	apiSrv = NewServer(Options{
		Config:     cfg,
		ConfigPath: paths.ConfigFile,
		Paths:      paths,
		Auth:       authMgr,
		Store:      store,
		Hub:        hub,
		Vault:      vaultStore,
		Tokens:     tokMgr,
		Engines:    reg,
	})
	defer apiSrv.Shutdown(context.Background())

	// 1. Unit assertions for resolveProviderAndModel.
	for _, tc := range []struct {
		ref      string
		wantProv string
		wantMod  string
	}{
		{"p-openai/gpt-5.3-codex", "p-openai", "gpt-5.3-codex"},
		{"p-openai/" + uuidOpenAI, "p-openai", "gpt-5.3-codex"},
		{uuidOpenAI, "p-openai", "gpt-5.3-codex"},
		{"gpt-5.3-codex", "p-openai", "gpt-5.3-codex"},
		{uuidUnknown, "p-anthropic", "claude-sonnet-4-6"},
		{"p-openai/" + uuidUnknown, "p-openai", "gpt-5.3-codex"},
	} {
		gotP, gotM := apiSrv.resolveProviderAndModel(tc.ref)
		if gotP != tc.wantProv || gotM != tc.wantMod {
			t.Fatalf("resolveProviderAndModel(%q) = (%q, %q), want (%q, %q)", tc.ref, gotP, gotM, tc.wantProv, tc.wantMod)
		}
	}

	ts := httptest.NewServer(apiSrv.Handler())
	defer ts.Close()

	// Auth device.
	devEdPub, devEdPriv, _ := ed25519.GenerateKey(rand.Reader)
	devXPriv, _ := ecdh.X25519().GenerateKey(rand.Reader)
	devID := "dev_sync_1"
	connBody, _ := json.Marshal(auth.ConnectRequest{
		AccessSecret: secret,
		DeviceID:     devID,
		Name:         "Phone",
		Platform:     "ios",
		Ed25519Pub:   base64.RawURLEncoding.EncodeToString(devEdPub),
		X25519Pub:    base64.RawURLEncoding.EncodeToString(devXPriv.PublicKey().Bytes()),
	})
	resp, err := http.Post(ts.URL+"/api/v1/auth/connect", "application/json", bytes.NewReader(connBody))
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("connect failed: resp=%v err=%v", resp, err)
	}
	var connResp auth.ConnectResponse
	_ = json.NewDecoder(resp.Body).Decode(&connResp)
	_ = resp.Body.Close()

	doAuthed := func(method, target string, body []byte) *http.Response {
		t.Helper()
		req, err := http.NewRequest(method, ts.URL+target, bytes.NewReader(body))
		if err != nil {
			t.Fatalf("new req: %v", err)
		}
		if len(body) > 0 {
			req.Header.Set("Content-Type", "application/json")
		}
		dpop, err := auth.SignDPoPHeader(devID, devEdPriv, method, req.URL.Path, time.Now().Unix(), "")
		if err != nil {
			t.Fatalf("SignDPoPHeader: %v", err)
		}
		req.Header.Set("Authorization", "Bearer "+connResp.AccessToken)
		req.Header.Set(auth.DPoPHeaderName, dpop)
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("do %s %s: %v", method, target, err)
		}
		return r
	}

	// Subscribe to _node broadcast stream.
	sub, err := hub.Subscribe(protocol.NodeSessionID, 0)
	if err != nil {
		t.Fatalf("Subscribe _node: %v", err)
	}
	defer sub.Cancel()

	// 2. Create session with local UUID model_ref and empty title -> session.created on _node.
	createResp := doAuthed(http.MethodPost, "/api/v1/sessions", []byte(`{"workspace_id":"ws_sync","engine_id":"rec","model_ref":"`+uuidOpenAI+`"}`))
	if createResp.StatusCode != http.StatusCreated {
		t.Fatalf("create session status %d", createResp.StatusCode)
	}
	var sess protocol.Session
	_ = json.NewDecoder(createResp.Body).Decode(&sess)
	_ = createResp.Body.Close()

	drainNode := func() []protocol.EventEnvelope {
		var out []protocol.EventEnvelope
		for {
			select {
			case ev := <-sub.Live:
				out = append(out, ev)
			default:
				return out
			}
		}
	}

	nodeEvs := drainNode()
	var sawCreated bool
	for _, ev := range nodeEvs {
		if ev.Type == protocol.EventSessionCreated {
			sawCreated = true
		}
	}
	if !sawCreated {
		t.Fatalf("expected session.created on _node, got %+v", nodeEvs)
	}

	// 3. Start turn 1 via REST with client_msg_id -> auto-title + normalized model_ref + turn.started payload + worker 1.
	t1Resp := doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/turns", []byte(`{"prompt":"  Fix   the login bug in auth.go  ","client_msg_id":"cmsg-turn-1"}`))
	if t1Resp.StatusCode != http.StatusAccepted {
		t.Fatalf("start turn 1 status %d", t1Resp.StatusCode)
	}
	_ = t1Resp.Body.Close()

	gotSess, err := store.GetSession(sess.SessionID)
	if err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if gotSess.Title != "Fix the login bug in auth.go" {
		t.Fatalf("expected auto-title, got %q", gotSess.Title)
	}
	if gotSess.ModelRef != "p-openai/gpt-5.3-codex" {
		t.Fatalf("expected normalized model_ref p-openai/gpt-5.3-codex, got %q", gotSess.ModelRef)
	}
	if len(recAdapter.workers) != 1 || recAdapter.workers[0].providerID != "p-openai" || recAdapter.workers[0].modelID != "gpt-5.3-codex" {
		t.Fatalf("unexpected worker 1: %+v", recAdapter.workers)
	}
	if len(recAdapter.workers[0].turns) != 1 || recAdapter.workers[0].turns[0].ClientMsgID != "cmsg-turn-1" {
		t.Fatalf("expected client_msg_id forwarded to TurnRequest: %+v", recAdapter.workers[0].turns)
	}

	evsAfterT1, _ := store.ListEventsAfter(sess.SessionID, 0, 50)
	var sawTurnStarted bool
	for _, ev := range evsAfterT1 {
		if ev.Type == protocol.EventTurnStarted {
			var p map[string]any
			_ = json.Unmarshal(ev.Payload, &p)
			if p["prompt"] == "  Fix   the login bug in auth.go  " && p["client_msg_id"] == "cmsg-turn-1" && p["model_ref"] == "p-openai/gpt-5.3-codex" {
				sawTurnStarted = true
			}
		}
	}
	if !sawTurnStarted {
		t.Fatalf("expected turn.started with prompt/client_msg_id/model_ref, got %+v", evsAfterT1)
	}

	// Simulate turn 1 completion so turn 2 starts immediately instead of auto-enqueueing behind an active turn.
	apiSrv.handleEngineEvent(sess.SessionID, engine.Event{Type: protocol.EventTurnCompleted})

	// 4. Start turn 2 with a different provider -> closes worker 1 and creates worker 2 resuming threadID.
	t2Resp := doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/turns", []byte(`{"prompt":"switch provider","model_ref":"p-anthropic/claude-sonnet-4-6","client_msg_id":"cmsg-turn-2"}`))
	if t2Resp.StatusCode != http.StatusAccepted {
		t.Fatalf("start turn 2 status %d", t2Resp.StatusCode)
	}
	_ = t2Resp.Body.Close()

	if len(recAdapter.workers) != 2 {
		t.Fatalf("expected worker recreation on provider switch, got %d workers", len(recAdapter.workers))
	}
	if !recAdapter.workers[0].closed {
		t.Fatalf("expected previous worker to be closed on provider switch")
	}
	if recAdapter.workers[1].providerID != "p-anthropic" || recAdapter.workers[1].modelID != "claude-sonnet-4-6" {
		t.Fatalf("unexpected worker 2: %+v", recAdapter.workers[1])
	}
	if len(recAdapter.workers[1].resumed) != 1 || recAdapter.workers[1].resumed[0] != "thr_rec_1" {
		t.Fatalf("expected worker 2 to ResumeThread(thr_rec_1), got %v", recAdapter.workers[1].resumed)
	}

	// 5. PATCH /api/v1/sessions/{sid} updates metadata and broadcasts session.updated.
	_ = drainNode()
	patchResp := doAuthed(http.MethodPatch, "/api/v1/sessions/"+sess.SessionID, []byte(`{"title":"Custom Title","approval_policy":"plan"}`))
	if patchResp.StatusCode != http.StatusOK {
		t.Fatalf("PATCH session status %d", patchResp.StatusCode)
	}
	var patched protocol.Session
	_ = json.NewDecoder(patchResp.Body).Decode(&patched)
	_ = patchResp.Body.Close()
	if patched.Title != "Custom Title" || patched.ApprovalPolicy != "plan" {
		t.Fatalf("unexpected PATCH response: %+v", patched)
	}

	nodeEvs = drainNode()
	var sawUpdated bool
	for _, ev := range nodeEvs {
		if ev.Type == protocol.EventSessionUpdated {
			sawUpdated = true
		}
	}
	if !sawUpdated {
		t.Fatalf("expected session.updated after PATCH, got %+v", nodeEvs)
	}

	// 6. Paginated GET /api/v1/sessions/{sid}/events returns events, head_seq, has_more.
	var pageSeq int64
	var totalRead int
	var headSeq int64
	for pages := 0; pages < 10; pages++ {
		r := doAuthed(http.MethodGet, "/api/v1/sessions/"+sess.SessionID+"/events?after_seq="+strings.TrimSpace(jsonNumber(pageSeq))+"&limit=2", nil)
		if r.StatusCode != http.StatusOK {
			t.Fatalf("events page status %d", r.StatusCode)
		}
		var body struct {
			Events  []protocol.EventEnvelope `json:"events"`
			HeadSeq int64                    `json:"head_seq"`
			HasMore bool                     `json:"has_more"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		_ = r.Body.Close()
		if pages == 0 && (!body.HasMore || len(body.Events) != 2 || body.HeadSeq <= 2) {
			t.Fatalf("expected first page to have 2 events and has_more=true, got len=%d head=%d more=%v", len(body.Events), body.HeadSeq, body.HasMore)
		}
		headSeq = body.HeadSeq
		for _, ev := range body.Events {
			if ev.Seq <= pageSeq {
				t.Fatalf("non-monotonic seq %d after %d", ev.Seq, pageSeq)
			}
			pageSeq = ev.Seq
			totalRead++
		}
		if !body.HasMore {
			break
		}
	}
	if int64(totalRead) != headSeq || pageSeq != headSeq {
		t.Fatalf("pagination mismatch: totalRead=%d pageSeq=%d headSeq=%d", totalRead, pageSeq, headSeq)
	}

	emptyResp := doAuthed(http.MethodGet, "/api/v1/sessions/ses_missing/events", nil)
	var emptyBody map[string]any
	_ = json.NewDecoder(emptyResp.Body).Decode(&emptyBody)
	_ = emptyResp.Body.Close()
	if arr, ok := emptyBody["events"].([]any); !ok || len(arr) != 0 {
		t.Fatalf("expected empty events array (not null), got %#v", emptyBody["events"])
	}
	if emptyBody["has_more"] != false || emptyBody["head_seq"] != float64(0) {
		t.Fatalf("unexpected empty bounds: %#v", emptyBody)
	}

	// 7. session.update RPC works and broadcasts session.updated.
	_ = drainNode()
	rpcResp := doAuthed(http.MethodPost, "/api/v1/rpc", []byte(`{"id":"u1","method":"session.update","params":{"session_id":"`+sess.SessionID+`","title":"RPC Title"}}`))
	if rpcResp.StatusCode != http.StatusOK {
		t.Fatalf("session.update rpc status %d", rpcResp.StatusCode)
	}
	_ = rpcResp.Body.Close()
	if afterRPC, _ := store.GetSession(sess.SessionID); afterRPC.Title != "RPC Title" {
		t.Fatalf("expected RPC Title, got %q", afterRPC.Title)
	}

	// 8. DELETE archives session and broadcasts session.archived on _node.
	_ = drainNode()
	delResp := doAuthed(http.MethodDelete, "/api/v1/sessions/"+sess.SessionID, nil)
	if delResp.StatusCode != http.StatusOK {
		t.Fatalf("delete session status %d", delResp.StatusCode)
	}
	_ = delResp.Body.Close()
	nodeEvs = drainNode()
	var sawArchived bool
	for _, ev := range nodeEvs {
		if ev.Type == protocol.EventSessionArchived {
			var p map[string]any
			_ = json.Unmarshal(ev.Payload, &p)
			if p["session_id"] == sess.SessionID {
				sawArchived = true
			}
		}
	}
	if !sawArchived {
		t.Fatalf("expected session.archived on _node, got %+v", nodeEvs)
	}
}

func TestV210AgentsSkillsWorkspacesGitPRAndWorkerRestart(t *testing.T) {
	tmp := t.TempDir()
	paths := config.ResolvePathsWithEnv(tmp, "linux", 1000)
	if err := paths.EnsureDirs(); err != nil {
		t.Fatalf("EnsureDirs: %v", err)
	}
	cfg := config.DefaultConfig()
	cfg.NodeName = "v210-node"
	cfg.Workspaces = []config.WorkspaceConfig{} // intentionally empty to test _none fallback!
	_ = config.EnsureNodeKeys(cfg)
	secret, _ := auth.GenerateAccessSecret()
	cfg.AccessSecretHash, _ = auth.HashAccessSecret(secret)
	_ = config.Save(paths.ConfigFile, cfg)

	store, err := protocol.OpenStore(protocol.StoreOptions{DBPath: paths.DBFile, NodeID: cfg.NodeID})
	if err != nil {
		t.Fatalf("OpenStore: %v", err)
	}
	defer store.Close()

	hub := protocol.NewHub(store, protocol.HubOptions{CoalesceWindow: 10 * time.Millisecond})
	defer hub.Close()

	vaultStore, err := vault.NewStore(paths.VaultDir, vault.ModeMachineSealed)
	if err != nil {
		t.Fatalf("vault.NewStore: %v", err)
	}
	const ghPAT = "ghp_api_test_secret_token_888"
	ghPayload, _ := json.Marshal(vault.GitHubAuthEntry{Token: ghPAT, Username: "devuser", Email: "dev@example.com"})
	_, _, _ = vaultStore.ApplyDelta([]vault.SyncEntity{{EntityID: "github_auth:default", Kind: "github_auth", Payload: ghPayload}})

	recAdapter := &recordingAdapter{}
	reg := engine.NewRegistry()
	reg.Register(recAdapter)
	reg.Register(&engine.MockAdapter{})

	var apiSrv *Server
	authMgr, err := auth.NewManager(auth.ManagerOptions{
		Config:       cfg,
		ConfigPath:   paths.ConfigFile,
		DB:           store.DB(),
		CertPin:      "sha256/TEST",
		CertPinShort: "TEST-PIN",
		Capabilities: func() map[string]any { return apiSrv.CapabilitiesPayload() },
	})
	if err != nil {
		t.Fatalf("auth.NewManager: %v", err)
	}
	apiSrv = NewServer(Options{
		Config:     cfg,
		ConfigPath: paths.ConfigFile,
		Paths:      paths,
		Auth:       authMgr,
		Store:      store,
		Hub:        hub,
		Vault:      vaultStore,
		Tokens:     vault.NewTokenManager(),
		Engines:    reg,
	})
	defer apiSrv.Shutdown(context.Background())

	ts := httptest.NewServer(apiSrv.Handler())
	defer ts.Close()

	devEdPub, devEdPriv, _ := ed25519.GenerateKey(rand.Reader)
	devXPriv, _ := ecdh.X25519().GenerateKey(rand.Reader)
	devID := "dev_v210"
	connBody, _ := json.Marshal(auth.ConnectRequest{
		AccessSecret: secret,
		DeviceID:     devID,
		Name:         "Desktop",
		Platform:     "macos",
		Ed25519Pub:   base64.RawURLEncoding.EncodeToString(devEdPub),
		X25519Pub:    base64.RawURLEncoding.EncodeToString(devXPriv.PublicKey().Bytes()),
	})
	resp, err := http.Post(ts.URL+"/api/v1/auth/connect", "application/json", bytes.NewReader(connBody))
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("connect failed: %v %v", resp, err)
	}
	var connResp auth.ConnectResponse
	_ = json.NewDecoder(resp.Body).Decode(&connResp)
	_ = resp.Body.Close()

	doAuthed := func(method, target string, body []byte) *http.Response {
		t.Helper()
		req, _ := http.NewRequest(method, ts.URL+target, bytes.NewReader(body))
		if len(body) > 0 {
			req.Header.Set("Content-Type", "application/json")
		}
		dpop, _ := auth.SignDPoPHeader(devID, devEdPriv, method, req.URL.Path, time.Now().Unix(), "")
		req.Header.Set("Authorization", "Bearer "+connResp.AccessToken)
		req.Header.Set(auth.DPoPHeaderName, dpop)
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("do %s %s: %v", method, target, err)
		}
		return r
	}

	// 1. Capabilities reports default PackVersion 2.10.0 & new features.
	capResp := doAuthed(http.MethodGet, "/api/v1/node/capabilities", nil)
	var caps map[string]any
	_ = json.NewDecoder(capResp.Body).Decode(&caps)
	_ = capResp.Body.Close()
	if caps["pack_version"] != "2.10.0" {
		t.Fatalf("expected pack_version 2.10.0, got %v", caps["pack_version"])
	}

	// 2. _none scratch workspace works automatically when no workspaces exist.
	noneSessResp := doAuthed(http.MethodPost, "/api/v1/sessions", []byte(`{"workspace_id":"_none","engine_id":"mock","execution_tier":"ultra","reasoning_effort":"high","pinned":true}`))
	if noneSessResp.StatusCode != http.StatusCreated {
		t.Fatalf("create _none session status %d", noneSessResp.StatusCode)
	}
	var noneSess protocol.Session
	_ = json.NewDecoder(noneSessResp.Body).Decode(&noneSess)
	_ = noneSessResp.Body.Close()
	if noneSess.WorkspaceID != "_none" || noneSess.ExecutionTier != "ultra" || noneSess.ReasoningEffort != "high" || !noneSess.Pinned {
		t.Fatalf("unexpected _none session: %+v", noneSess)
	}

	// 3. Skills CRUD + escaped frontmatter + sync to codex_home/skills.
	createSkillResp := doAuthed(http.MethodPost, "/api/v1/skills", []byte(`{"slug":"lint-go","name":"Lint \"Go\"","description":"Run go vet","content":"Always run go vet."}`))
	if createSkillResp.StatusCode != http.StatusCreated {
		t.Fatalf("create skill status %d", createSkillResp.StatusCode)
	}
	_ = createSkillResp.Body.Close()

	// Create workspace with mode=create and git_init=true.
	newWsPath := filepath.Join(tmp, "proj-new")
	addWsResp := doAuthed(http.MethodPost, "/api/v1/workspaces", []byte(`{"id":"ws_new","name":"ProjNew","path":"`+newWsPath+`","mode":"create","git_init":true}`))
	if addWsResp.StatusCode != http.StatusCreated {
		t.Fatalf("create workspace status %d", addWsResp.StatusCode)
	}
	_ = addWsResp.Body.Close()

	// List skills -> includes lint-go enabled with unquoted name; disable it via PUT; verify deleted cleanly.
	listSkillsResp := doAuthed(http.MethodGet, "/api/v1/skills?workspace_id=ws_new", nil)
	var skillsOut struct {
		Skills []SkillItem `json:"skills"`
	}
	_ = json.NewDecoder(listSkillsResp.Body).Decode(&skillsOut)
	_ = listSkillsResp.Body.Close()
	if len(skillsOut.Skills) == 0 || skillsOut.Skills[0].Slug != "lint-go" || skillsOut.Skills[0].Name != `Lint "Go"` || !skillsOut.Skills[0].Enabled {
		t.Fatalf("unexpected skills list: %+v", skillsOut.Skills)
	}

	// 4. Ultra turn with 0 real sub-agent invocations produces 0 sub-agents!
	ultraTurnResp := doAuthed(http.MethodPost, "/api/v1/sessions/"+noneSess.SessionID+"/turns", []byte(`{"prompt":"Analyze scratch workspace","execution_tier":"ultra"}`))
	if ultraTurnResp.StatusCode != http.StatusAccepted {
		t.Fatalf("ultra turn status %d", ultraTurnResp.StatusCode)
	}
	_ = ultraTurnResp.Body.Close()

	agResp := doAuthed(http.MethodGet, "/api/v1/sessions/"+noneSess.SessionID+"/agents", nil)
	var agOut struct {
		Agents      []protocol.AgentRecord `json:"agents"`
		ActiveCount int                    `json:"active_count"`
		TotalCount  int                    `json:"total_count"`
		Tier        string                 `json:"execution_tier"`
	}
	_ = json.NewDecoder(agResp.Body).Decode(&agOut)
	_ = agResp.Body.Close()
	if agOut.TotalCount != 0 || agOut.ActiveCount != 0 || agOut.Tier != "ultra" {
		t.Fatalf("expected 0 synthetic Ultra agents on turn start, got %+v", agOut)
	}
	allAgResp := doAuthed(http.MethodGet, "/api/v1/agents", nil)
	var allAg struct {
		TotalCount int `json:"total_count"`
	}
	_ = json.NewDecoder(allAgResp.Body).Decode(&allAg)
	_ = allAgResp.Body.Close()
	if allAg.TotalCount != 0 {
		t.Fatalf("expected 0 synthetic Ultra agents globally, got %d", allAg.TotalCount)
	}

	// Spawn real helper agent via RPC and verify it is visible ONLY in noneSess.
	spawnResp := doAuthed(http.MethodPost, "/api/v1/rpc", []byte(`{"id":"sp1","method":"agent.spawn","params":{"session_id":"`+noneSess.SessionID+`","name":"Helper","role":"researcher","prompt":"inspect"}}`))
	if spawnResp.StatusCode != 200 {
		t.Fatalf("agent.spawn rpc status %d", spawnResp.StatusCode)
	}
	_ = spawnResp.Body.Close()
	agAfterSpawn := doAuthed(http.MethodGet, "/api/v1/sessions/"+noneSess.SessionID+"/agents", nil)
	var spawnedOut struct {
		Agents     []protocol.AgentRecord `json:"agents"`
		TotalCount int                    `json:"total_count"`
	}
	_ = json.NewDecoder(agAfterSpawn.Body).Decode(&spawnedOut)
	_ = agAfterSpawn.Body.Close()
	if spawnedOut.TotalCount != 1 || spawnedOut.Agents[0].Name != "Helper" {
		t.Fatalf("expected 1 spawned Helper agent in session, got %+v", spawnedOut)
	}

	// Disable & delete skill.
	putSkResp := doAuthed(http.MethodPut, "/api/v1/skills/lint-go", []byte(`{"enabled":false,"content":"Updated body."}`))
	if putSkResp.StatusCode != 200 {
		t.Fatalf("PUT skill status %d", putSkResp.StatusCode)
	}
	_ = putSkResp.Body.Close()
	delSkResp := doAuthed(http.MethodDelete, "/api/v1/skills/lint-go", nil)
	if delSkResp.StatusCode != 200 {
		t.Fatalf("DELETE skill status %d", delSkResp.StatusCode)
	}
	_ = delSkResp.Body.Close()

	// 5. Worker restarts when approvalPolicy sandbox class, executionTier, or reasoningEffort changes!
	recSessResp := doAuthed(http.MethodPost, "/api/v1/sessions", []byte(`{"workspace_id":"ws_new","engine_id":"rec","approval_policy":"ask","execution_tier":"standard","reasoning_effort":"medium"}`))
	var recSess protocol.Session
	_ = json.NewDecoder(recSessResp.Body).Decode(&recSess)
	_ = recSessResp.Body.Close()

	_ = doAuthed(http.MethodPost, "/api/v1/sessions/"+recSess.SessionID+"/turns", []byte(`{"prompt":"t1"}`)).Body.Close()
	apiSrv.handleEngineEvent(recSess.SessionID, engine.Event{Type: protocol.EventTurnCompleted})
	_ = doAuthed(http.MethodPost, "/api/v1/sessions/"+recSess.SessionID+"/turns", []byte(`{"prompt":"t2","approval_policy":"full_bypass"}`)).Body.Close()
	apiSrv.handleEngineEvent(recSess.SessionID, engine.Event{Type: protocol.EventTurnCompleted})
	_ = doAuthed(http.MethodPost, "/api/v1/sessions/"+recSess.SessionID+"/turns", []byte(`{"prompt":"t3","execution_tier":"ultra"}`)).Body.Close()
	apiSrv.handleEngineEvent(recSess.SessionID, engine.Event{Type: protocol.EventTurnCompleted})
	_ = doAuthed(http.MethodPost, "/api/v1/sessions/"+recSess.SessionID+"/turns", []byte(`{"prompt":"t4","reasoning_effort":"xhigh"}`)).Body.Close()
	if len(recAdapter.workers) != 4 {
		t.Fatalf("expected worker restarts on policy/tier/effort changes (4 workers), got %d", len(recAdapter.workers))
	}

	// 6. Git stage, commit, branches, checkout, diff totals, and mock GitHub PR creation.
	_ = os.WriteFile(filepath.Join(newWsPath, "note.md"), []byte("# Hello\nLine 2\n"), 0o644)
	diffResp := doAuthed(http.MethodGet, "/api/v1/workspaces/ws_new/git/diff", nil)
	var diffOut map[string]any
	_ = json.NewDecoder(diffResp.Body).Decode(&diffOut)
	_ = diffResp.Body.Close()
	if diffOut["files_changed"] != float64(1) || diffOut["total_additions"] != float64(2) {
		t.Fatalf("unexpected git diff summary: %+v", diffOut)
	}
	stResp := doAuthed(http.MethodPost, "/api/v1/workspaces/ws_new/git/stage", []byte(`{"all":true}`))
	if stResp.StatusCode != 200 {
		t.Fatalf("git stage status %d", stResp.StatusCode)
	}
	_ = stResp.Body.Close()
	cmResp := doAuthed(http.MethodPost, "/api/v1/workspaces/ws_new/git/commit", []byte(`{"message":"add note"}`))
	if cmResp.StatusCode != 200 {
		t.Fatalf("git commit status %d", cmResp.StatusCode)
	}
	_ = cmResp.Body.Close()
	_ = doAuthed(http.MethodPost, "/api/v1/workspaces/ws_new/git/checkout", []byte(`{"branch":"feat/pr","create":true}`)).Body.Close()
	brResp := doAuthed(http.MethodGet, "/api/v1/workspaces/ws_new/git/branches", nil)
	if brResp.StatusCode != 200 {
		t.Fatalf("git branches status %d", brResp.StatusCode)
	}
	_ = brResp.Body.Close()

	// Add GitHub remote URL (without token) and test /github/pr against httptest GitHub mock.
	var sawAuth string
	ghMock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		sawAuth = r.Header.Get("Authorization")
		if r.URL.Path == "/repos/mizaawa/demo/pulls" && r.Method == http.MethodPost {
			writeJSON(w, http.StatusCreated, map[string]any{
				"number":   42,
				"title":    "Add note",
				"html_url": "https://github.com/mizaawa/demo/pull/42",
				"state":    "open",
			})
			return
		}
		http.NotFound(w, r)
	}))
	defer ghMock.Close()

	_ = os.WriteFile(filepath.Join(newWsPath, ".git", "config"), []byte("[core]\n\trepositoryformatversion = 0\n[remote \"origin\"]\n\turl = https://github.com/mizaawa/demo.git\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n"), 0o644)

	// Security regression check: overriding api_base while using vaulted PAT MUST be rejected with 403!
	exfilResp := doAuthed(http.MethodPost, "/api/v1/workspaces/ws_new/github/pr", []byte(`{"title":"Exfil","base":"main","skip_push":true,"api_base":"https://evil.example"}`))
	if exfilResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 when overriding api_base with vaulted PAT, got %d", exfilResp.StatusCode)
	}
	_ = exfilResp.Body.Close()

	// Pin mock APIBase in vault to test legitimate PR creation with vaulted PAT.
	ghMockPayload, _ := json.Marshal(vault.GitHubAuthEntry{Token: ghPAT, Username: "devuser", Email: "dev@example.com", APIBase: ghMock.URL})
	_, _, _ = vaultStore.ApplyDelta([]vault.SyncEntity{{EntityID: "github_auth:default", Kind: "github_auth", Payload: ghMockPayload}})

	prResp := doAuthed(http.MethodPost, "/api/v1/workspaces/ws_new/github/pr", []byte(`{"title":"Add note","body":"desc","base":"main","skip_push":true}`))
	if prResp.StatusCode != http.StatusCreated {
		t.Fatalf("github/pr status %d", prResp.StatusCode)
	}
	var prOut map[string]any
	_ = json.NewDecoder(prResp.Body).Decode(&prOut)
	_ = prResp.Body.Close()
	if prOut["number"] != float64(42) || sawAuth != "Bearer "+ghPAT {
		t.Fatalf("unexpected PR response: %+v auth=%q", prOut, sawAuth)
	}

	// Delete workspace.
	delWsResp := doAuthed(http.MethodDelete, "/api/v1/workspaces/ws_new", nil)
	if delWsResp.StatusCode != 200 {
		t.Fatalf("delete workspace status %d", delWsResp.StatusCode)
	}
	_ = delWsResp.Body.Close()
}

func TestV22ReasoningEffortSyncAndSkillsHardening(t *testing.T) {
	tmp := t.TempDir()
	paths := config.ResolvePathsWithEnv(tmp, "linux", 1000)
	// Intentionally skip creating paths.SkillsDir to verify fresh-node 200 {"skills":[]}.
	if err := os.MkdirAll(filepath.Dir(paths.DBFile), 0o755); err != nil {
		t.Fatalf("mkdir db dir: %v", err)
	}
	if err := os.RemoveAll(paths.SkillsDir); err != nil {
		t.Fatalf("remove skills dir: %v", err)
	}
	cfg := config.DefaultConfig()
	cfg.NodeName = "v22-node"
	cfg.Workspaces = []config.WorkspaceConfig{}
	_ = config.EnsureNodeKeys(cfg)
	secret, _ := auth.GenerateAccessSecret()
	cfg.AccessSecretHash, _ = auth.HashAccessSecret(secret)
	_ = config.Save(paths.ConfigFile, cfg)

	store, err := protocol.OpenStore(protocol.StoreOptions{DBPath: paths.DBFile, NodeID: cfg.NodeID})
	if err != nil {
		t.Fatalf("OpenStore: %v", err)
	}
	defer store.Close()

	hub := protocol.NewHub(store, protocol.HubOptions{CoalesceWindow: 10 * time.Millisecond})
	defer hub.Close()

	recAdapter := &recordingAdapter{}
	reg := engine.NewRegistry()
	reg.Register(recAdapter)
	reg.Register(&engine.MockAdapter{})

	var apiSrv *Server
	authMgr, err := auth.NewManager(auth.ManagerOptions{
		Config:       cfg,
		ConfigPath:   paths.ConfigFile,
		DB:           store.DB(),
		CertPin:      "sha256/TEST",
		CertPinShort: "TEST-PIN",
		Capabilities: func() map[string]any { return apiSrv.CapabilitiesPayload() },
	})
	if err != nil {
		t.Fatalf("auth.NewManager: %v", err)
	}
	apiSrv = NewServer(Options{
		Config:     cfg,
		ConfigPath: paths.ConfigFile,
		Paths:      paths,
		Auth:       authMgr,
		Store:      store,
		Hub:        hub,
		Engines:    reg,
	})
	defer apiSrv.Shutdown(context.Background())

	ts := httptest.NewServer(apiSrv.Handler())
	defer ts.Close()

	devEdPub, devEdPriv, _ := ed25519.GenerateKey(rand.Reader)
	devXPriv, _ := ecdh.X25519().GenerateKey(rand.Reader)
	devID := "dev_v220"
	connBody, _ := json.Marshal(auth.ConnectRequest{
		AccessSecret: secret,
		DeviceID:     devID,
		Name:         "Desktop",
		Platform:     "macos",
		Ed25519Pub:   base64.RawURLEncoding.EncodeToString(devEdPub),
		X25519Pub:    base64.RawURLEncoding.EncodeToString(devXPriv.PublicKey().Bytes()),
	})
	resp, err := http.Post(ts.URL+"/api/v1/auth/connect", "application/json", bytes.NewReader(connBody))
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("connect failed: %v %v", resp, err)
	}
	var connResp auth.ConnectResponse
	_ = json.NewDecoder(resp.Body).Decode(&connResp)
	_ = resp.Body.Close()

	doAuthed := func(method, target string, body []byte) *http.Response {
		t.Helper()
		req, _ := http.NewRequest(method, ts.URL+target, bytes.NewReader(body))
		if len(body) > 0 {
			req.Header.Set("Content-Type", "application/json")
		}
		dpop, _ := auth.SignDPoPHeader(devID, devEdPriv, method, req.URL.Path, time.Now().Unix(), "")
		req.Header.Set("Authorization", "Bearer "+connResp.AccessToken)
		req.Header.Set(auth.DPoPHeaderName, dpop)
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("do %s %s: %v", method, target, err)
		}
		return r
	}

	// 1. Skills 404 hardening: fresh node with no SkillsDir handles /skills, /skills/, _none, and .
	for _, path := range []string{
		"/api/v1/skills",
		"/api/v1/skills/",
		"/api/v1/skills?workspace_id=_none",
		"/api/v1/skills?workspace_id=.",
	} {
		skResp := doAuthed(http.MethodGet, path, nil)
		if skResp.StatusCode != http.StatusOK {
			t.Fatalf("GET %s status = %d, want 200", path, skResp.StatusCode)
		}
		var out struct {
			Skills []SkillItem `json:"skills"`
		}
		if err := json.NewDecoder(skResp.Body).Decode(&out); err != nil {
			t.Fatalf("decode %s: %v", path, err)
		}
		_ = skResp.Body.Close()
		if out.Skills == nil {
			t.Fatalf("GET %s returned nil skills slice, want []", path)
		}
	}

	// 2. session.create default reasoning_effort is "high" and execution_tier is "standard".
	createDef := doAuthed(http.MethodPost, "/api/v1/sessions", []byte(`{"workspace_id":"_none","engine_id":"rec"}`))
	if createDef.StatusCode != http.StatusCreated {
		t.Fatalf("create default session status %d", createDef.StatusCode)
	}
	var defSess protocol.Session
	_ = json.NewDecoder(createDef.Body).Decode(&defSess)
	_ = createDef.Body.Close()
	if defSess.ReasoningEffort != "high" || defSess.ExecutionTier != "standard" {
		t.Fatalf("default session effort/tier = %q/%q, want high/standard", defSess.ReasoningEffort, defSess.ExecutionTier)
	}

	// 3. session.create with reasoning_effort="ultra" promotes execution_tier="ultra".
	createUltra := doAuthed(http.MethodPost, "/api/v1/sessions", []byte(`{"workspace_id":"_none","engine_id":"rec","reasoning_effort":"ultra"}`))
	if createUltra.StatusCode != http.StatusCreated {
		t.Fatalf("create ultra session status %d", createUltra.StatusCode)
	}
	var ultraSess protocol.Session
	_ = json.NewDecoder(createUltra.Body).Decode(&ultraSess)
	_ = createUltra.Body.Close()
	if ultraSess.ReasoningEffort != "ultra" || ultraSess.ExecutionTier != "ultra" {
		t.Fatalf("ultra session effort/tier = %q/%q, want ultra/ultra", ultraSess.ReasoningEffort, ultraSess.ExecutionTier)
	}

	// 4. session.update switching back to "high" syncs execution_tier="standard"; "moddle" -> "medium".
	patchHigh := doAuthed(http.MethodPatch, "/api/v1/sessions/"+ultraSess.SessionID, []byte(`{"reasoning_effort":"high"}`))
	if patchHigh.StatusCode != http.StatusOK {
		t.Fatalf("patch high status %d", patchHigh.StatusCode)
	}
	var highSess protocol.Session
	_ = json.NewDecoder(patchHigh.Body).Decode(&highSess)
	_ = patchHigh.Body.Close()
	if highSess.ReasoningEffort != "high" || highSess.ExecutionTier != "standard" {
		t.Fatalf("patch high effort/tier = %q/%q, want high/standard", highSess.ReasoningEffort, highSess.ExecutionTier)
	}

	patchModdle := doAuthed(http.MethodPatch, "/api/v1/sessions/"+ultraSess.SessionID, []byte(`{"reasoning_effort":"moddle"}`))
	if patchModdle.StatusCode != http.StatusOK {
		t.Fatalf("patch moddle status %d", patchModdle.StatusCode)
	}
	var moddleSess protocol.Session
	_ = json.NewDecoder(patchModdle.Body).Decode(&moddleSess)
	_ = patchModdle.Body.Close()
	if moddleSess.ReasoningEffort != "medium" || moddleSess.ExecutionTier != "standard" {
		t.Fatalf("patch moddle effort/tier = %q/%q, want medium/standard", moddleSess.ReasoningEffort, moddleSess.ExecutionTier)
	}

	patchUltra := doAuthed(http.MethodPatch, "/api/v1/sessions/"+ultraSess.SessionID, []byte(`{"reasoning_effort":"ultra"}`))
	if patchUltra.StatusCode != http.StatusOK {
		t.Fatalf("patch ultra status %d", patchUltra.StatusCode)
	}
	var reUltraSess protocol.Session
	_ = json.NewDecoder(patchUltra.Body).Decode(&reUltraSess)
	_ = patchUltra.Body.Close()
	if reUltraSess.ReasoningEffort != "ultra" || reUltraSess.ExecutionTier != "ultra" {
		t.Fatalf("patch ultra effort/tier = %q/%q, want ultra/ultra", reUltraSess.ReasoningEffort, reUltraSess.ExecutionTier)
	}

	// 5. turn.start switching between high and ultra restarts worker with updated execution_tier!
	_ = doAuthed(http.MethodPost, "/api/v1/sessions/"+defSess.SessionID+"/turns", []byte(`{"prompt":"turn high"}`)).Body.Close()
	apiSrv.handleEngineEvent(defSess.SessionID, engine.Event{Type: protocol.EventTurnCompleted})
	_ = doAuthed(http.MethodPost, "/api/v1/sessions/"+defSess.SessionID+"/turns", []byte(`{"prompt":"turn ultra","reasoning_effort":"ultra"}`)).Body.Close()
	apiSrv.handleEngineEvent(defSess.SessionID, engine.Event{Type: protocol.EventTurnCompleted})
	_ = doAuthed(http.MethodPost, "/api/v1/sessions/"+defSess.SessionID+"/turns", []byte(`{"prompt":"turn back high","reasoning_effort":"high"}`)).Body.Close()
	if len(recAdapter.workers) != 3 {
		t.Fatalf("expected 3 worker launches across high -> ultra -> high, got %d", len(recAdapter.workers))
	}
	afterTurns, err := store.GetSession(defSess.SessionID)
	if err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if afterTurns.ReasoningEffort != "high" || afterTurns.ExecutionTier != "standard" {
		t.Fatalf("after switching back to high got effort/tier = %q/%q, want high/standard", afterTurns.ReasoningEffort, afterTurns.ExecutionTier)
	}
}

func TestWorkspaceCreateAndUpdateHardening(t *testing.T) {
	tmp := t.TempDir()
	fakeHome := filepath.Join(tmp, "home")
	if err := os.MkdirAll(fakeHome, 0o755); err != nil {
		t.Fatalf("mkdir fake home: %v", err)
	}
	t.Setenv("HOME", fakeHome)

	paths := config.ResolvePathsWithEnv(tmp, "linux", 1000)
	if err := paths.EnsureDirs(); err != nil {
		t.Fatalf("EnsureDirs: %v", err)
	}
	cfg := config.DefaultConfig()
	cfg.NodeName = "ws-hardening-node"
	cfg.Workspaces = []config.WorkspaceConfig{}
	if err := config.EnsureNodeKeys(cfg); err != nil {
		t.Fatalf("EnsureNodeKeys: %v", err)
	}
	secret, err := auth.GenerateAccessSecret()
	if err != nil {
		t.Fatalf("GenerateAccessSecret: %v", err)
	}
	cfg.AccessSecretHash, _ = auth.HashAccessSecret(secret)
	if err := config.Save(paths.ConfigFile, cfg); err != nil {
		t.Fatalf("config.Save: %v", err)
	}

	store, err := protocol.OpenStore(protocol.StoreOptions{DBPath: paths.DBFile, NodeID: cfg.NodeID})
	if err != nil {
		t.Fatalf("OpenStore: %v", err)
	}
	defer store.Close()

	hub := protocol.NewHub(store, protocol.HubOptions{CoalesceWindow: 10 * time.Millisecond})
	defer hub.Close()

	reg := engine.NewRegistry()
	reg.Register(&engine.MockAdapter{})

	var apiSrv *Server
	authMgr, err := auth.NewManager(auth.ManagerOptions{
		Config:       cfg,
		ConfigPath:   paths.ConfigFile,
		DB:           store.DB(),
		CertPin:      "sha256/TEST",
		CertPinShort: "TEST-PIN",
		Capabilities: func() map[string]any { return apiSrv.CapabilitiesPayload() },
	})
	if err != nil {
		t.Fatalf("auth.NewManager: %v", err)
	}
	apiSrv = NewServer(Options{
		Config:     cfg,
		ConfigPath: paths.ConfigFile,
		Paths:      paths,
		Auth:       authMgr,
		Store:      store,
		Hub:        hub,
		Engines:    reg,
	})
	defer apiSrv.Shutdown(context.Background())

	ts := httptest.NewServer(apiSrv.Handler())
	defer ts.Close()

	devEdPub, devEdPriv, _ := ed25519.GenerateKey(rand.Reader)
	devXPriv, _ := ecdh.X25519().GenerateKey(rand.Reader)
	devID := "dev_ws_test"
	connBody, _ := json.Marshal(auth.ConnectRequest{
		AccessSecret: secret,
		DeviceID:     devID,
		Name:         "Desktop",
		Platform:     "linux",
		Ed25519Pub:   base64.RawURLEncoding.EncodeToString(devEdPub),
		X25519Pub:    base64.RawURLEncoding.EncodeToString(devXPriv.PublicKey().Bytes()),
	})
	resp, err := http.Post(ts.URL+"/api/v1/auth/connect", "application/json", bytes.NewReader(connBody))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("connect failed: resp=%v err=%v", resp, err)
	}
	var connResp auth.ConnectResponse
	_ = json.NewDecoder(resp.Body).Decode(&connResp)
	_ = resp.Body.Close()

	doAuthed := func(method, target string, payload any) (*http.Response, []byte) {
		t.Helper()
		var body []byte
		if payload != nil {
			var mErr error
			body, mErr = json.Marshal(payload)
			if mErr != nil {
				t.Fatalf("marshal %s %s: %v", method, target, mErr)
			}
		}
		req, err := http.NewRequest(method, ts.URL+target, bytes.NewReader(body))
		if err != nil {
			t.Fatalf("new req: %v", err)
		}
		if len(body) > 0 {
			req.Header.Set("Content-Type", "application/json")
		}
		dpop, err := auth.SignDPoPHeader(devID, devEdPriv, method, req.URL.Path, time.Now().Unix(), "")
		if err != nil {
			t.Fatalf("SignDPoPHeader: %v", err)
		}
		req.Header.Set("Authorization", "Bearer "+connResp.AccessToken)
		req.Header.Set(auth.DPoPHeaderName, dpop)
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("do %s %s: %v", method, target, err)
		}
		var buf bytes.Buffer
		_, _ = buf.ReadFrom(r.Body)
		_ = r.Body.Close()
		return r, buf.Bytes()
	}

	// 1. POST mode="create" with new directory, trailing slash, and empty name derives name from base path.
	newDir := filepath.Join(tmp, "alpha-proj")
	r, raw := doAuthed(http.MethodPost, "/api/v1/workspaces", map[string]any{
		"id":   "ws_alpha",
		"path": newDir + "///",
		"mode": "create",
	})
	if r.StatusCode != http.StatusCreated {
		t.Fatalf("create new dir status=%d body=%s", r.StatusCode, raw)
	}
	var wsAlpha config.WorkspaceConfig
	if err := json.Unmarshal(raw, &wsAlpha); err != nil {
		t.Fatalf("decode wsAlpha: %v", err)
	}
	if wsAlpha.Path != newDir || wsAlpha.Name != "alpha-proj" {
		t.Fatalf("unexpected wsAlpha: %+v", wsAlpha)
	}
	if fi, err := os.Stat(newDir); err != nil || !fi.IsDir() {
		t.Fatalf("expected %s to exist as directory", newDir)
	}

	// 2. POST mode="create" rejects duplicate cleaned path already owned by ws_alpha (409),
	//    but succeeds cleanly on an already-existing unregistered directory.
	r, raw = doAuthed(http.MethodPost, "/api/v1/workspaces", map[string]any{
		"id":   "ws_dup_path",
		"path": newDir + "/",
		"mode": "create",
	})
	if r.StatusCode != http.StatusConflict {
		t.Fatalf("duplicate path create status=%d body=%s, want 409", r.StatusCode, raw)
	}
	unregExisting := filepath.Join(tmp, "existing-unreg")
	if err := os.MkdirAll(unregExisting, 0o755); err != nil {
		t.Fatalf("mkdir existing-unreg: %v", err)
	}
	r, raw = doAuthed(http.MethodPost, "/api/v1/workspaces", map[string]any{
		"id":   "ws_existing_ok",
		"path": unregExisting + "/",
		"mode": "create",
	})
	if r.StatusCode != http.StatusCreated {
		t.Fatalf("create existing dir status=%d body=%s", r.StatusCode, raw)
	}
	var wsExistingOK config.WorkspaceConfig
	_ = json.Unmarshal(raw, &wsExistingOK)
	if wsExistingOK.Path != unregExisting || wsExistingOK.Name != "existing-unreg" {
		t.Fatalf("unexpected wsExistingOK: %+v", wsExistingOK)
	}

	// 3. POST with empty mode and create_if_missing=true treats mode as "create", expands ~/..., and trims trailing slash.
	wantHomeProj := filepath.Join(fakeHome, "projects", "beta")
	r, raw = doAuthed(http.MethodPost, "/api/v1/workspaces", map[string]any{
		"id":                "ws_beta",
		"path":              "~/projects/beta/",
		"create_if_missing": true,
		"git_init":          true,
	})
	if r.StatusCode != http.StatusCreated {
		t.Fatalf("create_if_missing empty mode status=%d body=%s", r.StatusCode, raw)
	}
	var wsBeta config.WorkspaceConfig
	_ = json.Unmarshal(raw, &wsBeta)
	if wsBeta.Path != wantHomeProj || wsBeta.Name != "beta" {
		t.Fatalf("unexpected wsBeta: %+v (want path %q)", wsBeta, wantHomeProj)
	}
	if fi, err := os.Stat(filepath.Join(wantHomeProj, ".git")); err != nil || !fi.IsDir() {
		t.Fatalf("expected git repo initialized in %s", wantHomeProj)
	}

	// Create sessions for ws_alpha and ws_beta to verify Store.UpdateWorkspaceSessions scoping.
	r, raw = doAuthed(http.MethodPost, "/api/v1/sessions", map[string]any{
		"workspace_id": "ws_alpha",
		"engine_id":    "mock",
		"title":        "Alpha Session",
	})
	if r.StatusCode != http.StatusCreated {
		t.Fatalf("create alpha session status=%d body=%s", r.StatusCode, raw)
	}
	var alphaSess protocol.Session
	_ = json.Unmarshal(raw, &alphaSess)

	r, raw = doAuthed(http.MethodPost, "/api/v1/sessions", map[string]any{
		"workspace_id": "ws_beta",
		"engine_id":    "mock",
		"title":        "Beta Session",
	})
	if r.StatusCode != http.StatusCreated {
		t.Fatalf("create beta session status=%d body=%s", r.StatusCode, raw)
	}
	var betaSess protocol.Session
	_ = json.Unmarshal(raw, &betaSess)

	// 4. PATCH rejects reserved _none (400) and missing workspace (404).
	r, raw = doAuthed(http.MethodPatch, "/api/v1/workspaces/_none", map[string]any{"name": "Bad"})
	if r.StatusCode != http.StatusBadRequest {
		t.Fatalf("PATCH _none status=%d body=%s, want 400", r.StatusCode, raw)
	}
	r, raw = doAuthed(http.MethodPatch, "/api/v1/workspaces/ws_missing", map[string]any{"name": "Missing"})
	if r.StatusCode != http.StatusNotFound {
		t.Fatalf("PATCH ws_missing status=%d body=%s, want 404", r.StatusCode, raw)
	}

	// 5. PATCH rejects missing directory when create_if_missing is false.
	missingDir := filepath.Join(tmp, "does-not-exist")
	r, raw = doAuthed(http.MethodPatch, "/api/v1/workspaces/ws_alpha", map[string]any{
		"path":              missingDir,
		"create_if_missing": false,
	})
	if r.StatusCode != http.StatusBadRequest || !strings.Contains(string(raw), "workspace path must be an existing directory") {
		t.Fatalf("PATCH missing dir status=%d body=%s, want 400", r.StatusCode, raw)
	}

	// 6. PATCH rejects duplicate path already registered by another workspace (even with trailing slash).
	r, raw = doAuthed(http.MethodPatch, "/api/v1/workspaces/ws_alpha", map[string]any{
		"path": wantHomeProj + "/",
	})
	if r.StatusCode != http.StatusConflict {
		t.Fatalf("PATCH duplicate path status=%d body=%s, want 409", r.StatusCode, raw)
	}

	// 7. PATCH renames, moves path with create_if_missing=true + ~/ expansion + trailing slash, updates defaults, and syncs session metadata.
	wantMoved := filepath.Join(fakeHome, "moved-alpha")
	r, raw = doAuthed(http.MethodPatch, "/api/v1/workspaces/ws_alpha", map[string]any{
		"name":              "  Alpha Renamed  ",
		"path":              "~/moved-alpha/",
		"create_if_missing": true,
		"default_engine":    "mock",
		"default_model":     "p-openai/gpt-5.3-codex",
		"approval_policy":   "sandbox_auto",
		"sandbox_network":   true,
	})
	if r.StatusCode != http.StatusOK {
		t.Fatalf("PATCH ws_alpha status=%d body=%s", r.StatusCode, raw)
	}
	var patchOut struct {
		Workspace workspaceResponse `json:"workspace"`
	}
	if err := json.Unmarshal(raw, &patchOut); err != nil {
		t.Fatalf("decode patchOut: %v", err)
	}
	gotWS := patchOut.Workspace
	if gotWS.ID != "ws_alpha" || gotWS.Name != "Alpha Renamed" || gotWS.Path != wantMoved ||
		gotWS.DefaultEngine != "mock" || gotWS.DefaultModel != "p-openai/gpt-5.3-codex" ||
		gotWS.ApprovalPolicy != "sandbox_auto" || !gotWS.SandboxNetwork {
		t.Fatalf("unexpected patched workspace: %+v", gotWS)
	}
	if fi, err := os.Stat(wantMoved); err != nil || !fi.IsDir() {
		t.Fatalf("expected moved directory %s to be created", wantMoved)
	}

	// Verify session metadata updated for ws_alpha only.
	gotAlphaSess, err := store.GetSession(alphaSess.SessionID)
	if err != nil {
		t.Fatalf("GetSession(alpha): %v", err)
	}
	if gotAlphaSess.WorkspaceName != "Alpha Renamed" || gotAlphaSess.WorkspacePath != wantMoved {
		t.Fatalf("alpha session workspace metadata not updated: name=%q path=%q", gotAlphaSess.WorkspaceName, gotAlphaSess.WorkspacePath)
	}
	gotBetaSess, err := store.GetSession(betaSess.SessionID)
	if err != nil {
		t.Fatalf("GetSession(beta): %v", err)
	}
	if gotBetaSess.WorkspaceName != "beta" || gotBetaSess.WorkspacePath != wantHomeProj {
		t.Fatalf("beta session should be untouched: name=%q path=%q", gotBetaSess.WorkspaceName, gotBetaSess.WorkspacePath)
	}

	// 8. PUT alias works, whitespace-only name is ignored, and git enrichment is populated for ws_beta.
	r, raw = doAuthed(http.MethodPut, "/api/v1/workspaces/ws_beta", map[string]any{
		"name":            "   ",
		"approval_policy": "plan",
	})
	if r.StatusCode != http.StatusOK {
		t.Fatalf("PUT ws_beta status=%d body=%s", r.StatusCode, raw)
	}
	var putOut struct {
		Workspace workspaceResponse `json:"workspace"`
	}
	_ = json.Unmarshal(raw, &putOut)
	if putOut.Workspace.Name != "beta" || putOut.Workspace.ApprovalPolicy != "plan" || !putOut.Workspace.IsGitRepo {
		t.Fatalf("unexpected PUT ws_beta response: %+v", putOut.Workspace)
	}

	// Verify persisted config on disk reflects updates.
	reloadedCfg, err := config.Load(paths.ConfigFile)
	if err != nil {
		t.Fatalf("config.Load: %v", err)
	}
	var foundAlpha bool
	for _, ws := range reloadedCfg.Workspaces {
		if ws.ID == "ws_alpha" {
			foundAlpha = true
			if ws.Name != "Alpha Renamed" || ws.Path != wantMoved || ws.ApprovalPolicy != "sandbox_auto" || !ws.SandboxNetwork {
				t.Fatalf("persisted ws_alpha mismatch: %+v", ws)
			}
		}
	}
	if !foundAlpha {
		t.Fatalf("ws_alpha missing from reloaded config")
	}
}

func jsonNumber(n int64) string {
	b, _ := json.Marshal(n)
	return string(b)
}

func TestE2EEMultiDeviceSyncMergeInventoryAndReplace(t *testing.T) {
	tmp := t.TempDir()
	paths := config.ResolvePathsWithEnv(tmp, "linux", 1000)
	if err := paths.EnsureDirs(); err != nil {
		t.Fatalf("EnsureDirs: %v", err)
	}
	cfg := config.DefaultConfig()
	cfg.NodeName = "dedup-node"
	if err := config.EnsureNodeKeys(cfg); err != nil {
		t.Fatalf("EnsureNodeKeys: %v", err)
	}
	secret, err := auth.GenerateAccessSecret()
	if err != nil {
		t.Fatalf("GenerateAccessSecret: %v", err)
	}
	cfg.AccessSecretHash, _ = auth.HashAccessSecret(secret)
	_ = config.Save(paths.ConfigFile, cfg)

	store, err := protocol.OpenStore(protocol.StoreOptions{DBPath: paths.DBFile, NodeID: cfg.NodeID})
	if err != nil {
		t.Fatalf("OpenStore: %v", err)
	}
	defer store.Close()

	hub := protocol.NewHub(store, protocol.HubOptions{CoalesceWindow: 10 * time.Millisecond})
	defer hub.Close()

	vaultStore, err := vault.NewStore(paths.VaultDir, vault.ModeMachineSealed)
	if err != nil {
		t.Fatalf("vault.NewStore: %v", err)
	}
	var apiSrv *Server
	authMgr, err := auth.NewManager(auth.ManagerOptions{
		Config:       cfg,
		ConfigPath:   paths.ConfigFile,
		DB:           store.DB(),
		CertPin:      "sha256/TESTPIN",
		CertPinShort: "DEDUP-TEST",
		Capabilities: func() map[string]any { return apiSrv.CapabilitiesPayload() },
	})
	if err != nil {
		t.Fatalf("auth.NewManager: %v", err)
	}
	apiSrv = NewServer(Options{
		Config:     cfg,
		ConfigPath: paths.ConfigFile,
		Paths:      paths,
		Auth:       authMgr,
		Store:      store,
		Hub:        hub,
		Vault:      vaultStore,
		Tokens:     vault.NewTokenManager(),
	})
	defer apiSrv.Shutdown(context.Background())

	ts := httptest.NewServer(apiSrv.Handler())
	defer ts.Close()

	type testDev struct {
		id    string
		priv  ed25519.PrivateKey
		token string
		nodeX *ecdh.PublicKey
	}
	connectDev := func(devID, name string) testDev {
		t.Helper()
		edPub, edPriv, _ := ed25519.GenerateKey(rand.Reader)
		xPriv, _ := ecdh.X25519().GenerateKey(rand.Reader)
		body, _ := json.Marshal(auth.ConnectRequest{
			AccessSecret: secret,
			DeviceID:     devID,
			Name:         name,
			Platform:     "ios",
			Ed25519Pub:   base64.RawURLEncoding.EncodeToString(edPub),
			X25519Pub:    base64.RawURLEncoding.EncodeToString(xPriv.PublicKey().Bytes()),
		})
		resp, err := http.Post(ts.URL+"/api/v1/auth/connect", "application/json", bytes.NewReader(body))
		if err != nil || resp.StatusCode != http.StatusOK {
			t.Fatalf("connect %s failed: resp=%v err=%v", devID, resp, err)
		}
		var cr auth.ConnectResponse
		_ = json.NewDecoder(resp.Body).Decode(&cr)
		_ = resp.Body.Close()
		nodeXRaw, _ := base64.RawURLEncoding.DecodeString(cr.E2EEPub)
		nodeX, err := ecdh.X25519().NewPublicKey(nodeXRaw)
		if err != nil {
			t.Fatalf("parse node x25519: %v", err)
		}
		return testDev{id: devID, priv: edPriv, token: cr.AccessToken, nodeX: nodeX}
	}

	doAuthed := func(dev testDev, method, target string, body []byte) (*http.Response, []byte) {
		t.Helper()
		req, err := http.NewRequest(method, ts.URL+target, bytes.NewReader(body))
		if err != nil {
			t.Fatalf("new req: %v", err)
		}
		if len(body) > 0 {
			req.Header.Set("Content-Type", "application/json")
		}
		dpop, err := auth.SignDPoPHeader(dev.id, dev.priv, method, req.URL.Path, time.Now().Unix(), "")
		if err != nil {
			t.Fatalf("SignDPoPHeader: %v", err)
		}
		req.Header.Set("Authorization", "Bearer "+dev.token)
		req.Header.Set(auth.DPoPHeaderName, dpop)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("do %s %s: %v", method, target, err)
		}
		var buf bytes.Buffer
		_, _ = buf.ReadFrom(resp.Body)
		_ = resp.Body.Close()
		return resp, buf.Bytes()
	}

	pushSealed := func(dev testDev, path string, entities []vault.SyncEntity) map[string]any {
		t.Helper()
		payload, _ := json.Marshal(map[string]any{"entities": entities})
		env, err := vault.SealEnvelope(payload, cfg.NodeID+":"+dev.id+":sync:v1", dev.id, dev.nodeX, dev.priv)
		if err != nil {
			t.Fatalf("SealEnvelope: %v", err)
		}
		envBytes, _ := json.Marshal(env)
		resp, raw := doAuthed(dev, http.MethodPost, path, envBytes)
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("%s failed status=%d body=%s", path, resp.StatusCode, raw)
		}
		var out map[string]any
		if err := json.Unmarshal(raw, &out); err != nil {
			t.Fatalf("decode %s: %v", path, err)
		}
		return out
	}

	devA := connectDev("phone-a", "Phone A")
	devB := connectDev("phone-b", "Phone B")

	const (
		keyA = "sk-http-alpha-11111111"
		keyB = "sk-http-bravo-22222222"
		keyC = "sk-http-charlie-33333333"
		keyD = "sk-http-delta-44444444"
		keyE = "sk-http-echo-55555555"
		keyF = "sk-http-foxtrot-66666666"
	)

	// 1. Phone A pushes [A,B,C] under uuid-a; Phone B pushes [C,D,E] under uuid-b (same endpoint) without explicit WriterDevice.
	pAJSON, _ := json.Marshal(vault.ProviderEntry{
		ID:      "uuid-a",
		Kind:    "openai",
		Name:    "OpenAI Shared",
		BaseURL: "https://api.openai.com/v1/",
		Keys:    []string{keyA, keyB, keyC},
		Models:  []vault.ModelEntry{{ID: "gpt-5", LocalID: "model-local-a"}},
	})
	_ = pushSealed(devA, "/api/v1/sync/snapshot", []vault.SyncEntity{
		{EntityID: "provider:uuid-a", Kind: "provider", HLC: "2026-12-27T01:00:00Z#1", Payload: pAJSON},
	})

	pBJSON, _ := json.Marshal(vault.ProviderEntry{
		ID:      "uuid-b",
		Kind:    "openai",
		Name:    "OpenAI B",
		BaseURL: "https://API.OPENAI.COM:443/v1",
		Keys:    []string{keyC, keyD, keyE},
		Models:  []vault.ModelEntry{{ID: "gpt-5", LocalID: "model-local-b"}},
	})
	snapB := pushSealed(devB, "/api/v1/sync/snapshot", []vault.SyncEntity{
		{EntityID: "provider:uuid-b", Kind: "provider", HLC: "2026-12-27T01:05:00Z#1", Payload: pBJSON},
	})

	mrBytes, _ := json.Marshal(snapB["merge_report"])
	var mr vault.MergeReport
	if err := json.Unmarshal(mrBytes, &mr); err != nil {
		t.Fatalf("decode merge_report: %v", err)
	}
	if mr.ProvidersMerged != 1 || mr.KeysAdded != 2 || mr.KeysDeduplicated != 1 || mr.KeysTotal != 5 {
		t.Fatalf("unexpected merge_report from Phone B snapshot: %+v", mr)
	}

	// Verify resolveProviderAndModel resolves alias provider AND AliasLocalIDs.
	gotP, gotM := apiSrv.resolveProviderAndModel("uuid-b/model-local-b")
	if gotP != "uuid-a" || gotM != "gpt-5" {
		t.Fatalf("resolveProviderAndModel(alias/aliasLocal) = (%q, %q), want (uuid-a, gpt-5)", gotP, gotM)
	}
	gotP2, gotM2 := apiSrv.resolveProviderAndModel("model-local-b")
	if gotP2 != "uuid-a" || gotM2 != "gpt-5" {
		t.Fatalf("resolveProviderAndModel(aliasLocal) = (%q, %q), want (uuid-a, gpt-5)", gotP2, gotM2)
	}

	// 2. GET /api/v1/sync/status exposes providers inventory + fingerprints with ZERO raw secret leakage.
	stResp, stRaw := doAuthed(devA, http.MethodGet, "/api/v1/sync/status", nil)
	if stResp.StatusCode != http.StatusOK {
		t.Fatalf("sync status=%d body=%s", stResp.StatusCode, stRaw)
	}
	for _, rawSecret := range []string{keyA, keyB, keyC, keyD, keyE} {
		if strings.Contains(string(stRaw), rawSecret) {
			t.Fatalf("GET /api/v1/sync/status leaked raw secret %q in %s", rawSecret, stRaw)
		}
	}
	var stDoc struct {
		Summary   vault.VaultSummary             `json:"summary"`
		Providers []vault.VaultProviderInventory `json:"providers"`
	}
	if err := json.Unmarshal(stRaw, &stDoc); err != nil {
		t.Fatalf("decode sync status: %v", err)
	}
	if stDoc.Summary.ProviderCount != 1 || stDoc.Summary.TotalKeyCount != 5 || stDoc.Summary.DeviceCount != 2 {
		t.Fatalf("unexpected summary: %+v", stDoc.Summary)
	}
	if len(stDoc.Providers) != 1 || stDoc.Providers[0].ID != "uuid-a" || len(stDoc.Providers[0].KeyFingerprints) != 5 {
		t.Fatalf("unexpected providers inventory: %+v", stDoc.Providers)
	}
	if stDoc.Providers[0].KeyFingerprints[0] != vault.KeyFingerprint(keyA) || stDoc.Providers[0].KeyFingerprints[2] != vault.KeyFingerprint(keyC) {
		t.Fatalf("unexpected key fingerprints: %+v", stDoc.Providers[0].KeyFingerprints)
	}

	// 3. Delta with merge_report returns updated counts.
	pBDeltaJSON, _ := json.Marshal(vault.ProviderEntry{
		ID:      "uuid-b",
		Kind:    "openai",
		Name:    "OpenAI B",
		BaseURL: "https://api.openai.com/v1",
		Keys:    []string{keyC, keyD, keyE, keyF},
	})
	deltaOut := pushSealed(devB, "/api/v1/sync/delta", []vault.SyncEntity{
		{EntityID: "provider:uuid-b", Kind: "provider", HLC: "2026-12-27T01:10:00Z#1", Payload: pBDeltaJSON},
	})
	dmrBytes, _ := json.Marshal(deltaOut["merge_report"])
	var dmr vault.MergeReport
	_ = json.Unmarshal(dmrBytes, &dmr)
	if dmr.KeysAdded != 1 || dmr.KeysDeduplicated != 3 || dmr.KeysTotal != 6 {
		t.Fatalf("unexpected delta merge_report: %+v", dmr)
	}

	// 4. POST /api/v1/sync/snapshot?mode=replace destructively replaces all devices.
	repJSON, _ := json.Marshal(vault.ProviderEntry{
		ID:      "only-one",
		Kind:    "openai",
		Name:    "Only One",
		BaseURL: "https://only.example.com/v1",
		Keys:    []string{"sk-replace-only-99999999"},
	})
	_ = pushSealed(devB, "/api/v1/sync/snapshot?mode=replace", []vault.SyncEntity{
		{EntityID: "provider:only-one", Kind: "provider", HLC: "2026-12-27T02:00:00Z#1", Payload: repJSON},
	})
	sumAfterReplace := vaultStore.Summary()
	if sumAfterReplace.ProviderCount != 1 || sumAfterReplace.TotalKeyCount != 1 || sumAfterReplace.DeviceCount != 1 {
		t.Fatalf("expected replace mode to hold only 1 provider/1 key/1 device, got %+v", sumAfterReplace)
	}
	if _, ok := vaultStore.GetProvider("uuid-a"); ok {
		t.Fatal("expected uuid-a to be removed after ?mode=replace")
	}
}

func TestAdminUpgradeRollbackRestartAndUnlimitedBudget(t *testing.T) {
	now := time.Now().UTC()
	tarBytes, tarSHA := buildHTTPTestTarGz(t, map[string]string{
		"pack.json":   `{"pack_version":"2.2.1","pack_serial":2200100,"codex_version":"0.180.0"}`,
		"bin/mewhubd": "http-v221",
	})

	var manifestBytes []byte
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasSuffix(r.URL.Path, "workpack-manifest.json"):
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(manifestBytes)
		case strings.HasSuffix(r.URL.Path, ".tar.gz"):
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(tarBytes)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	manifest := updater.PackManifest{
		ManifestVersion: 1,
		PackVersion:     "2.2.1",
		PackSerial:      2200100,
		Channel:         "stable",
		ReleasedAt:      now.Format(time.RFC3339),
		ExpiresAt:       now.Add(7 * 24 * time.Hour).Format(time.RFC3339),
		CodexVersion:    "0.180.0",
		Compat:          updater.PackCompat{MinAppVersion: "2.2.0", ProtocolVersion: 1, SchemaVersion: 3},
		Artifacts: map[string]updater.PackArtifact{
			"linux-x86_64":  {URL: srv.URL + "/pkg.tar.gz", SHA256: tarSHA, Size: int64(len(tarBytes))},
			"linux-arm64":   {URL: srv.URL + "/pkg.tar.gz", SHA256: tarSHA, Size: int64(len(tarBytes))},
			"darwin-arm64":  {URL: srv.URL + "/pkg.tar.gz", SHA256: tarSHA, Size: int64(len(tarBytes))},
			"darwin-x86_64": {URL: srv.URL + "/pkg.tar.gz", SHA256: tarSHA, Size: int64(len(tarBytes))},
		},
	}
	manifestBytes, _ = json.Marshal(manifest)

	homeDir := t.TempDir()
	relV1 := filepath.Join(homeDir, "releases", "2.2.0")
	if err := os.MkdirAll(filepath.Join(relV1, "bin"), 0o755); err != nil {
		t.Fatalf("mkdir v1: %v", err)
	}
	if err := os.WriteFile(filepath.Join(relV1, "bin", "mewhubd"), []byte("v220"), 0o755); err != nil {
		t.Fatalf("write v1: %v", err)
	}
	if err := os.Symlink(relV1, filepath.Join(homeDir, "current")); err != nil {
		t.Fatalf("symlink v1: %v", err)
	}

	restartCh := make(chan string, 4)
	upd := updater.NewManager(homeDir, "2.2.0", "0.180.0", "stable", "", nil, nil)
	upd.SetBaseURLForTest(srv.URL)
	upd.SetOnRestartRequested(func(reason string) {
		restartCh <- reason
	})

	_, apiSrv, _, _, doAuthed := setupUpdaterTestServer(t, upd)

	// 1. POST /api/v1/admin/upgrade returns 200 with restarting=true and fires admin_upgrade callback.
	upRes := doAuthed(http.MethodPost, "/api/v1/admin/upgrade", []byte(`{}`))
	defer upRes.Body.Close()
	if upRes.StatusCode != http.StatusOK {
		t.Fatalf("admin upgrade status=%d, want 200", upRes.StatusCode)
	}
	var upOut map[string]any
	if err := json.NewDecoder(upRes.Body).Decode(&upOut); err != nil {
		t.Fatalf("decode upgrade response: %v", err)
	}
	if upOut["ok"] != true || upOut["restarting"] != true {
		t.Fatalf("expected ok=true and restarting=true on upgrade, got %+v", upOut)
	}
	select {
	case reason := <-restartCh:
		if reason != "admin_upgrade" {
			t.Fatalf("expected admin_upgrade, got %q", reason)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for admin_upgrade restart callback")
	}

	// 2. POST /api/v1/admin/rollback returns 200 with restarting=true and fires admin_rollback callback.
	rbRes := doAuthed(http.MethodPost, "/api/v1/admin/rollback", nil)
	defer rbRes.Body.Close()
	if rbRes.StatusCode != http.StatusOK {
		t.Fatalf("admin rollback status=%d, want 200", rbRes.StatusCode)
	}
	var rbOut map[string]any
	if err := json.NewDecoder(rbRes.Body).Decode(&rbOut); err != nil {
		t.Fatalf("decode rollback response: %v", err)
	}
	if rbOut["ok"] != true || rbOut["restarting"] != true || rbOut["restored_version"] != "2.2.0" {
		t.Fatalf("unexpected rollback response: %+v", rbOut)
	}
	select {
	case reason := <-restartCh:
		if reason != "admin_rollback" {
			t.Fatalf("expected admin_rollback, got %q", reason)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for admin_rollback restart callback")
	}

	// 3. Default minted session token has zeroed unlimited BudgetPolicy{} (no $5/$25 cap).
	tokMgr := vault.NewTokenManager()
	recAdapter := &recordingAdapter{}
	apiSrv.tokens = tokMgr
	apiSrv.engines.Register(recAdapter)

	sessRes := doAuthed(http.MethodPost, "/api/v1/sessions", []byte(`{"workspace_id":"_none","engine_id":"rec"}`))
	defer sessRes.Body.Close()
	if sessRes.StatusCode != http.StatusCreated {
		t.Fatalf("create session status=%d", sessRes.StatusCode)
	}
	var sess protocol.Session
	if err := json.NewDecoder(sessRes.Body).Decode(&sess); err != nil {
		t.Fatalf("decode session: %v", err)
	}
	turnRes := doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/turns", []byte(`{"prompt":"hello budget"}`))
	defer turnRes.Body.Close()
	if turnRes.StatusCode != http.StatusAccepted {
		t.Fatalf("start turn status=%d", turnRes.StatusCode)
	}
	if len(recAdapter.workers) != 1 || recAdapter.workers[0].sessionToken == "" {
		t.Fatalf("expected recording worker with minted session token, got %+v", recAdapter.workers)
	}
	scope, ok := tokMgr.Validate(recAdapter.workers[0].sessionToken)
	if !ok {
		t.Fatal("expected minted session token to validate")
	}
	if scope.Budget != (vault.BudgetPolicy{}) {
		t.Fatalf("expected zeroed unlimited BudgetPolicy{}, got %+v", scope.Budget)
	}
	if err := tokMgr.RecordUsage(sess.SessionID, 5_000_000, 0, 5_000_000, 500.0); err != nil {
		t.Fatalf("expected unlimited default session budget to allow $500 usage, got %v", err)
	}
}

func TestV23CloudReadStateNonGitAndAgentTranscripts(t *testing.T) {
	_, srv, store, _, tmp, doAuthed := setupV22TestServer(t)

	// 1. Register a non-git workspace and verify enrichment in both /workspaces and /node/capabilities.
	nonGitDir := filepath.Join(tmp, "plain_dir")
	if err := os.MkdirAll(nonGitDir, 0o755); err != nil {
		t.Fatalf("mkdir plain_dir: %v", err)
	}
	if err := os.WriteFile(filepath.Join(nonGitDir, "hello.txt"), []byte("hi"), 0o644); err != nil {
		t.Fatalf("write hello.txt: %v", err)
	}
	addResp := doAuthed(http.MethodPost, "/api/v1/workspaces", []byte(`{"id":"ws_plain","name":"Plain","path":"`+nonGitDir+`"}`))
	_ = addResp.Body.Close()
	if addResp.StatusCode != http.StatusCreated {
		t.Fatalf("add ws_plain status %d", addResp.StatusCode)
	}

	wsListResp := doAuthed(http.MethodGet, "/api/v1/workspaces", nil)
	var wsList struct {
		Workspaces []workspaceResponse `json:"workspaces"`
	}
	_ = json.NewDecoder(wsListResp.Body).Decode(&wsList)
	_ = wsListResp.Body.Close()
	if wsListResp.StatusCode != http.StatusOK || len(wsList.Workspaces) != 1 || wsList.Workspaces[0].IsGitRepo {
		t.Fatalf("expected enriched non-git workspace, status=%d list=%+v", wsListResp.StatusCode, wsList.Workspaces)
	}

	capResp := doAuthed(http.MethodGet, "/api/v1/node/capabilities", nil)
	var capOut struct {
		Workspaces []workspaceResponse `json:"workspaces"`
	}
	_ = json.NewDecoder(capResp.Body).Decode(&capOut)
	_ = capResp.Body.Close()
	if len(capOut.Workspaces) != 1 || capOut.Workspaces[0].ID != "ws_plain" || capOut.Workspaces[0].IsGitRepo {
		t.Fatalf("expected enriched workspace in capabilities, got %+v", capOut.Workspaces)
	}

	// 2. Non-git branches & diff return 200 OK with is_git_repo=false.
	brResp := doAuthed(http.MethodGet, "/api/v1/workspaces/ws_plain/git/branches", nil)
	var brOut map[string]any
	_ = json.NewDecoder(brResp.Body).Decode(&brOut)
	_ = brResp.Body.Close()
	if brResp.StatusCode != http.StatusOK || brOut["is_git_repo"] != false || len(brOut["branches"].([]any)) != 0 {
		t.Fatalf("unexpected non-git branches: status=%d body=%+v", brResp.StatusCode, brOut)
	}

	diffResp := doAuthed(http.MethodGet, "/api/v1/workspaces/ws_plain/git/diff", nil)
	var diffOut map[string]any
	_ = json.NewDecoder(diffResp.Body).Decode(&diffOut)
	_ = diffResp.Body.Close()
	if diffResp.StatusCode != http.StatusOK || diffOut["is_git_repo"] != false || diffOut["files_changed"].(float64) != 0 || diffOut["raw_diff"] != "" {
		t.Fatalf("unexpected non-git diff: status=%d body=%+v", diffResp.StatusCode, diffOut)
	}

	// 3. POST /api/v1/workspaces/{wid}/git/init turns it into an unborn git repo, and branches still returns 200.
	initResp := doAuthed(http.MethodPost, "/api/v1/workspaces/ws_plain/git/init", nil)
	var initOut struct {
		OK        bool              `json:"ok"`
		Workspace workspaceResponse `json:"workspace"`
	}
	_ = json.NewDecoder(initResp.Body).Decode(&initOut)
	_ = initResp.Body.Close()
	if initResp.StatusCode != http.StatusOK || !initOut.OK || !initOut.Workspace.IsGitRepo {
		t.Fatalf("expected git init ok & is_git_repo=true, status=%d body=%+v", initResp.StatusCode, initOut)
	}
	brAfter := doAuthed(http.MethodGet, "/api/v1/workspaces/ws_plain/git/branches", nil)
	var brAfterOut map[string]any
	_ = json.NewDecoder(brAfter.Body).Decode(&brAfterOut)
	_ = brAfter.Body.Close()
	if brAfter.StatusCode != http.StatusOK || brAfterOut["is_git_repo"] != true {
		t.Fatalf("expected unborn repo branches 200, status=%d body=%+v", brAfter.StatusCode, brAfterOut)
	}

	// 4. Cloud read state lifecycle + archive/unarchive + event broadcasts.
	subNode, err := srv.hub.Subscribe(protocol.NodeSessionID, 0)
	if err != nil {
		t.Fatalf("subscribe _node: %v", err)
	}
	defer subNode.Cancel()

	createResp := doAuthed(http.MethodPost, "/api/v1/sessions", []byte(`{"workspace_id":"ws_plain","engine_id":"mock","execution_tier":"ultra","title":"V23 Read"}`))
	var sess protocol.Session
	_ = json.NewDecoder(createResp.Body).Decode(&sess)
	_ = createResp.Body.Close()
	if createResp.StatusCode != http.StatusCreated {
		t.Fatalf("create session status %d", createResp.StatusCode)
	}

	// Emit turn completed directly through handleEngineEvent.
	srv.handleEngineEvent(sess.SessionID, engine.Event{
		Type:    protocol.EventTurnStarted,
		TurnID:  "trn_read_1",
		Payload: map[string]any{"prompt": "build v23"},
	})
	srv.handleEngineEvent(sess.SessionID, engine.Event{
		Type:    protocol.EventReasoningCompleted,
		TurnID:  "trn_read_1",
		Payload: map[string]any{"text": "thinking deeply"},
	})
	srv.handleEngineEvent(sess.SessionID, engine.Event{
		Type:    protocol.EventToolCompleted,
		TurnID:  "trn_read_1",
		Payload: map[string]any{"kind": "shell", "output": "ok"},
	})
	srv.handleEngineEvent(sess.SessionID, engine.Event{
		Type:    protocol.EventMessageCompleted,
		TurnID:  "trn_read_1",
		Payload: map[string]any{"text": "all done"},
	})
	srv.handleEngineEvent(sess.SessionID, engine.Event{
		Type:    protocol.EventTurnCompleted,
		TurnID:  "trn_read_1",
		Payload: map[string]any{"ok": true},
	})

	afterComp, err := store.GetSession(sess.SessionID)
	if err != nil || !afterComp.HasUnreadCompletion || afterComp.LastCompletedSeq == 0 {
		t.Fatalf("expected unread completion after EventTurnCompleted, got %+v err=%v", afterComp, err)
	}

	// Mark read at seq=afterComp.LastCompletedSeq, then verify stale seq=1 cannot regress cursor.
	readResp := doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/read", []byte(`{"last_read_seq":`+strings.TrimSpace(jsonNumber(afterComp.LastCompletedSeq))+`}`))
	var readOut struct {
		OK      bool             `json:"ok"`
		Session protocol.Session `json:"session"`
	}
	_ = json.NewDecoder(readResp.Body).Decode(&readOut)
	_ = readResp.Body.Close()
	if readResp.StatusCode != http.StatusOK || !readOut.OK || readOut.Session.HasUnreadCompletion || readOut.Session.LastReadSeq != afterComp.LastCompletedSeq {
		t.Fatalf("unexpected mark-read response: status=%d body=%+v", readResp.StatusCode, readOut)
	}
	staleResp := doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/read", []byte(`{"last_read_seq":1}`))
	var staleOut struct {
		Session protocol.Session `json:"session"`
	}
	_ = json.NewDecoder(staleResp.Body).Decode(&staleOut)
	_ = staleResp.Body.Close()
	if staleOut.Session.LastReadSeq != afterComp.LastCompletedSeq {
		t.Fatalf("expected monotonic read cursor %d, got %d", afterComp.LastCompletedSeq, staleOut.Session.LastReadSeq)
	}

	// Emit turn failed -> unread becomes true again; empty body POST /read clears it.
	srv.handleEngineEvent(sess.SessionID, engine.Event{
		Type:    protocol.EventTurnFailed,
		TurnID:  "trn_read_2",
		Payload: map[string]any{"error": "oops"},
	})
	afterFail, _ := store.GetSession(sess.SessionID)
	if !afterFail.HasUnreadCompletion {
		t.Fatalf("expected HasUnreadCompletion=true after EventTurnFailed, got %+v", afterFail)
	}
	emptyRead := doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/read", nil)
	var emptyReadOut struct {
		Session protocol.Session `json:"session"`
	}
	_ = json.NewDecoder(emptyRead.Body).Decode(&emptyReadOut)
	_ = emptyRead.Body.Close()
	if emptyRead.StatusCode != http.StatusOK || emptyReadOut.Session.HasUnreadCompletion {
		t.Fatalf("expected empty-body mark-read to clear unread, status=%d body=%+v", emptyRead.StatusCode, emptyReadOut)
	}

	// Starting a new turn clears stale unread completion automatically.
	srv.handleEngineEvent(sess.SessionID, engine.Event{
		Type:    protocol.EventTurnCompleted,
		TurnID:  "trn_read_3",
		Payload: map[string]any{"ok": true},
	})
	if preTurn, _ := store.GetSession(sess.SessionID); !preTurn.HasUnreadCompletion {
		t.Fatalf("expected unread before starting new turn")
	}
	turnResp := doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/turns", []byte(`{"prompt":"verify agent transcript"}`))
	_ = turnResp.Body.Close()
	if turnResp.StatusCode != http.StatusAccepted {
		t.Fatalf("start turn status %d", turnResp.StatusCode)
	}
	// Wait briefly for mock turn to emit events and finish.
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		cur, _ := store.GetSession(sess.SessionID)
		if cur != nil && cur.State == protocol.SessionStateIdle {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	// Verify we captured read cleared on start (last_read_seq moved past pre-turn completed seq).
	afterTurn, _ := store.GetSession(sess.SessionID)
	if afterTurn.LastReadSeq < afterFail.LastCompletedSeq {
		t.Fatalf("expected startTurnWithTier to advance last_read_seq, got %+v", afterTurn)
	}

	// Verify PATCH archived=true emits session.archived and POST /unarchive emits session.updated.
	archPatch := doAuthed(http.MethodPatch, "/api/v1/sessions/"+sess.SessionID, []byte(`{"archived":true}`))
	var archSess protocol.Session
	_ = json.NewDecoder(archPatch.Body).Decode(&archSess)
	_ = archPatch.Body.Close()
	if archPatch.StatusCode != http.StatusOK || !archSess.Archived || archSess.State != protocol.SessionStateArchived {
		t.Fatalf("PATCH archived=true failed: status=%d sess=%+v", archPatch.StatusCode, archSess)
	}
	unarchResp := doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/unarchive", nil)
	var unarchOut struct {
		OK      bool             `json:"ok"`
		Session protocol.Session `json:"session"`
	}
	_ = json.NewDecoder(unarchResp.Body).Decode(&unarchOut)
	_ = unarchResp.Body.Close()
	if unarchResp.StatusCode != http.StatusOK || !unarchOut.OK || unarchOut.Session.Archived || unarchOut.Session.State != protocol.SessionStateIdle {
		t.Fatalf("POST unarchive failed: status=%d out=%+v", unarchResp.StatusCode, unarchOut)
	}
	sawArchivedEv := false
	sawUnarchiveUpdated := false
	drainDeadline := time.After(200 * time.Millisecond)
drainLoop:
	for {
		select {
		case ev := <-subNode.Live:
			if ev.Type == protocol.EventSessionArchived && strings.Contains(string(ev.Payload), sess.SessionID) {
				sawArchivedEv = true
			}
			if ev.Type == protocol.EventSessionUpdated && strings.Contains(string(ev.Payload), `"archived":false`) && strings.Contains(string(ev.Payload), sess.SessionID) {
				sawUnarchiveUpdated = true
			}
		case <-drainDeadline:
			break drainLoop
		}
	}
	if !sawArchivedEv || !sawUnarchiveUpdated {
		t.Fatalf("expected session.archived (%v) and unarchive session.updated (%v)", sawArchivedEv, sawUnarchiveUpdated)
	}

	// 5. Agent transcript events & reconstruction after clearing in-memory map.
	srv.hub.FlushSession(sess.SessionID)
	longOut := strings.Repeat("X", 600)
	collab := engine.BuildCollabAgentPayload(sess.SessionID, "trn_read_1", "sub_long", map[string]any{
		"name":   "LongHelper",
		"role":   "researcher",
		"prompt": "inspect docs",
		"output": longOut,
	}, "completed")
	if gotOut, _ := collab["output_preview"].(string); len([]rune(gotOut)) != 600 {
		t.Fatalf("expected BuildCollabAgentPayload to keep 600 runes (>400), got %d", len([]rune(gotOut)))
	}
	srv.handleEngineEvent(sess.SessionID, engine.Event{
		Type:    protocol.EventAgentCompleted,
		TurnID:  "trn_read_1",
		ItemID:  "sub_long",
		Payload: collab,
	})
	srv.hub.FlushSession(sess.SessionID)

	// Clear in-memory agent cache to simulate daemon restart.
	srv.agentsMu.Lock()
	delete(srv.agents, sess.SessionID)
	srv.agentsMu.Unlock()

	listAgResp := doAuthed(http.MethodGet, "/api/v1/sessions/"+sess.SessionID+"/agents", nil)
	var listAgOut struct {
		Agents []protocol.AgentRecord `json:"agents"`
	}
	_ = json.NewDecoder(listAgResp.Body).Decode(&listAgOut)
	_ = listAgResp.Body.Close()
	if listAgResp.StatusCode != http.StatusOK || len(listAgOut.Agents) != 1 {
		t.Fatalf("expected only reconstructed real sub-agent, status=%d agents=%+v", listAgResp.StatusCode, listAgOut.Agents)
	}
	sub := listAgOut.Agents[0]
	if sub.AgentID != "sub_long" || sub.Prompt != "inspect docs" || len(sub.OutputPreview) != 600 {
		t.Fatalf("reconstructed sub_long missing expected prompt/output: %+v", sub)
	}

	// Verify coder's /events endpoint includes its turn's reasoning/tool/message events when bound to turn_id.
	srv.upsertAgent(protocol.AgentRecord{
		AgentID:   "coder",
		SessionID: sess.SessionID,
		TurnID:    "trn_read_1",
		Name:      "Coder",
		Role:      "coder",
		Status:    "completed",
		Prompt:    "verify agent transcript",
	}, protocol.EventAgentSpawned)
	srv.hub.FlushSession(sess.SessionID)

	evResp := doAuthed(http.MethodGet, "/api/v1/sessions/"+sess.SessionID+"/agents/coder/events", nil)
	var evOut struct {
		Agent  protocol.AgentRecord     `json:"agent"`
		Events []protocol.EventEnvelope `json:"events"`
	}
	_ = json.NewDecoder(evResp.Body).Decode(&evOut)
	_ = evResp.Body.Close()
	if evResp.StatusCode != http.StatusOK || evOut.Agent.AgentID != "coder" {
		t.Fatalf("agent events status=%d body=%+v", evResp.StatusCode, evOut)
	}
	types := map[string]bool{}
	for _, e := range evOut.Events {
		types[e.Type] = true
	}
	for _, want := range []string{protocol.EventReasoningCompleted, protocol.EventToolCompleted, protocol.EventMessageCompleted, protocol.EventAgentSpawned} {
		if !types[want] {
			t.Fatalf("expected %s in coder events, got types=%v", want, types)
		}
	}

	// Verify non-primary sub_long only returns its own events.
	subEvResp := doAuthed(http.MethodGet, "/api/v1/sessions/"+sess.SessionID+"/agents/sub_long/events", nil)
	var subEvOut struct {
		Events []protocol.EventEnvelope `json:"events"`
	}
	rawSub, _ := io.ReadAll(subEvResp.Body)
	_ = subEvResp.Body.Close()
	_ = json.Unmarshal(rawSub, &subEvOut)
	if subEvResp.StatusCode != http.StatusOK || len(subEvOut.Events) != 1 || subEvOut.Events[0].ItemID != "sub_long" {
		t.Fatalf("unexpected sub_long events: status=%d body=%s", subEvResp.StatusCode, string(rawSub))
	}
	_ = url.PathEscape("ok")
}
