package httpapi

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"testing"

	"github.com/mizaawa/mewhub/server/internal/engine"
	"github.com/mizaawa/mewhub/server/internal/protocol"
)

type failingStartAdapter struct {
	id  string
	err error
}

func (a *failingStartAdapter) ID() string { return a.id }
func (a *failingStartAdapter) Capabilities() engine.EngineCapabilities {
	return engine.EngineCapabilities{ID: a.id, Name: a.id, Available: true}
}
func (a *failingStartAdapter) StartWorker(context.Context, engine.LaunchConfig, engine.Callbacks) (engine.Worker, error) {
	return nil, a.err
}

type syncCompactErrWorker struct {
	*wave2Worker
	compactErr error
}

func (w *syncCompactErrWorker) CompactThread(context.Context) error { return w.compactErr }

type syncCompactErrAdapter struct {
	id  string
	err error
}

func (a *syncCompactErrAdapter) ID() string { return a.id }
func (a *syncCompactErrAdapter) Capabilities() engine.EngineCapabilities {
	return engine.EngineCapabilities{ID: a.id, Name: a.id, Available: true}
}
func (a *syncCompactErrAdapter) StartWorker(_ context.Context, cfg engine.LaunchConfig, cb engine.Callbacks) (engine.Worker, error) {
	return &syncCompactErrWorker{wave2Worker: &wave2Worker{engineID: a.id, cfg: cfg, cb: cb}, compactErr: a.err}, nil
}

func countCompactNotices(t *testing.T, env *queueTestEnv, sessionID string) int {
	t.Helper()
	env.srv.hub.FlushSession(sessionID)
	evs, err := env.store.ListEventsAfter(sessionID, 0, 200)
	if err != nil {
		t.Fatalf("ListEventsAfter: %v", err)
	}
	n := 0
	for _, ev := range evs {
		if ev.Type == protocol.EventSystemNotice && strings.Contains(string(ev.Payload), "context_compacted") {
			n++
		}
	}
	return n
}

func TestCompactColdWorkerDeferredNoticeAndDedup(t *testing.T) {
	ad := &wave3Adapter{
		id: engine.EngineClaudeCode,
		setup: func(w *wave3Worker) {
			w.compactTurnID = "trn_cold_cmp_1"
			w.compactAsync = true
		},
	}
	env := newQueueTestEnv(t, ad)
	defer env.cleanup()

	sess, err := env.srv.createSessionWithOpts("ws_q", "Cold Compact", engine.EngineClaudeCode, "", "ask", "high", "standard", false)
	if err != nil {
		t.Fatal(err)
	}
	_ = env.store.UpdateSessionState(sess.SessionID, protocol.SessionStateIdle, "cs_saved_1")

	// Worker is cold (not in srv.workers). compactSession must spawn & resume it and return async=true WITHOUT premature notice.
	resp := env.doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/compact", nil)
	body := decodeJSONBody(t, resp)
	if resp.StatusCode != http.StatusOK || body["mode"] != "native" || body["async"] != true || body["turn_id"] != "trn_cold_cmp_1" {
		t.Fatalf("unexpected cold compact response: %d %+v", resp.StatusCode, body)
	}
	if got := countCompactNotices(t, env, sess.SessionID); got != 0 {
		t.Fatalf("expected 0 premature context_compacted notices while async compact runs, got %d", got)
	}

	// Engine completes WITHOUT emitting context_compacted -> server emits exactly 1 notice on EventTurnCompleted.
	w := ad.workers[0]
	w.cb.OnEvent(engine.Event{TurnID: "trn_cold_cmp_1", Type: protocol.EventTurnCompleted})
	if got := countCompactNotices(t, env, sess.SessionID); got != 1 {
		t.Fatalf("expected 1 context_compacted notice after turn.completed, got %d", got)
	}

	// Second async compact where engine ALREADY emits context_compacted -> server MUST NOT duplicate it.
	w.mu.Lock()
	w.compactTurnID = "trn_cold_cmp_2"
	w.mu.Unlock()
	resp2 := env.doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/compact", nil)
	_ = decodeJSONBody(t, resp2)
	if resp2.StatusCode != http.StatusOK {
		t.Fatalf("second compact status %d", resp2.StatusCode)
	}
	w.cb.OnEvent(engine.Event{
		TurnID:  "trn_cold_cmp_2",
		Type:    protocol.EventSystemNotice,
		Payload: map[string]any{"severity": "info", "code": "context_compacted", "message": "Context compacted."},
	})
	w.cb.OnEvent(engine.Event{TurnID: "trn_cold_cmp_2", Type: protocol.EventTurnCompleted})
	if got := countCompactNotices(t, env, sess.SessionID); got != 2 {
		t.Fatalf("expected total 2 context_compacted notices (no duplicate), got %d", got)
	}

	// Third async compact that fails -> clears compactTurns and emits NO context_compacted notice.
	w.mu.Lock()
	w.compactTurnID = "trn_cold_cmp_3"
	w.mu.Unlock()
	resp3 := env.doAuthed(http.MethodPost, "/api/v1/sessions/"+sess.SessionID+"/compact", nil)
	_ = decodeJSONBody(t, resp3)
	w.cb.OnEvent(engine.Event{TurnID: "trn_cold_cmp_3", Type: protocol.EventTurnFailed, Payload: map[string]any{"error": "boom"}})
	if got := countCompactNotices(t, env, sess.SessionID); got != 2 {
		t.Fatalf("expected failed compact not to emit context_compacted, got %d", got)
	}
}

