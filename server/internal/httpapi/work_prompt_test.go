package httpapi

import (
	"context"
	"encoding/json"
	"strings"
	"testing"

	"github.com/mizaawa/mewhub/server/internal/engine"
	"github.com/mizaawa/mewhub/server/internal/protocol"
)

type promptRecorder struct {
	recordingAdapter
	id string
}

func (a *promptRecorder) ID() string { return a.id }

func TestWorkPlanRetainsRawHistoryAndSessionPermissions(t *testing.T) {
	_, srv, store, _, _, _ := setupV22TestServer(t)
	for _, id := range []string{engine.EngineCodexAppServer, engine.EngineClaudeCode, engine.EngineOpenCode} {
		t.Run(id, func(t *testing.T) {
			a := &promptRecorder{id: id}
			srv.engines.Register(a)
			sess, err := srv.createSession(".", "test", id, "", "sandbox_auto")
			if err != nil {
				t.Fatal(err)
			}
			const raw = "/plan update\nthen test"
			if _, err := srv.startTurn(context.Background(), sess.SessionID, raw, []string{"photo.png"}, "", "", "", "client-1"); err != nil {
				t.Fatal(err)
			}
			if len(a.workers) != 1 || len(a.workers[0].turns) != 1 {
				t.Fatal("expected a single worker turn")
			}
			turn := a.workers[0].turns[0]
			if turn.ApprovalPolicy != "sandbox_auto" || !strings.Contains(turn.Prompt, "same turn") || !strings.HasSuffix(turn.Prompt, "update\nthen test") || len(turn.Images) != 1 || turn.Images[0] != "photo.png" {
				t.Fatalf("worker input: %+v", turn)
			}
			after, err := store.GetSession(sess.SessionID)
			if err != nil || after.ApprovalPolicy != "sandbox_auto" {
				t.Fatalf("policy changed: %+v, %v", after, err)
			}
			events, err := store.ListEventsByTypePrefixes(sess.SessionID, []string{protocol.EventTurnStarted})
			if err != nil || len(events) != 1 {
				t.Fatalf("expected one user entry: %v %v", events, err)
			}
			var payload map[string]any
			if err := json.Unmarshal(events[0].Payload, &payload); err != nil || payload["prompt"] != raw || payload["text"] != raw || payload["client_msg_id"] != "client-1" {
				t.Fatalf("user entry: %s", events[0].Payload)
			}
		})
	}
}
