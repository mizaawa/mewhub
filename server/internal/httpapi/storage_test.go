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

	"github.com/mizaawa/mewhub/server/internal/auth"
	"github.com/mizaawa/mewhub/server/internal/config"
	"github.com/mizaawa/mewhub/server/internal/engine"
	"github.com/mizaawa/mewhub/server/internal/protocol"
	"github.com/mizaawa/mewhub/server/internal/sandbox"
)

type fakeNativeSlashWorker struct {
	compactCalls int
	reviewCalls  int
	lastInst     string
	lastBase     string
	compactErr   error
	reviewErr    error
}

func (f *fakeNativeSlashWorker) EngineID() string                            { return "fake-native" }
func (f *fakeNativeSlashWorker) StartThread(context.Context) (string, error) { return "thr_n1", nil }
func (f *fakeNativeSlashWorker) ResumeThread(context.Context, string) error  { return nil }
func (f *fakeNativeSlashWorker) ForkThread(context.Context, string) (string, error) {
	return "thr_n2", nil
}
func (f *fakeNativeSlashWorker) StartTurn(context.Context, engine.TurnRequest) (string, error) {
	return "trn_fb", nil
}
func (f *fakeNativeSlashWorker) SteerTurn(context.Context, string, string) error { return nil }
func (f *fakeNativeSlashWorker) InterruptTurn(context.Context, string) error     { return nil }
func (f *fakeNativeSlashWorker) ResolveApproval(context.Context, string, string, string) error {
	return nil
}
func (f *fakeNativeSlashWorker) PID() int     { return 0 }
func (f *fakeNativeSlashWorker) Close() error { return nil }
func (f *fakeNativeSlashWorker) CompactThread(context.Context) error {
	f.compactCalls++
	return f.compactErr
}
func (f *fakeNativeSlashWorker) StartReview(_ context.Context, instructions, baseBranch string) (string, error) {
	f.reviewCalls++
	f.lastInst = instructions
	f.lastBase = baseBranch
	if f.reviewErr != nil {
		return "", f.reviewErr
	}
	return "trn_native_rev_1", nil
}