func TestCompactPlaceholderReleaseAndCtxCancelNoFallback(t *testing.T) {
	// 1. Cold worker start failure releases placeholder.
	envFail := newQueueTestEnv(t, &failingStartAdapter{id: engine.EngineOpenCode, err: errors.New("start failed")})
	defer envFail.cleanup()
	sFail, _ := envFail.srv.createSessionWithOpts("ws_q", "Fail Start", engine.EngineOpenCode, "", "ask", "high", "standard", false)
	if _, err := envFail.srv.compactSession(context.Background(), sFail.SessionID); err == nil {
		t.Fatalf("expected compactSession error when StartWorker fails")
	}
	envFail.srv.workMu.Lock()
	leftover := envFail.srv.activeTurns[sFail.SessionID]
	leftoverCompact := envFail.srv.compactTurns[sFail.SessionID]
	envFail.srv.workMu.Unlock()
	if leftover != "" || leftoverCompact != "" {
		t.Fatalf("expected placeholder released on StartWorker failure, got active=%q compact=%q", leftover, leftoverCompact)
	}

	// 2. Async StartCompact error with canceled ctx releases placeholder and does NOT fall through to commandFallback.
	adAsync := &wave3Adapter{
		id: engine.EngineOpenCode,
		setup: func(w *wave3Worker) {
			w.compactErr = context.Canceled
		},
	}
	envAsync := newQueueTestEnv(t, adAsync)
	defer envAsync.cleanup()
	sAsync, _ := envAsync.srv.createSessionWithOpts("ws_q", "Async Cancel", engine.EngineOpenCode, "", "ask", "high", "standard", false)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := envAsync.srv.compactSession(ctx, sAsync.SessionID); !errors.Is(err, context.Canceled) {
		t.Fatalf("expected context.Canceled, got %v", err)
	}
	envAsync.srv.workMu.Lock()
	leftover = envAsync.srv.activeTurns[sAsync.SessionID]
	envAsync.srv.workMu.Unlock()
	if leftover != "" {
		t.Fatalf("expected placeholder released on canceled async compact, got %q", leftover)
	}
	evs, _ := envAsync.store.ListEventsAfter(sAsync.SessionID, 0, 50)
	for _, ev := range evs {
		if ev.Type == protocol.EventTurnStarted {
			t.Fatalf("canceled compact must NOT fall back to StartTurn: %+v", ev)
		}
	}

	// 3. Sync CompactThread error with canceled ctx releases placeholder and skips fallback.
	envSync := newQueueTestEnv(t, &syncCompactErrAdapter{id: engine.EngineClaudeCode, err: context.Canceled})
	defer envSync.cleanup()
	sSync, _ := envSync.srv.createSessionWithOpts("ws_q", "Sync Cancel", engine.EngineClaudeCode, "", "ask", "high", "standard", false)
	if _, err := envSync.srv.compactSession(ctx, sSync.SessionID); !errors.Is(err, context.Canceled) {
		t.Fatalf("expected context.Canceled for sync compact, got %v", err)
	}
	envSync.srv.workMu.Lock()
	leftover = envSync.srv.activeTurns[sSync.SessionID]
	envSync.srv.workMu.Unlock()
	if leftover != "" {
		t.Fatalf("expected placeholder released on canceled sync compact, got %q", leftover)
	}

	// 4. Fast-finish race returns async=false, stays idle, and emits exactly 1 context_compacted notice even if engine emitted it.
	adFast := &wave3Adapter{
		id: engine.EngineCodexAppServer,
		setup: func(w *wave3Worker) {
			w.compactTurnID = "trn_fast_dedup"
			w.compactAsync = true
			w.compactHook = func(cb engine.Callbacks) {
				cb.OnEvent(engine.Event{TurnID: "trn_fast_dedup", Type: protocol.EventTurnStarted})
				cb.OnEvent(engine.Event{
					TurnID:  "trn_fast_dedup",
					Type:    protocol.EventSystemNotice,
					Payload: map[string]any{"severity": "info", "code": "context_compacted", "message": "Context compacted."},
				})
				cb.OnEvent(engine.Event{TurnID: "trn_fast_dedup", Type: protocol.EventTurnCompleted})
			}
		},
	}
	envFast := newQueueTestEnv(t, adFast)
	defer envFast.cleanup()
	sFast, _ := envFast.srv.createSessionWithOpts("ws_q", "Fast Dedup", engine.EngineCodexAppServer, "", "ask", "high", "standard", false)
	resFast, err := envFast.srv.compactSession(context.Background(), sFast.SessionID)
	if err != nil {
		t.Fatalf("fast compactSession err: %v", err)
	}
	raw, _ := json.Marshal(resFast)
	if resFast["async"] != false || resFast["mode"] != "native" || resFast["turn_id"] != "trn_fast_dedup" {
		t.Fatalf("expected fast-finish async=false, got %s", string(raw))
	}
	if cur, _ := envFast.store.GetSession(sFast.SessionID); cur.State != protocol.SessionStateIdle {
		t.Fatalf("expected idle after fast-finish compact, got %s", cur.State)
	}
	if got := countCompactNotices(t, envFast, sFast.SessionID); got != 1 {
		t.Fatalf("expected exactly 1 context_compacted notice on fast-finish compact, got %d", got)
	}
}
