package httpapi

import (
	"context"
	"encoding/json"
	"net/http"
	"testing"

	"github.com/mizaawa/mewhub/server/internal/engine"
	"github.com/mizaawa/mewhub/server/internal/protocol"
)

func listSessionsViaAPI(t *testing.T, env *queueTestEnv) map[string]protocol.Session {
	t.Helper()
	resp := env.doAuthed(http.MethodGet, "/api/v1/sessions", nil)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /api/v1/sessions status=%d", resp.StatusCode)
	}
	var payload struct {
		Sessions []protocol.Session `json:"sessions"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&payload); err != nil {
		t.Fatalf("decode sessions: %v", err)
	}
	_ = resp.Body.Close()
	out := make(map[string]protocol.Session, len(payload.Sessions))
	for _, s := range payload.Sessions {
		out[s.SessionID] = s
	}
	return out
}

func latestSessionUpdatedFromStore(t *testing.T, env *queueTestEnv, sessionID string, afterSeq int64) (protocol.Session, bool) {
	t.Helper()
	evs, err := env.store.ListEventsAfter(protocol.NodeSessionID, afterSeq, 500)
	if err != nil {
		t.Fatalf("ListEventsAfter(node): %v", err)
	}
	var latest protocol.Session
	found := false
	for _, ev := range evs {
		if ev.Type != protocol.EventSessionUpdated {
			continue
		}
		var payload struct {
			Session protocol.Session `json:"session"`
		}
		if err := json.Unmarshal(ev.Payload, &payload); err != nil {
			continue
		}
		if payload.Session.SessionID == sessionID {
			latest = payload.Session
			found = true
		}
	}
	return latest, found
}

func TestV294_FinishTurnAgentsEmptyAndMismatchedTurnID(t *testing.T) {
	env := newQueueTestEnv(
		t,
		&wave2Adapter{id: engine.EngineCodexAppServer},
		&wave2Adapter{id: engine.EngineClaudeCode},
		&wave2Adapter{id: engine.EngineOpenCode},
	)
	defer env.cleanup()

	t.Run("empty turnID finalizes orphans and preserves live detached helper", func(t *testing.T) {
		sess, err := env.srv.createSessionWithOpts("ws_q", "Orphan Empty Turn", engine.EngineCodexAppServer, "", "ask", "high", "standard", false)
		if err != nil {
			t.Fatal(err)
		}
		env.srv.trackAgentEventFromEngine(sess.SessionID, "trn_old", "ag_orphan_1", protocol.EventAgentSpawned, map[string]any{
			"agent_id": "ag_orphan_1",
			"name":     "worker-1",
			"role":     "Task",
			"status":   "running",
		})
		env.srv.trackAgentEventFromEngine(sess.SessionID, "", "ag_orphan_2", protocol.EventAgentSpawned, map[string]any{
			"agent_id": "ag_orphan_2",
			"name":     "worker-2",
			"role":     "helper",
			"status":   "running",
		})
		env.srv.trackAgentEventFromEngine(sess.SessionID, "", "ag_live_helper", protocol.EventAgentSpawned, map[string]any{
			"agent_id": "ag_live_helper",
			"name":     "detached-helper",
			"role":     "helper",
			"status":   "running",
		})

		_, cancel := context.WithCancel(context.Background())
		defer cancel()
		env.srv.agentsMu.Lock()
		env.srv.agentCancels[env.srv.cancelKey(sess.SessionID, "ag_live_helper")] = cancel
		env.srv.agentsMu.Unlock()

		env.srv.finishTurnAgents(sess.SessionID, "", true, "")
		_ = env.store.UpdateSessionState(sess.SessionID, protocol.SessionStateIdle, "")
		env.srv.reconcileIdleSessionActiveAgents(sess.SessionID)

		if rec, ok := env.srv.getAgent(sess.SessionID, "ag_orphan_1"); !ok || rec.Status != "completed" {
			t.Fatalf("expected ag_orphan_1 completed, got ok=%v rec=%+v", ok, rec)
		}
		if rec, ok := env.srv.getAgent(sess.SessionID, "ag_orphan_2"); !ok || rec.Status != "completed" {
			t.Fatalf("expected ag_orphan_2 completed, got ok=%v rec=%+v", ok, rec)
		}
		if rec, ok := env.srv.getAgent(sess.SessionID, "ag_live_helper"); !ok || rec.Status != "running" {
			t.Fatalf("expected live detached helper to stay running, got ok=%v rec=%+v", ok, rec)
		}

		// With live detached helper still registered in agentCancels, active_agent_count == 1.
		gotWithHelper := listSessionsViaAPI(t, env)[sess.SessionID]
		if gotWithHelper.State != protocol.SessionStateIdle || gotWithHelper.ActiveAgentCount != 1 {
			t.Fatalf("expected idle with 1 live detached helper, got state=%q active=%d", gotWithHelper.State, gotWithHelper.ActiveAgentCount)
		}

		// Once the detached helper exits and cancels are cleared, finishTurnAgents("") + reconcile clears to 0.
		env.srv.agentsMu.Lock()
		delete(env.srv.agentCancels, env.srv.cancelKey(sess.SessionID, "ag_live_helper"))
		env.srv.agentsMu.Unlock()
		env.srv.finishTurnAgents(sess.SessionID, "", true, "")
		env.srv.reconcileIdleSessionActiveAgents(sess.SessionID)

		gotCleared := listSessionsViaAPI(t, env)[sess.SessionID]
		if gotCleared.State != protocol.SessionStateIdle || gotCleared.ActiveAgentCount != 0 {
			t.Fatalf("expected idle with 0 active agents after detached helper finished, got state=%q active=%d", gotCleared.State, gotCleared.ActiveAgentCount)
		}
	})

	t.Run("mismatched subagent TurnID clears when no active turn remains", func(t *testing.T) {
		sess, err := env.srv.createSessionWithOpts("ws_q", "Mismatch TurnID", engine.EngineCodexAppServer, "", "ask", "high", "standard", false)
		if err != nil {
			t.Fatal(err)
		}
		env.srv.trackAgentEventFromEngine(sess.SessionID, "trn_synthetic_99", "ag_mismatch", protocol.EventAgentSpawned, map[string]any{
			"agent_id": "ag_mismatch",
			"name":     "sub-mismatch",
			"role":     "UltraCode",
			"status":   "running",
		})
		// No active turn in s.activeTurns -> mismatched turnID must still be cleaned up.
		env.srv.finishTurnAgents(sess.SessionID, "trn_native_100", true, "")
		env.srv.reconcileIdleSessionActiveAgents(sess.SessionID)

		if rec, ok := env.srv.getAgent(sess.SessionID, "ag_mismatch"); !ok || rec.Status != "completed" {
			t.Fatalf("expected mismatched subagent completed when no active turn remains, got ok=%v rec=%+v", ok, rec)
		}
		got := mustGetSession(t, env.store, sess.SessionID)
		if got.ActiveAgentCount != 0 {
			t.Fatalf("expected active_agent_count=0, got %d", got.ActiveAgentCount)
		}
	})

	t.Run("mismatched subagent TurnID preserved while another turn is active", func(t *testing.T) {
		sess, err := env.srv.createSessionWithOpts("ws_q", "Other Turn Active", engine.EngineCodexAppServer, "", "ask", "high", "standard", false)
		if err != nil {
			t.Fatal(err)
		}
		env.srv.workMu.Lock()
		env.srv.activeTurns[sess.SessionID] = "trn_active_2"
		env.srv.workMu.Unlock()
		defer func() {
			env.srv.workMu.Lock()
			delete(env.srv.activeTurns, sess.SessionID)
			env.srv.workMu.Unlock()
		}()

		env.srv.trackAgentEventFromEngine(sess.SessionID, "trn_active_2", "ag_turn2", protocol.EventAgentSpawned, map[string]any{
			"agent_id": "ag_turn2",
			"name":     "sub-turn2",
			"role":     "helper",
			"status":   "running",
		})
		env.srv.trackAgentEventFromEngine(sess.SessionID, "", "ag_empty_turn", protocol.EventAgentSpawned, map[string]any{
			"agent_id": "ag_empty_turn",
			"name":     "sub-empty",
			"role":     "helper",
			"status":   "running",
		})
		env.srv.finishTurnAgents(sess.SessionID, "trn_old_1", true, "")
		if rec, ok := env.srv.getAgent(sess.SessionID, "ag_turn2"); !ok || rec.Status != "running" {
			t.Fatalf("expected active turn's subagent to remain running, got ok=%v rec=%+v", ok, rec)
		}
		if rec, ok := env.srv.getAgent(sess.SessionID, "ag_empty_turn"); !ok || rec.Status != "completed" {
			t.Fatalf("expected empty-turnID orphan to complete even while another turn is active, got ok=%v rec=%+v", ok, rec)
		}
	})
}

func TestV294_CodexSyntheticTurnIDHandoffAndCompletion(t *testing.T) {
	codexAd := &wave2Adapter{id: engine.EngineCodexAppServer}
	env := newQueueTestEnv(t, codexAd)
	defer env.cleanup()

	t.Run("EventTurnStarted promotes synthetic_turn_id to native turn_id", func(t *testing.T) {
		sess, err := env.srv.createSessionWithOpts("ws_q", "Codex Promote", engine.EngineCodexAppServer, "", "ask", "high", "standard", false)
		if err != nil {
			t.Fatal(err)
		}
		synTurnID := "trn_syn_promote"
		nativeTurnID := "codex-native-promote-1"
		if _, err := env.srv.startTurnReserved(context.Background(), synTurnID, sess.SessionID, "Run task", nil, "", "", "", "", ""); err != nil {
			t.Fatal(err)
		}
		_, nodeBefore, _, err := env.store.EventBounds(protocol.NodeSessionID)
		if err != nil {
			t.Fatal(err)
		}

		// Native turn.started promotes activeTurns[sessionID] from synthetic -> native.
		env.srv.handleEngineEvent(sess.SessionID, engine.Event{
			TurnID: nativeTurnID,
			Type:   protocol.EventTurnStarted,
			Payload: map[string]any{
				"synthetic_turn_id": synTurnID,
				"codex_turn_id":     nativeTurnID,
			},
		})
		env.srv.workMu.Lock()
		promoted := env.srv.activeTurns[sess.SessionID]
		env.srv.workMu.Unlock()
		if promoted != nativeTurnID {
			t.Fatalf("expected activeTurns promoted to %q, got %q", nativeTurnID, promoted)
		}

		// Spawn a subagent stamped with synthetic turn ID (missing agent.completed).
		env.srv.handleEngineEvent(sess.SessionID, engine.Event{
			TurnID: synTurnID,
			ItemID: "ag_codex_syn",
			Type:   protocol.EventAgentSpawned,
			Payload: map[string]any{
				"agent_id": "ag_codex_syn",
				"name":     "UltraCode",
				"role":     "UltraCode",
				"status":   "running",
			},
		})
		env.srv.handleEngineEvent(sess.SessionID, engine.Event{
			TurnID: nativeTurnID,
			Type:   protocol.EventTurnCompleted,
		})

		env.srv.workMu.Lock()
		remaining := env.srv.activeTurns[sess.SessionID]
		env.srv.workMu.Unlock()
		if remaining != "" {
			t.Fatalf("expected activeTurns cleared, got %q", remaining)
		}
		if rec, ok := env.srv.getAgent(sess.SessionID, "ag_codex_syn"); !ok || rec.Status != "completed" {
			t.Fatalf("expected ag_codex_syn completed, got ok=%v rec=%+v", ok, rec)
		}
		apiSess := listSessionsViaAPI(t, env)[sess.SessionID]
		if apiSess.State != protocol.SessionStateIdle || apiSess.ActiveAgentCount != 0 {
			t.Fatalf("GET /api/v1/sessions expected idle/0, got state=%q active=%d", apiSess.State, apiSess.ActiveAgentCount)
		}
		evSess, ok := latestSessionUpdatedFromStore(t, env, sess.SessionID, nodeBefore)
		if !ok || evSess.State != protocol.SessionStateIdle || evSess.ActiveAgentCount != 0 {
			t.Fatalf("EventSessionUpdated expected idle/0, got ok=%v state=%q active=%d", ok, evSess.State, evSess.ActiveAgentCount)
		}
	})

	t.Run("EventTurnCompleted clears activeTurns via synthetic_turn_id even without prior promotion", func(t *testing.T) {
		sess, err := env.srv.createSessionWithOpts("ws_q", "Codex SynComplete", engine.EngineCodexAppServer, "", "ask", "high", "standard", false)
		if err != nil {
			t.Fatal(err)
		}
		synTurnID := "trn_syn_only"
		nativeTurnID := "codex-native-late-2"
		if _, err := env.srv.startTurnReserved(context.Background(), synTurnID, sess.SessionID, "Run task", nil, "", "", "", "", ""); err != nil {
			t.Fatal(err)
		}
		_, nodeBefore, _, err := env.store.EventBounds(protocol.NodeSessionID)
		if err != nil {
			t.Fatal(err)
		}

		// Spawn a subagent with synthetic turn ID and a genuinely live detached helper.
		env.srv.handleEngineEvent(sess.SessionID, engine.Event{
			TurnID: synTurnID,
			ItemID: "ag_codex_orphan",
			Type:   protocol.EventAgentSpawned,
			Payload: map[string]any{
				"agent_id": "ag_codex_orphan",
				"name":     "codex-sub",
				"role":     "worker",
				"status":   "running",
			},
		})
		env.srv.handleEngineEvent(sess.SessionID, engine.Event{
			TurnID: nativeTurnID,
			Type:   protocol.EventTurnCompleted,
			Payload: map[string]any{
				"synthetic_turn_id": synTurnID,
			},
		})

		env.srv.workMu.Lock()
		remaining := env.srv.activeTurns[sess.SessionID]
		env.srv.workMu.Unlock()
		if remaining != "" {
			t.Fatalf("expected activeTurns cleared via synthetic_turn_id, got %q", remaining)
		}
		if rec, ok := env.srv.getAgent(sess.SessionID, "ag_codex_orphan"); !ok || rec.Status != "completed" {
			t.Fatalf("expected ag_codex_orphan completed, got ok=%v rec=%+v", ok, rec)
		}
		apiSess := listSessionsViaAPI(t, env)[sess.SessionID]
		if apiSess.State != protocol.SessionStateIdle || apiSess.ActiveAgentCount != 0 {
			t.Fatalf("GET /api/v1/sessions expected idle/0, got state=%q active=%d", apiSess.State, apiSess.ActiveAgentCount)
		}
		evSess, ok := latestSessionUpdatedFromStore(t, env, sess.SessionID, nodeBefore)
		if !ok || evSess.State != protocol.SessionStateIdle || evSess.ActiveAgentCount != 0 {
			t.Fatalf("EventSessionUpdated expected idle/0, got ok=%v state=%q active=%d", ok, evSess.State, evSess.ActiveAgentCount)
		}
	})
}

func TestV294_FinishTurnAgentsAcrossClaudeAndOpenCodeSubagents(t *testing.T) {
	env := newQueueTestEnv(
		t,
		&wave2Adapter{id: engine.EngineClaudeCode},
		&wave2Adapter{id: engine.EngineOpenCode},
	)
	defer env.cleanup()

	cases := []struct {
		name     string
		engineID string
		subRoles []string
		tier     string
	}{
		{name: "claude-code Task and UltraCode", engineID: engine.EngineClaudeCode, subRoles: []string{"Task", "UltraCode"}, tier: "ultra"},
		{name: "opencode task and UltraCode", engineID: engine.EngineOpenCode, subRoles: []string{"task", "UltraCode"}, tier: "ultra"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			sess, err := env.srv.createSessionWithOpts("ws_q", tc.name, tc.engineID, "", "ask", "high", tc.tier, false)
			if err != nil {
				t.Fatal(err)
			}
			turnID := "trn_" + tc.engineID + "_1"
			if _, err := env.srv.startTurnReserved(context.Background(), turnID, sess.SessionID, "Do work", nil, "", "", "", "", ""); err != nil {
				t.Fatal(err)
			}
			_, nodeBefore, _, err := env.store.EventBounds(protocol.NodeSessionID)
			if err != nil {
				t.Fatal(err)
			}

			for i, role := range tc.subRoles {
				agID := role + "_id_" + tc.engineID
				subTurn := turnID
				if i == 1 {
					// Simulate subagent carrying a mismatched turn ID without agent.completed.
					subTurn = "trn_child_mismatch_" + tc.engineID
				}
				env.srv.handleEngineEvent(sess.SessionID, engine.Event{
					TurnID: subTurn,
					ItemID: agID,
					Type:   protocol.EventAgentSpawned,
					Payload: map[string]any{
						"agent_id": agID,
						"name":     role,
						"role":     role,
						"status":   "running",
					},
				})
			}

			// Verify active count before completion reflects spawned subagents.
			before := listSessionsViaAPI(t, env)[sess.SessionID]
			if before.ActiveAgentCount != len(tc.subRoles) {
				t.Fatalf("expected active_agent_count=%d before completion, got %d", len(tc.subRoles), before.ActiveAgentCount)
			}

			// Register a genuinely live detached helper goroutine entry in agentCancels.
			liveID := "helper_live_" + tc.engineID
			env.srv.handleEngineEvent(sess.SessionID, engine.Event{
				TurnID: "",
				ItemID: liveID,
				Type:   protocol.EventAgentSpawned,
				Payload: map[string]any{
					"agent_id": liveID,
					"name":     "live-detached",
					"role":     "helper",
					"status":   "running",
				},
			})
			_, cancel := context.WithCancel(context.Background())
			defer cancel()
			env.srv.agentsMu.Lock()
			env.srv.agentCancels[env.srv.cancelKey(sess.SessionID, liveID)] = cancel
			env.srv.agentsMu.Unlock()

			// Complete turn without emitting agent.completed for Task/task/UltraCode subagents.
			env.srv.handleEngineEvent(sess.SessionID, engine.Event{
				TurnID: turnID,
				Type:   protocol.EventTurnCompleted,
			})

			for _, role := range tc.subRoles {
				agID := role + "_id_" + tc.engineID
				rec, ok := env.srv.getAgent(sess.SessionID, agID)
				if !ok || rec.Status != "completed" {
					t.Fatalf("expected %s (%s) completed, got ok=%v rec=%+v", agID, tc.engineID, ok, rec)
				}
			}
			if liveRec, ok := env.srv.getAgent(sess.SessionID, liveID); !ok || liveRec.Status != "running" {
				t.Fatalf("expected live detached helper %s preserved running, got ok=%v rec=%+v", liveID, ok, liveRec)
			}

			// While detached helper is live, active count is 1.
			apiMid := listSessionsViaAPI(t, env)[sess.SessionID]
			if apiMid.State != protocol.SessionStateIdle || apiMid.ActiveAgentCount != 1 {
				t.Fatalf("expected idle/1 with live helper, got state=%q active=%d", apiMid.State, apiMid.ActiveAgentCount)
			}
			evMid, ok := latestSessionUpdatedFromStore(t, env, sess.SessionID, nodeBefore)
			if !ok || evMid.State != protocol.SessionStateIdle || evMid.ActiveAgentCount != 1 {
				t.Fatalf("EventSessionUpdated expected idle/1 with live helper, got ok=%v state=%q active=%d", ok, evMid.State, evMid.ActiveAgentCount)
			}

			// Now finish without live detached helper -> state idle and active_agent_count == 0 everywhere.
			env.srv.agentsMu.Lock()
			delete(env.srv.agentCancels, env.srv.cancelKey(sess.SessionID, liveID))
			env.srv.agentsMu.Unlock()
			_, nodeBefore2, _, err := env.store.EventBounds(protocol.NodeSessionID)
			if err != nil {
				t.Fatal(err)
			}
			env.srv.finishTurnAgents(sess.SessionID, turnID, true, "")
			env.srv.reconcileIdleSessionActiveAgents(sess.SessionID)
			env.srv.publishSessionUpdated(sess.SessionID)

			apiFinal := listSessionsViaAPI(t, env)[sess.SessionID]
			if apiFinal.State != protocol.SessionStateIdle || apiFinal.ActiveAgentCount != 0 {
				t.Fatalf("GET /api/v1/sessions expected idle/0, got state=%q active=%d", apiFinal.State, apiFinal.ActiveAgentCount)
			}
			evFinal, ok := latestSessionUpdatedFromStore(t, env, sess.SessionID, nodeBefore2)
			if !ok || evFinal.State != protocol.SessionStateIdle || evFinal.ActiveAgentCount != 0 {
				t.Fatalf("EventSessionUpdated expected idle/0, got ok=%v state=%q active=%d", ok, evFinal.State, evFinal.ActiveAgentCount)
			}
		})
	}
}

func TestV294_RecoverOrphanedStatesAndReconstructAgentsFromStore(t *testing.T) {
	env := newQueueTestEnv(t, &wave2Adapter{id: engine.EngineCodexAppServer})
	defer env.cleanup()

	idleSess, err := env.srv.createSessionWithOpts("ws_q", "Legacy Idle", engine.EngineCodexAppServer, "", "ask", "high", "standard", false)
	if err != nil {
		t.Fatal(err)
	}
	errSess, err := env.srv.createSessionWithOpts("ws_q", "Legacy Error", engine.EngineCodexAppServer, "", "ask", "high", "standard", false)
	if err != nil {
		t.Fatal(err)
	}
	runSess, err := env.srv.createSessionWithOpts("ws_q", "Legacy Running", engine.EngineCodexAppServer, "", "ask", "high", "standard", false)
	if err != nil {
		t.Fatal(err)
	}
	helperSess, err := env.srv.createSessionWithOpts("ws_q", "Live Helper Reconstruct", engine.EngineCodexAppServer, "", "ask", "high", "standard", false)
	if err != nil {
		t.Fatal(err)
	}

	// Seed orphaned running agent.spawned events directly in SQLite (no agent.completed).
	if _, err := env.store.AppendEvent(idleSess.SessionID, "trn_1", "ag_idle_orphan", protocol.EventAgentSpawned, map[string]any{
		"agent_id": "ag_idle_orphan",
		"name":     "Task",
		"role":     "Task",
		"status":   "running",
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := env.store.AppendEvent(errSess.SessionID, "trn_2", "ag_err_orphan", protocol.EventAgentSpawned, map[string]any{
		"agent_id": "ag_err_orphan",
		"name":     "UltraCode",
		"role":     "UltraCode",
		"status":   "running",
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := env.store.AppendEvent(runSess.SessionID, "trn_3", "ag_run_orphan", protocol.EventAgentSpawned, map[string]any{
		"agent_id": "ag_run_orphan",
		"name":     "task",
		"role":     "task",
		"status":   "running",
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := env.store.AppendEvent(helperSess.SessionID, "trn_4", "ag_live_reconstruct", protocol.EventAgentSpawned, map[string]any{
		"agent_id": "ag_live_reconstruct",
		"name":     "detached",
		"role":     "helper",
		"status":   "running",
	}); err != nil {
		t.Fatal(err)
	}

	// Persist legacy inconsistent states & stale ActiveAgentCount > 0 in SQLite.
	_ = env.store.UpdateSessionState(idleSess.SessionID, protocol.SessionStateIdle, "")
	_ = env.store.UpdateSessionActiveAgents(idleSess.SessionID, 2)
	_ = env.store.UpdateSessionState(errSess.SessionID, protocol.SessionStateError, "")
	_ = env.store.UpdateSessionActiveAgents(errSess.SessionID, 3)
	_ = env.store.UpdateSessionState(runSess.SessionID, protocol.SessionStateRunning, "")
	_ = env.store.UpdateSessionActiveAgents(runSess.SessionID, 1)
	_ = env.store.UpdateSessionState(helperSess.SessionID, protocol.SessionStateIdle, "")
	_ = env.store.UpdateSessionActiveAgents(helperSess.SessionID, 1)

	// Clear in-memory agent cache so reconstructAgentsFromStore must rebuild purely from SQLite.
	env.srv.agentsMu.Lock()
	env.srv.agents = make(map[string]map[string]*protocol.AgentRecord)
	_, cancel := context.WithCancel(context.Background())
	defer cancel()
	env.srv.agentCancels[env.srv.cancelKey(helperSess.SessionID, "ag_live_reconstruct")] = cancel
	env.srv.agentsMu.Unlock()

	env.srv.recoverOrphanedSessionStates()

	sessions := listSessionsViaAPI(t, env)
	if got := sessions[idleSess.SessionID]; got.State != protocol.SessionStateIdle || got.ActiveAgentCount != 0 {
		t.Fatalf("legacy idle session not healed: state=%q active=%d", got.State, got.ActiveAgentCount)
	}
	if got := sessions[errSess.SessionID]; got.State != protocol.SessionStateError || got.ActiveAgentCount != 0 {
		t.Fatalf("legacy error session not healed: state=%q active=%d", got.State, got.ActiveAgentCount)
	}
	if got := sessions[runSess.SessionID]; got.State != protocol.SessionStateIdle || got.ActiveAgentCount != 0 {
		t.Fatalf("legacy running session not healed: state=%q active=%d", got.State, got.ActiveAgentCount)
	}

	// Verify reconstructAgentsFromStore heals orphaned "running" agent.spawned events based on event/session state.
	rebuiltIdle := env.srv.reconstructAgentsFromStore(idleSess.SessionID)
	if rec := rebuiltIdle["ag_idle_orphan"]; rec == nil || rec.Status != "completed" || rec.CompletedAt == 0 {
		t.Fatalf("expected reconstructed idle orphan completed with CompletedAt, got %+v", rec)
	}
	rebuiltErr := env.srv.reconstructAgentsFromStore(errSess.SessionID)
	if rec := rebuiltErr["ag_err_orphan"]; rec == nil || rec.Status != "failed" || rec.CompletedAt == 0 {
		t.Fatalf("expected reconstructed error orphan failed with CompletedAt, got %+v", rec)
	}
	rebuiltRun := env.srv.reconstructAgentsFromStore(runSess.SessionID)
	if rec := rebuiltRun["ag_run_orphan"]; rec == nil || rec.Status != "cancelled" || rec.CompletedAt == 0 {
		t.Fatalf("expected reconstructed restarted session orphan cancelled with CompletedAt, got %+v", rec)
	}
	rebuiltHelper := env.srv.reconstructAgentsFromStore(helperSess.SessionID)
	if rec := rebuiltHelper["ag_live_reconstruct"]; rec == nil || rec.Status != "running" {
		t.Fatalf("expected reconstructed live detached helper to stay running, got %+v", rec)
	}

	// Verify turn.completed / turn.failed / turn.interrupted events finalize preceding orphaned agents.
	seqSess, err := env.srv.createSessionWithOpts("ws_q", "Event Sequence Heal", engine.EngineCodexAppServer, "", "ask", "high", "standard", false)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = env.store.AppendEvent(seqSess.SessionID, "t1", "a1", protocol.EventAgentSpawned, map[string]any{
		"agent_id": "a1",
		"name":     "a1",
		"status":   "running",
	})
	_, _ = env.store.AppendEvent(seqSess.SessionID, "t1", "", protocol.EventTurnCompleted, map[string]any{})
	_, _ = env.store.AppendEvent(seqSess.SessionID, "t2", "a2", protocol.EventAgentSpawned, map[string]any{
		"agent_id": "a2",
		"name":     "a2",
		"status":   "running",
	})
	_, _ = env.store.AppendEvent(seqSess.SessionID, "t2", "", protocol.EventTurnInterrupted, map[string]any{})
	_, _ = env.store.AppendEvent(seqSess.SessionID, "t3", "a3", protocol.EventAgentSpawned, map[string]any{
		"agent_id": "a3",
		"name":     "a3",
		"status":   "running",
	})
	_, _ = env.store.AppendEvent(seqSess.SessionID, "t3", "", protocol.EventTurnFailed, map[string]any{"error": "boom"})
	_ = env.store.UpdateSessionState(seqSess.SessionID, protocol.SessionStateRunning, "")

	rebuiltSeq := env.srv.reconstructAgentsFromStore(seqSess.SessionID)
	if r := rebuiltSeq["a1"]; r == nil || r.Status != "completed" {
		t.Fatalf("expected a1 completed, got %+v", r)
	}
	if r := rebuiltSeq["a2"]; r == nil || r.Status != "cancelled" {
		t.Fatalf("expected a2 cancelled, got %+v", r)
	}
	if r := rebuiltSeq["a3"]; r == nil || r.Status != "failed" || r.CurrentAction != "boom" {
		t.Fatalf("expected a3 failed(boom), got %+v", r)
	}

	// Verify listSessionAgents reports 0 active on healed idle session.
	agents, active, total := env.srv.listSessionAgents(idleSess.SessionID)
	if active != 0 || total != 1 || len(agents) != 1 || agents[0].Status != "completed" {
		t.Fatalf("listSessionAgents unexpected: active=%d total=%d agents=%+v", active, total, agents)
	}
}