func setupV22TestServer(t *testing.T) (ts *httptest.Server, srv *Server, store *protocol.Store, paths config.Paths, tmp string, doAuthed func(method, target string, body []byte) *http.Response) {
	t.Helper()
	tmp = t.TempDir()
	homeDir := filepath.Join(tmp, "mewhub")
	paths = config.ResolvePathsWithEnv(homeDir, "linux", 1000)
	if err := paths.EnsureDirs(); err != nil {
		t.Fatalf("EnsureDirs: %v", err)
	}

	cfg := config.DefaultConfig()
	cfg.NodeName = "v22-node"
	if err := config.EnsureNodeKeys(cfg); err != nil {
		t.Fatalf("EnsureNodeKeys: %v", err)
	}
	secret, err := auth.GenerateAccessSecret()
	if err != nil {
		t.Fatalf("GenerateAccessSecret: %v", err)
	}
	cfg.AccessSecretHash, _ = auth.HashAccessSecret(secret)
	_ = config.Save(paths.ConfigFile, cfg)

	store, err = protocol.OpenStore(protocol.StoreOptions{
		DBPath:   paths.DBFile,
		NodeID:   cfg.NodeID,
		BlobsDir: paths.BlobsDir,
	})
	if err != nil {
		t.Fatalf("OpenStore: %v", err)
	}
	hub := protocol.NewHub(store, protocol.HubOptions{CoalesceWindow: 10 * time.Millisecond})

	authMgr, err := auth.NewManager(auth.ManagerOptions{
		Config:       cfg,
		ConfigPath:   paths.ConfigFile,
		DB:           store.DB(),
		CertPin:      "sha256/TEST",
		CertPinShort: "TEST",
		Capabilities: func() map[string]any { return srv.CapabilitiesPayload() },
	})
	if err != nil {
		t.Fatalf("auth.NewManager: %v", err)
	}

	reg := engine.NewRegistry()
	reg.Register(&engine.MockAdapter{})
	srv = NewServer(Options{
		Config:       cfg,
		ConfigPath:   paths.ConfigFile,
		Paths:        paths,
		Auth:         authMgr,
		Store:        store,
		Hub:          hub,
		Engines:      reg,
		SandboxProbe: sandbox.ProbeResult{Tier: sandbox.TierC},
	})
	ts = httptest.NewServer(srv.Handler())

	t.Cleanup(func() {
		ts.Close()
		srv.Shutdown(context.Background())
		_ = store.Close()
	})

	devEdPub, devEdPriv, _ := ed25519.GenerateKey(rand.Reader)
	devXPriv, _ := ecdh.X25519().GenerateKey(rand.Reader)
	devID := "dev_v22_test"
	connBody, _ := json.Marshal(auth.ConnectRequest{
		AccessSecret: secret,
		DeviceID:     devID,
		Name:         "Test Desktop",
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

	doAuthed = func(method, target string, body []byte) *http.Response {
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
	return ts, srv, store, paths, tmp, doAuthed
}

func TestV22MetricsFeaturesAndScratchSecurity(t *testing.T) {
	_, _, _, paths, tmp, doAuthed := setupV22TestServer(t)

	// Capabilities check.
	capResp := doAuthed(http.MethodGet, "/api/v1/node/capabilities", nil)
	var caps map[string]any
	_ = json.NewDecoder(capResp.Body).Decode(&caps)
	_ = capResp.Body.Close()
	if caps["pack_version"] != "2.10.1" {
		t.Fatalf("expected pack_version 2.10.1, got %v", caps["pack_version"])
	}
	rawFeats, _ := caps["features"].([]any)
	featSet := map[string]bool{}
	for _, f := range rawFeats {
		if s, ok := f.(string); ok {
			featSet[s] = true
		}
	}
	for _, want := range []string{"node_metrics_v1", "storage_mgmt_v1", "codex_slash_v1", "file_download_v1", "cloud_read_state_v1", "agent_transcript_v1"} {
		if !featSet[want] {
			t.Fatalf("missing feature %q in %v", want, rawFeats)
		}
	}

	// GET /api/v1/node/metrics & RPC node.metrics.
	mResp := doAuthed(http.MethodGet, "/api/v1/node/metrics", nil)
	if mResp.StatusCode != http.StatusOK {
		t.Fatalf("node metrics status %d", mResp.StatusCode)
	}
	var mSnap map[string]any
	_ = json.NewDecoder(mResp.Body).Decode(&mSnap)
	_ = mResp.Body.Close()
	for _, k := range []string{"ts_ms", "hostname", "os", "arch", "kernel", "uptime_sec", "go_version", "pack_version", "active_sessions", "running_turns", "process_rss_bytes", "goroutines", "cpu", "memory", "disk", "history"} {
		if _, ok := mSnap[k]; !ok {
			t.Fatalf("node metrics missing key %q", k)
		}
	}

	rpcMetrics := doAuthed(http.MethodPost, "/api/v1/rpc", []byte(`{"id":"m1","method":"node.metrics","params":{}}`))
	if rpcMetrics.StatusCode != http.StatusOK {
		t.Fatalf("rpc node.metrics status %d", rpcMetrics.StatusCode)
	}
	var rpcOut protocol.RPCResponse
	_ = json.NewDecoder(rpcMetrics.Body).Decode(&rpcOut)
	_ = rpcMetrics.Body.Close()
	if !rpcOut.OK {
		t.Fatalf("rpc node.metrics failed: %+v", rpcOut)
	}

	// Scratch files + strict path traversal and symlink escape rejection.
	scratchDir := filepath.Join(paths.DataDir, "scratch")
	_ = os.MkdirAll(filepath.Join(scratchDir, "notes"), 0o755)
	_ = os.WriteFile(filepath.Join(scratchDir, "notes", "todo.txt"), []byte("hello scratch"), 0o644)
	_ = os.WriteFile(filepath.Join(scratchDir, "big.txt"), bytes.Repeat([]byte("A"), 140*1024), 0o644)

	outsideFile := filepath.Join(tmp, "secret.txt")
	_ = os.WriteFile(outsideFile, []byte("TOP SECRET"), 0o600)
	_ = os.Symlink(outsideFile, filepath.Join(scratchDir, "escape.txt"))

	listResp := doAuthed(http.MethodGet, "/api/v1/storage/scratch", nil)
	if listResp.StatusCode != http.StatusOK {
		t.Fatalf("list scratch status %d", listResp.StatusCode)
	}
	var listBody map[string]any
	_ = json.NewDecoder(listResp.Body).Decode(&listBody)
	_ = listResp.Body.Close()
	if int(listBody["scratch_file_count"].(float64)) < 2 {
		t.Fatalf("unexpected scratch list: %+v", listBody)
	}

	// Valid read.
	readResp := doAuthed(http.MethodGet, "/api/v1/storage/scratch/file?path=notes/todo.txt", nil)
	if readResp.StatusCode != http.StatusOK {
		t.Fatalf("read scratch status %d", readResp.StatusCode)
	}
	var readBody map[string]any
	_ = json.NewDecoder(readResp.Body).Decode(&readBody)
	_ = readResp.Body.Close()
	if readBody["content"] != "hello scratch" || readBody["truncated"] != false {
		t.Fatalf("unexpected scratch content: %+v", readBody)
	}

	// Truncation at 128 KiB.
	bigResp := doAuthed(http.MethodGet, "/api/v1/storage/scratch/file?path=big.txt", nil)
	var bigBody map[string]any
	_ = json.NewDecoder(bigResp.Body).Decode(&bigBody)
	_ = bigResp.Body.Close()
	if bigBody["truncated"] != true || len(bigBody["content"].(string)) != maxScratchPreviewBytes {
		t.Fatalf("expected truncated 128KiB preview, got truncated=%v len=%d", bigBody["truncated"], len(bigBody["content"].(string)))
	}

	// Traversal & symlink escape rejections on read and delete.
	for _, bad := range []string{"../config.json", "/etc/passwd", "escape.txt", "notes/../../config.json"} {
		r1 := doAuthed(http.MethodGet, "/api/v1/storage/scratch/file?path="+bad, nil)
		_ = r1.Body.Close()
		if r1.StatusCode != http.StatusForbidden {
			t.Fatalf("expected 403 reading %q, got %d", bad, r1.StatusCode)
		}
		r2 := doAuthed(http.MethodDelete, "/api/v1/storage/scratch?path="+bad, nil)
		_ = r2.Body.Close()
		if r2.StatusCode != http.StatusForbidden {
			t.Fatalf("expected 403 deleting %q, got %d", bad, r2.StatusCode)
		}
	}
	// Verify outside file untouched.
	if b, err := os.ReadFile(outsideFile); err != nil || string(b) != "TOP SECRET" {
		t.Fatalf("outside file corrupted: err=%v content=%q", err, string(b))
	}

	// Delete single file, then clear all without removing scratchDir.
	delOne := doAuthed(http.MethodDelete, "/api/v1/storage/scratch?path=notes/todo.txt", nil)
	_ = delOne.Body.Close()
	if delOne.StatusCode != http.StatusOK {
		t.Fatalf("delete single scratch status %d", delOne.StatusCode)
	}
	delAll := doAuthed(http.MethodDelete, "/api/v1/storage/scratch?all=1", nil)
	_ = delAll.Body.Close()
	if delAll.StatusCode != http.StatusOK {
		t.Fatalf("delete all scratch status %d", delAll.StatusCode)
	}
	if fi, err := os.Stat(scratchDir); err != nil || !fi.IsDir() {
		t.Fatalf("scratchDir itself must not be removed: err=%v", err)
	}
	entries, _ := os.ReadDir(scratchDir)
	if len(entries) != 0 {
		t.Fatalf("expected scratchDir empty after ?all=1, got %d entries", len(entries))
	}
}

func TestV22StorageOverviewCleanDeletePruneBulkDeleteAndSlash(t *testing.T) {
	_, srv, store, paths, tmp, doAuthed := setupV22TestServer(t)

	// Workspace with cache dirs + a symlink masquerading as node_modules.
	wsDir := filepath.Join(tmp, "proj_alpha")
	_ = os.MkdirAll(filepath.Join(wsDir, ".git"), 0o755)
	_ = os.MkdirAll(filepath.Join(wsDir, "node_modules", "pkg"), 0o755)
	_ = os.WriteFile(filepath.Join(wsDir, "node_modules", "pkg", "index.js"), bytes.Repeat([]byte("j"), 2048), 0o644)
	_ = os.MkdirAll(filepath.Join(wsDir, "build"), 0o755)
	_ = os.WriteFile(filepath.Join(wsDir, "build", "out.bin"), bytes.Repeat([]byte("b"), 1024), 0o644)
	_ = os.MkdirAll(filepath.Join(wsDir, "sub", "__pycache__"), 0o755)
	_ = os.WriteFile(filepath.Join(wsDir, "sub", "__pycache__", "m.pyc"), bytes.Repeat([]byte("p"), 512), 0o644)
	_ = os.WriteFile(filepath.Join(wsDir, "main.go"), []byte("package main\n"), 0o644)

	extCache := filepath.Join(tmp, "ext_dist")
	_ = os.MkdirAll(extCache, 0o755)
	_ = os.WriteFile(filepath.Join(extCache, "keep.txt"), []byte("must survive"), 0o644)
	_ = os.Symlink(extCache, filepath.Join(wsDir, "dist"))

	addWs := doAuthed(http.MethodPost, "/api/v1/workspaces", []byte(`{"id":"ws_alpha","name":"Alpha","path":"`+wsDir+`"}`))
	_ = addWs.Body.Close()
	if addWs.StatusCode != http.StatusCreated {
		t.Fatalf("add ws_alpha status %d", addWs.StatusCode)
	}

	// POST /api/v1/workspaces must reject protected MEWHUB_HOME.
	addDanger := doAuthed(http.MethodPost, "/api/v1/workspaces", []byte(`{"id":"ws_danger","name":"Danger","path":"`+paths.HomeDir+`"}`))
	_ = addDanger.Body.Close()
	if addDanger.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 rejecting ws_danger at MEWHUB_HOME, got %d", addDanger.StatusCode)
	}
	// Simulate a legacy workspace entry pointing to MEWHUB_HOME and verify delete_files=1 is still refused.
	srv.cfgMu.Lock()
	srv.cfg.Workspaces = append(srv.cfg.Workspaces, config.WorkspaceConfig{ID: "ws_danger", Name: "Danger", Path: paths.HomeDir})
	srv.cfgMu.Unlock()
	refusedResp := doAuthed(http.MethodDelete, "/api/v1/workspaces/ws_danger?delete_files=1", nil)
	_ = refusedResp.Body.Close()
	if refusedResp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 refusing dangerous delete_files=1, got %d", refusedResp.StatusCode)
	}
	if _, err := os.Stat(paths.HomeDir); err != nil {
		t.Fatalf("MEWHUB_HOME must survive refused delete: %v", err)
	}

	// Create sessions + staging + scratch + blob data.
	s1, _ := store.CreateSession(protocol.Session{WorkspaceID: "ws_alpha", WorkspaceName: "Alpha", EngineID: engine.EngineMock, Title: "S1"})
	s2, _ := store.CreateSession(protocol.Session{WorkspaceID: "ws_alpha", WorkspaceName: "Alpha", EngineID: engine.EngineMock, Title: "S2"})
	s3, _ := store.CreateSession(protocol.Session{WorkspaceID: "ws_alpha", WorkspaceName: "Alpha", EngineID: engine.EngineMock, Title: "S3"})
	_, _ = store.AppendEvent(s1.SessionID, "t1", "i1", protocol.EventToolCompleted, map[string]any{"output": strings.Repeat("Z", 270*1024)})
	_, _ = store.AppendEvent(s2.SessionID, "t2", "i2", protocol.EventMessageCompleted, map[string]any{"text": "keep"})
	_ = os.WriteFile(filepath.Join(paths.StagingDir, "old.tar"), make([]byte, 4096), 0o644)
	_ = os.MkdirAll(filepath.Join(paths.DataDir, "scratch"), 0o755)
	_ = os.WriteFile(filepath.Join(paths.DataDir, "scratch", "tmp.txt"), make([]byte, 512), 0o644)

	// Overview check.
	ovResp := doAuthed(http.MethodGet, "/api/v1/storage/overview", nil)
	if ovResp.StatusCode != http.StatusOK {
		t.Fatalf("storage overview status %d", ovResp.StatusCode)
	}
	var ov map[string]any
	_ = json.NewDecoder(ovResp.Body).Decode(&ov)
	_ = ovResp.Body.Close()
	if ov["blobs_count"].(float64) != 1 || ov["staging_bytes"].(float64) != 4096 {
		t.Fatalf("unexpected overview counters: blobs=%v staging=%v", ov["blobs_count"], ov["staging_bytes"])
	}
	wsItems := ov["workspaces"].([]any)
	var alphaMap map[string]any
	for _, w := range wsItems {
		m := w.(map[string]any)
		if m["id"] == "ws_alpha" {
			alphaMap = m
		}
	}
	if alphaMap == nil || alphaMap["is_git_repo"] != true || alphaMap["cache_bytes"].(float64) != 3584 {
		t.Fatalf("unexpected ws_alpha overview: %+v", alphaMap)
	}

	// Clean workspace: reject unknown category first.
	badClean := doAuthed(http.MethodPost, "/api/v1/storage/workspaces/ws_alpha/clean", []byte(`{"categories":["not_real"]}`))
	_ = badClean.Body.Close()
	if badClean.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for unknown category, got %d", badClean.StatusCode)
	}
	// Clean node_modules + pycache + dist (symlink must be skipped).
	cleanResp := doAuthed(http.MethodPost, "/api/v1/storage/workspaces/ws_alpha/clean", []byte(`{"categories":["node_modules","pycache","dist"]}`))
	if cleanResp.StatusCode != http.StatusOK {
		t.Fatalf("clean workspace status %d", cleanResp.StatusCode)
	}
	var cleanRes struct {
		FreedBytes   int64    `json:"freed_bytes"`
		RemovedPaths []string `json:"removed_paths"`
	}
	_ = json.NewDecoder(cleanResp.Body).Decode(&cleanRes)
	_ = cleanResp.Body.Close()
	if cleanRes.FreedBytes != 2560 || len(cleanRes.RemovedPaths) != 2 {
		t.Fatalf("unexpected clean result: %+v", cleanRes)
	}
	if _, err := os.Stat(filepath.Join(extCache, "keep.txt")); err != nil {
		t.Fatalf("symlink target must NOT be deleted: %v", err)
	}
	if _, err := os.Stat(filepath.Join(wsDir, "build", "out.bin")); err != nil {
		t.Fatalf("unselected build cache must remain: %v", err)
	}

	// Bulk delete: archive s1, then hard-delete s2.
	bulkArch := doAuthed(http.MethodPost, "/api/v1/sessions/bulk-delete", []byte(`{"session_ids":["`+s1.SessionID+`"],"hard_delete":false}`))
	var archRes map[string]any
	_ = json.NewDecoder(bulkArch.Body).Decode(&archRes)
	_ = bulkArch.Body.Close()
	if bulkArch.StatusCode != http.StatusOK || archRes["deleted_count"].(float64) != 1 {
		t.Fatalf("bulk archive failed: status=%d res=%+v", bulkArch.StatusCode, archRes)
	}
	if got, _ := store.GetSession(s1.SessionID); !got.Archived {
		t.Fatalf("expected s1 archived")
	}

	bulkHard := doAuthed(http.MethodPost, "/api/v1/sessions/bulk-delete", []byte(`{"session_ids":["`+s2.SessionID+`"],"hard_delete":true}`))
	var hardRes map[string]any
	_ = json.NewDecoder(bulkHard.Body).Decode(&hardRes)
	_ = bulkHard.Body.Close()
	if bulkHard.StatusCode != http.StatusOK || hardRes["deleted_count"].(float64) != 1 || hardRes["freed_events"].(float64) != 1 {
		t.Fatalf("bulk hard delete failed: status=%d res=%+v", bulkHard.StatusCode, hardRes)
	}

	// Prune archived_sessions + blobs + staging + scratch + vacuum_db.
	pruneResp := doAuthed(http.MethodPost, "/api/v1/storage/prune", []byte(`{"archived_sessions":true,"blobs":true,"staging":true,"scratch":true,"vacuum_db":true}`))
	if pruneResp.StatusCode != http.StatusOK {
		t.Fatalf("prune status %d", pruneResp.StatusCode)
	}
	var pruneRes map[string]any
	_ = json.NewDecoder(pruneResp.Body).Decode(&pruneRes)
	_ = pruneResp.Body.Close()
	if pruneRes["purged_sessions"].(float64) != 1 || pruneRes["removed_blobs"].(float64) != 1 || pruneRes["vacuumed"] != true {
		t.Fatalf("unexpected prune result: %+v", pruneRes)
	}

	// Compact & Review turn_fallback via mock engine (REST + RPC).
	compFB := doAuthed(http.MethodPost, "/api/v1/sessions/"+s3.SessionID+"/compact", nil)
	var compFBRes map[string]any
	_ = json.NewDecoder(compFB.Body).Decode(&compFBRes)
	_ = compFB.Body.Close()
	if compFB.StatusCode != http.StatusOK || compFBRes["mode"] != "turn_fallback" || compFBRes["turn_id"] == "" {
		t.Fatalf("expected compact turn_fallback, got status=%d res=%+v", compFB.StatusCode, compFBRes)
	}
	_ = srv.hardKillSession(context.Background(), s3.SessionID)

	revFB := doAuthed(http.MethodPost, "/api/v1/sessions/"+s3.SessionID+"/review", []byte(`{"instructions":"check races","base_branch":"main"}`))
	var revFBRes map[string]any
	_ = json.NewDecoder(revFB.Body).Decode(&revFBRes)
	_ = revFB.Body.Close()
	if revFB.StatusCode != http.StatusOK || revFBRes["mode"] != "turn_fallback" || revFBRes["turn_id"] == "" {
		t.Fatalf("expected review turn_fallback, got status=%d res=%+v", revFB.StatusCode, revFBRes)
	}
	_ = srv.hardKillSession(context.Background(), s3.SessionID)

	// Native Compact & Review via fakeNativeSlashWorker + RPCs.
	fw := &fakeNativeSlashWorker{}
	srv.workMu.Lock()
	srv.workers[s3.SessionID] = fw
	srv.workMu.Unlock()

	rpcComp := doAuthed(http.MethodPost, "/api/v1/rpc", []byte(`{"id":"c1","method":"session.compact","params":{"session_id":"`+s3.SessionID+`"}}`))
	var rpcCompOut protocol.RPCResponse
	_ = json.NewDecoder(rpcComp.Body).Decode(&rpcCompOut)
	_ = rpcComp.Body.Close()
	if !rpcCompOut.OK || fw.compactCalls != 1 {
		t.Fatalf("expected native compact RPC ok, got %+v calls=%d", rpcCompOut, fw.compactCalls)
	}

	rpcRev := doAuthed(http.MethodPost, "/api/v1/rpc", []byte(`{"id":"r1","method":"session.review","params":{"session_id":"`+s3.SessionID+`","instructions":"security","base_branch":"develop"}}`))
	var rpcRevOut protocol.RPCResponse
	_ = json.NewDecoder(rpcRev.Body).Decode(&rpcRevOut)
	_ = rpcRev.Body.Close()
	if !rpcRevOut.OK || fw.reviewCalls != 1 || fw.lastBase != "develop" || fw.lastInst != "security" {
		t.Fatalf("expected native review RPC ok, got %+v calls=%d base=%q inst=%q", rpcRevOut, fw.reviewCalls, fw.lastBase, fw.lastInst)
	}

	// Verify system.notice with code=context_compacted was emitted.
	srv.hub.FlushSession(s3.SessionID)
	evs, _ := store.ListEventsAfter(s3.SessionID, 0, 100)
	var commands []string
	for _, ev := range evs {
		var p map[string]any
		if ev.Type == protocol.EventTurnCommand {
			_ = json.Unmarshal(ev.Payload, &p)
			commands = append(commands, strFromAny(p["text"]))
		}
		if ev.Type == protocol.EventTurnStarted && (strings.Contains(string(ev.Payload), "Perform a focused code review") || strings.Contains(string(ev.Payload), "Summarize the conversation")) {
			t.Fatal("internal command instructions leaked into the user timeline")
		}
	}
	if strings.Join(commands, "|") != "/compact|/review check races|/compact|/review security" {
		t.Fatalf("unexpected native/fallback command history: %q", commands)
	}
	sawCompactNotice := false
	for _, ev := range evs {
		if ev.Type == protocol.EventSystemNotice && strings.Contains(string(ev.Payload), "context_compacted") {
			sawCompactNotice = true
		}
	}
	if !sawCompactNotice {
		t.Fatalf("expected context_compacted system.notice event on native compact")
	}

	// Default workspace delete preserves files on disk.
	wsKeep := filepath.Join(tmp, "proj_keep")
	_ = os.MkdirAll(wsKeep, 0o755)
	_ = os.WriteFile(filepath.Join(wsKeep, "a.txt"), []byte("keep"), 0o644)
	rKeepAdd := doAuthed(http.MethodPost, "/api/v1/workspaces", []byte(`{"id":"ws_keep","name":"Keep","path":"`+wsKeep+`"}`))
	_ = rKeepAdd.Body.Close()
	rKeepDel := doAuthed(http.MethodDelete, "/api/v1/workspaces/ws_keep", nil)
	var keepRes map[string]any
	_ = json.NewDecoder(rKeepDel.Body).Decode(&keepRes)
	_ = rKeepDel.Body.Close()
	if rKeepDel.StatusCode != http.StatusOK || keepRes["files_deleted"] != false {
		t.Fatalf("unexpected default delete result: %+v", keepRes)
	}
	if _, err := os.Stat(wsKeep); err != nil {
		t.Fatalf("default delete must preserve directory: %v", err)
	}

	// delete_files=1 on safe registered workspace removes directory on disk.
	rAlphaDel := doAuthed(http.MethodDelete, "/api/v1/workspaces/ws_alpha?delete_files=1", nil)
	var alphaDelRes map[string]any
	_ = json.NewDecoder(rAlphaDel.Body).Decode(&alphaDelRes)
	_ = rAlphaDel.Body.Close()
	if rAlphaDel.StatusCode != http.StatusOK || alphaDelRes["files_deleted"] != true {
		t.Fatalf("expected files_deleted=true, got status=%d res=%+v", rAlphaDel.StatusCode, alphaDelRes)
	}
	if _, err := os.Stat(wsDir); !os.IsNotExist(err) {
		t.Fatalf("expected ws_alpha directory removed on disk, err=%v", err)
	}
}

