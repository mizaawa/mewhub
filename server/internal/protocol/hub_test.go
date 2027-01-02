package protocol

import (
	"path/filepath"
	"testing"
	"time"
)

func TestHubSubscriberBufferCapacity1024AndOverflowPreference(t *testing.T) {
	tmp := t.TempDir()
	st, err := OpenStore(StoreOptions{
		DBPath:   filepath.Join(tmp, "hub_overflow.db"),
		NodeID:   "ed25519:node-overflow",
		BlobsDir: filepath.Join(tmp, "blobs"),
	})
	if err != nil {
		t.Fatalf("OpenStore: %v", err)
	}
	defer st.Close()

	hub := NewHub(st, HubOptions{CoalesceWindow: 10 * time.Millisecond})
	defer hub.Close()

	sess, err := st.CreateSession(Session{WorkspaceID: "ws1", Title: "Overflow"})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}

	sub, err := hub.Subscribe(sess.SessionID, 0)
	if err != nil {
		t.Fatalf("Subscribe: %v", err)
	}
	defer sub.Cancel()

	if cap(sub.Live) != 1024 {
		t.Fatalf("expected subscriber buffer capacity 1024, got %d", cap(sub.Live))
	}

	// 1. Fill buffer with 1 lifecycle event + 1023 delta events.
	hub.broadcast(EventEnvelope{SessionID: sess.SessionID, Seq: 1, Type: EventToolStarted})
	for i := 2; i <= 1024; i++ {
		hub.broadcast(EventEnvelope{SessionID: sess.SessionID, Seq: int64(i), Type: EventMessageDelta})
	}

	// 2. Incoming delta when full MUST be dropped without evicting the buffered lifecycle event.
	hub.broadcast(EventEnvelope{SessionID: sess.SessionID, Seq: 1025, Type: EventMessageDelta})

	// 3. Incoming critical lifecycle event when full MUST evict a buffered delta (preserving seq 1)
	//    and be enqueued at the tail in FIFO order.
	hub.broadcast(EventEnvelope{SessionID: sess.SessionID, Seq: 1026, Type: EventToolCompleted})

	got := make([]EventEnvelope, 0, 1024)
	for len(sub.Live) > 0 {
		got = append(got, <-sub.Live)
	}
	if len(got) != 1024 {
		t.Fatalf("expected 1024 buffered events, got %d", len(got))
	}
	if got[0].Seq != 1 || got[0].Type != EventToolStarted {
		t.Fatalf("expected oldest lifecycle event preserved at index 0, got %+v", got[0])
	}
	if got[len(got)-1].Seq != 1026 || got[len(got)-1].Type != EventToolCompleted {
		t.Fatalf("expected incoming critical event at tail, got %+v", got[len(got)-1])
	}
	for _, ev := range got {
		if ev.Seq == 1025 {
			t.Fatalf("overflow delta seq 1025 should have been dropped")
		}
	}

	// 4. When all 1024 buffered items are critical lifecycle events, incoming critical event evicts oldest.
	for i := 1; i <= 1024; i++ {
		hub.broadcast(EventEnvelope{SessionID: sess.SessionID, Seq: int64(2000 + i), Type: EventToolStarted})
	}
	hub.broadcast(EventEnvelope{SessionID: sess.SessionID, Seq: 4000, Type: EventTurnCompleted})

	gotCrit := make([]EventEnvelope, 0, 1024)
	for len(sub.Live) > 0 {
		gotCrit = append(gotCrit, <-sub.Live)
	}
	if len(gotCrit) != 1024 {
		t.Fatalf("expected 1024 buffered critical events, got %d", len(gotCrit))
	}
	if gotCrit[0].Seq != 2002 {
		t.Fatalf("expected oldest critical event (2001) evicted, got head seq %d", gotCrit[0].Seq)
	}
	if gotCrit[len(gotCrit)-1].Seq != 4000 || gotCrit[len(gotCrit)-1].Type != EventTurnCompleted {
		t.Fatalf("expected final critical event seq 4000 at tail, got %+v", gotCrit[len(gotCrit)-1])
	}
}