func TestV23CascadeDeletePurgeOrphanAndDownloads(t *testing.T) {
	_, srv, store, paths, tmp, doAuthed := setupV22TestServer(t)

	// 1. Hardened isSafeToDeleteWorkspaceDir refuses $MEWHUB_HOME/workspaces itself but allows children.
	wsRoot := filepath.Join(paths.HomeDir, "workspaces")
	childProj := filepath.Join(wsRoot, "child_proj")
	if err := os.MkdirAll(childProj, 0o755); err != nil {
		t.Fatalf("mkdir child_proj: %v", err)
	}
	if isSafeToDeleteWorkspaceDir(wsRoot, paths) {
		t.Fatalf("expected $MEWHUB_HOME/workspaces itself to be protected")
	}
	if !isSafeToDeleteWorkspaceDir(childProj, paths) {
		t.Fatalf("expected child project dir %q to be deletable", childProj)
	}

	// 2. Cascade delete_sessions=1 & delete_files=1 on workspace delete.
	subNode, err := srv.hub.Subscribe(protocol.NodeSessionID, 0)
	if err != nil {
		t.Fatalf("subscribe _node: %v", err)
	}
	defer subNode.Cancel()

	addResp := doAuthed(http.MethodPost, "/api/v1/workspaces", []byte(`{"id":"ws_child","name":"Child","path":"`+childProj+`"}`))
	_ = addResp.Body.Close()
	if addResp.StatusCode != http.StatusCreated {
		t.Fatalf("add ws_child status %d", addResp.StatusCode)
	}
	sByID, _ := store.CreateSession(protocol.Session{WorkspaceID: "ws_child", WorkspacePath: "", Title: "ByID"})
	sByPath, _ := store.CreateSession(protocol.Session{WorkspaceID: "ws_stale_id", WorkspacePath: childProj, Title: "ByPath"})
	_, _ = store.AppendEvent(sByID.SessionID, "t1", "i1", protocol.EventMessageCompleted, map[string]any{"text": "a"})
	_, _ = store.AppendEvent(sByPath.SessionID, "t2", "i2", protocol.EventMessageCompleted, map[string]any{"text": "b"})

	delResp := doAuthed(http.MethodDelete, "/api/v1/workspaces/ws_child?delete_files=1&delete_sessions=1", nil)
	var delOut map[string]any
	_ = json.NewDecoder(delResp.Body).Decode(&delOut)
	_ = delResp.Body.Close()
	if delResp.StatusCode != http.StatusOK || delOut["files_deleted"] != true || delOut["deleted_sessions"].(float64) != 2 || delOut["freed_events"].(float64) != 2 {
		t.Fatalf("unexpected cascade delete result: status=%d body=%+v", delResp.StatusCode, delOut)
	}
	if _, err := os.Stat(childProj); !os.IsNotExist(err) {
		t.Fatalf("expected child_proj removed, err=%v", err)
	}
	if _, err := store.GetSession(sByID.SessionID); err == nil {
		t.Fatalf("expected sByID hard-deleted")
	}
	if _, err := store.GetSession(sByPath.SessionID); err == nil {
		t.Fatalf("expected sByPath hard-deleted")
	}
	hardDeletedEvents := 0
	drain := time.After(150 * time.Millisecond)
drainLoop:
	for {
		select {
		case ev := <-subNode.Live:
			if ev.Type == protocol.EventSessionArchived && strings.Contains(string(ev.Payload), `"hard_deleted":true`) {
				hardDeletedEvents++
			}
		case <-drain:
			break drainLoop
		}
	}
	if hardDeletedEvents < 2 {
		t.Fatalf("expected >=2 hard_deleted session.archived events, got %d", hardDeletedEvents)
	}

	// 3. purge-orphan rejects empty and _none, purges unregistered dir + sessions, preserves registered/symlink/protected dirs.
	for _, badKey := range []string{"", "   ", "_none"} {
		r := doAuthed(http.MethodPost, "/api/v1/workspaces/purge-orphan", []byte(`{"workspace_key":"`+badKey+`","delete_files":true,"delete_sessions":true}`))
		_ = r.Body.Close()
		if r.StatusCode != http.StatusBadRequest {
			t.Fatalf("expected 400 for purge-orphan key=%q, got %d", badKey, r.StatusCode)
		}
	}

	orphanDir := filepath.Join(wsRoot, "orphan_proj")
	_ = os.MkdirAll(orphanDir, 0o755)
	_ = os.WriteFile(filepath.Join(orphanDir, "old.txt"), []byte("bye"), 0o644)
	sOrphan, _ := store.CreateSession(protocol.Session{WorkspaceID: orphanDir, WorkspacePath: orphanDir, Title: "Orphan"})
	_, _ = store.AppendEvent(sOrphan.SessionID, "t1", "i1", protocol.EventTurnCompleted, map[string]any{"ok": true})

	purgeResp := doAuthed(http.MethodPost, "/api/v1/workspaces/purge-orphan", []byte(`{"workspace_key":"`+orphanDir+`","delete_files":true,"delete_sessions":true}`))
	var purgeOut map[string]any
	_ = json.NewDecoder(purgeResp.Body).Decode(&purgeOut)
	_ = purgeResp.Body.Close()
	if purgeResp.StatusCode != http.StatusOK || purgeOut["files_deleted"] != true || purgeOut["deleted_sessions"].(float64) != 1 || purgeOut["freed_events"].(float64) != 1 {
		t.Fatalf("unexpected purge-orphan result: status=%d body=%+v", purgeResp.StatusCode, purgeOut)
	}
	if _, err := os.Stat(orphanDir); !os.IsNotExist(err) {
		t.Fatalf("expected orphan_proj removed, err=%v", err)
	}

	// Protected wsRoot must NOT be deleted.
	protResp := doAuthed(http.MethodPost, "/api/v1/workspaces/purge-orphan", []byte(`{"workspace_key":"`+wsRoot+`","delete_files":true,"delete_sessions":false}`))
	var protOut map[string]any
	_ = json.NewDecoder(protResp.Body).Decode(&protOut)
	_ = protResp.Body.Close()
	if protResp.StatusCode != http.StatusOK || protOut["files_deleted"] != false {
		t.Fatalf("expected protected wsRoot not deleted, status=%d body=%+v", protResp.StatusCode, protOut)
	}
	if _, err := os.Stat(wsRoot); err != nil {
		t.Fatalf("wsRoot must remain on disk: %v", err)
	}

	// Registered workspace dir must NOT be deleted by purge-orphan.
	regDir := filepath.Join(tmp, "registered_proj")
	_ = os.MkdirAll(regDir, 0o755)
	_ = os.WriteFile(filepath.Join(regDir, "keep.txt"), []byte("stay"), 0o644)
	rReg := doAuthed(http.MethodPost, "/api/v1/workspaces", []byte(`{"id":"ws_reg","name":"Reg","path":"`+regDir+`"}`))
	_ = rReg.Body.Close()

	regPurge := doAuthed(http.MethodPost, "/api/v1/workspaces/purge-orphan", []byte(`{"workspace_key":"`+regDir+`","delete_files":true,"delete_sessions":false}`))
	var regPurgeOut map[string]any
	_ = json.NewDecoder(regPurge.Body).Decode(&regPurgeOut)
	_ = regPurge.Body.Close()
	if regPurgeOut["files_deleted"] != false {
		t.Fatalf("expected registered workspace dir preserved, got %+v", regPurgeOut)
	}
	if _, err := os.Stat(regDir); err != nil {
		t.Fatalf("registered workspace dir must survive purge-orphan: %v", err)
	}

	// Symlink target must NOT be deleted by purge-orphan.
	symTarget := filepath.Join(tmp, "sym_target")
	_ = os.MkdirAll(symTarget, 0o755)
	symPath := filepath.Join(wsRoot, "sym_orphan")
	_ = os.Symlink(symTarget, symPath)
	symPurge := doAuthed(http.MethodPost, "/api/v1/workspaces/purge-orphan", []byte(`{"workspace_key":"`+symPath+`","delete_files":true,"delete_sessions":false}`))
	var symPurgeOut map[string]any
	_ = json.NewDecoder(symPurge.Body).Decode(&symPurgeOut)
	_ = symPurge.Body.Close()
	if symPurgeOut["files_deleted"] != false {
		t.Fatalf("expected symlink not deleted, got %+v", symPurgeOut)
	}
	if _, err := os.Stat(symTarget); err != nil {
		t.Fatalf("symlink target must survive: %v", err)
	}

	// 4. Remote binary & Chinese UTF-8 filename downloads (workspace + _none + . + scratch).
	binData := []byte{0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0xff}
	cnName := "中文报告.png"
	_ = os.WriteFile(filepath.Join(regDir, cnName), binData, 0o644)
	_ = os.MkdirAll(filepath.Join(regDir, "subdir"), 0o755)
	outside := filepath.Join(tmp, "secret_dl.txt")
	_ = os.WriteFile(outside, []byte("SECRET"), 0o600)
	_ = os.Symlink(outside, filepath.Join(regDir, "escape_dl.txt"))

	dlResp := doAuthed(http.MethodGet, "/api/v1/workspaces/ws_reg/download?path="+url.QueryEscape(cnName), nil)
	gotBytes, _ := io.ReadAll(dlResp.Body)
	_ = dlResp.Body.Close()
	cd := dlResp.Header.Get("Content-Disposition")
	if dlResp.StatusCode != http.StatusOK || !bytes.Equal(gotBytes, binData) {
		t.Fatalf("workspace binary download failed: status=%d bytes=%x", dlResp.StatusCode, gotBytes)
	}
	if dlResp.Header.Get("X-Content-Type-Options") != "nosniff" {
		t.Fatalf("missing nosniff header")
	}
	if !strings.Contains(cd, "filename*=UTF-8''"+url.PathEscape(cnName)) {
		t.Fatalf("expected RFC 5987 UTF-8 filename in Content-Disposition, got %q", cd)
	}
	if !strings.HasPrefix(dlResp.Header.Get("Content-Type"), "image/png") {
		t.Fatalf("expected image/png Content-Type, got %q", dlResp.Header.Get("Content-Type"))
	}

	// Directory, traversal, and symlink escape rejected.
	if r := doAuthed(http.MethodGet, "/api/v1/workspaces/ws_reg/download?path=subdir", nil); r.StatusCode != http.StatusBadRequest {
		_ = r.Body.Close()
		t.Fatalf("expected 400 downloading dir, got %d", r.StatusCode)
	} else {
		_ = r.Body.Close()
	}
	for _, bad := range []string{"../secret_dl.txt", "escape_dl.txt"} {
		r := doAuthed(http.MethodGet, "/api/v1/workspaces/ws_reg/download?path="+url.QueryEscape(bad), nil)
		_ = r.Body.Close()
		if r.StatusCode != http.StatusForbidden {
			t.Fatalf("expected 403 downloading %q, got %d", bad, r.StatusCode)
		}
	}

	// Scratch download (both direct scratch endpoint, _none, and "." alias) + traversal/symlink rejection.
	scratchDir := filepath.Join(paths.DataDir, "scratch")
	_ = os.MkdirAll(scratchDir, 0o755)
	dotMiss := doAuthed(http.MethodGet, "/api/v1/workspaces/./download?path="+url.QueryEscape(cnName), nil)
	_ = dotMiss.Body.Close()
	if dotMiss.StatusCode != http.StatusNotFound {
		t.Fatalf("expected '.' to resolve to scratch (_none) instead of ws_reg, got %d", dotMiss.StatusCode)
	}
	_ = os.WriteFile(filepath.Join(scratchDir, cnName), binData, 0o644)
	_ = os.Symlink(outside, filepath.Join(scratchDir, "escape.txt"))

	dotResp := doAuthed(http.MethodGet, "/api/v1/workspaces/./download?path="+url.QueryEscape(cnName), nil)
	dotBytes, _ := io.ReadAll(dotResp.Body)
	_ = dotResp.Body.Close()
	if dotResp.StatusCode != http.StatusOK || !bytes.Equal(dotBytes, binData) {
		t.Fatalf("dot workspace scratch download failed: status=%d", dotResp.StatusCode)
	}

	scResp := doAuthed(http.MethodGet, "/api/v1/storage/scratch/download?path="+url.QueryEscape(cnName), nil)
	scBytes, _ := io.ReadAll(scResp.Body)
	_ = scResp.Body.Close()
	if scResp.StatusCode != http.StatusOK || !bytes.Equal(scBytes, binData) || scResp.Header.Get("X-Content-Type-Options") != "nosniff" || !strings.Contains(scResp.Header.Get("Content-Disposition"), "filename*=UTF-8''"+url.PathEscape(cnName)) {
		t.Fatalf("scratch download failed: status=%d headers=%v", scResp.StatusCode, scResp.Header)
	}
	noneDl := doAuthed(http.MethodGet, "/api/v1/workspaces/_none/download?path="+url.QueryEscape(cnName), nil)
	noneBytes, _ := io.ReadAll(noneDl.Body)
	_ = noneDl.Body.Close()
	if noneDl.StatusCode != http.StatusOK || !bytes.Equal(noneBytes, binData) {
		t.Fatalf("_none download failed: status=%d", noneDl.StatusCode)
	}
	for _, bad := range []string{"../config.json", "escape.txt"} {
		r := doAuthed(http.MethodGet, "/api/v1/storage/scratch/download?path="+url.QueryEscape(bad), nil)
		_ = r.Body.Close()
		if r.StatusCode != http.StatusForbidden {
			t.Fatalf("expected 403 scratch download %q, got %d", bad, r.StatusCode)
		}
	}
}
