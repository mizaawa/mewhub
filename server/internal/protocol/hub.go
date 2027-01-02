package protocol

import (
	"encoding/json"
	"strings"
	"sync"
	"time"
)

const (
	DefaultCoalesceWindow = 40 * time.Millisecond
	DefaultCoalesceBytes  = 4096
	DefaultReplayWindow   = 2000
)

type deltaBuffer struct {
	sessionID string
	turnID    string
	itemID    string
	eventType string
	fieldName string // "delta" or "chunk"
	extra     map[string]any
	buf       strings.Builder
	timer     *time.Timer
}

type subscriber struct {
	ch        chan EventEnvelope
	sessionID string // specific sessionID, or "*" for all sessions
}

// Hub provides 40ms / 4KB delta-coalesced event persistence and live fan-out with exact seq replay
// and snapshot_reset when a reconnecting client falls behind the replay window.
type Hub struct {
	store          *Store
	coalesceWindow time.Duration
	coalesceBytes  int
	replayWindow   int

	mu      sync.Mutex
	subs    map[uint64]*subscriber
	nextSub uint64
	deltas  map[string]*deltaBuffer // keyed by sessionID (strict causal order per session)
	acks    map[string]int64        // highest client-acked seq per sessionID
	closed  bool
}

// HubOptions configures Hub parameters.
type HubOptions struct {
	CoalesceWindow time.Duration
	CoalesceBytes  int
	ReplayWindow   int
}

// NewHub constructs an Event Hub backed by Store.
func NewHub(store *Store, opts HubOptions) *Hub {
	cw := opts.CoalesceWindow
	if cw <= 0 {
		cw = DefaultCoalesceWindow
	}
	cb := opts.CoalesceBytes
	if cb <= 0 {
		cb = DefaultCoalesceBytes
	}
	rw := opts.ReplayWindow
	if rw <= 0 {
		rw = DefaultReplayWindow
	}
	return &Hub{
		store:          store,
		coalesceWindow: cw,
		coalesceBytes:  cb,
		replayWindow:   rw,
		subs:           make(map[uint64]*subscriber),
		deltas:         make(map[string]*deltaBuffer),
		acks:           make(map[string]int64),
	}
}

// Store returns the underlying protocol Store.
func (h *Hub) Store() *Store { return h.store }

// Close flushes pending deltas and closes all subscriber channels.
func (h *Hub) Close() {
	h.mu.Lock()
	if h.closed {
		h.mu.Unlock()
		return
	}
	h.closed = true
	pending := make([]*deltaBuffer, 0, len(h.deltas))
	for sid, dbuf := range h.deltas {
		if dbuf.timer != nil {
			dbuf.timer.Stop()
		}
		pending = append(pending, dbuf)
		delete(h.deltas, sid)
	}
	subs := h.subs
	h.subs = make(map[uint64]*subscriber)
	h.mu.Unlock()

	for _, p := range pending {
		_, _ = h.persistAndFanoutDelta(p)
	}
	for _, sub := range subs {
		close(sub.ch)
	}
}

// Publish persists and broadcasts an event. High-frequency delta events are coalesced up to 40ms / 4KB
// and automatically flushed before any non-delta event or different item delta on the same session.
func (h *Hub) Publish(sessionID, turnID, itemID, eventType string, payload any) (EventEnvelope, error) {
	if IsDeltaEvent(eventType) {
		if text, fieldName, extra, ok := extractDeltaText(payload); ok {
			return h.enqueueDelta(sessionID, turnID, itemID, eventType, fieldName, text, extra)
		}
	}

	// Flush any buffered delta for this session first so causal ordering is never violated.
	h.FlushSession(sessionID)

	env, err := h.store.AppendEvent(sessionID, turnID, itemID, eventType, payload)
	if err != nil {
		return EventEnvelope{}, err
	}
	h.broadcast(env)
	return env, nil
}

// FlushSession immediately persists and broadcasts any buffered delta for sessionID.
func (h *Hub) FlushSession(sessionID string) {
	h.mu.Lock()
	dbuf, ok := h.deltas[sessionID]
	if ok {
		if dbuf.timer != nil {
			dbuf.timer.Stop()
		}
		delete(h.deltas, sessionID)
	}
	h.mu.Unlock()

	if ok && dbuf != nil && dbuf.buf.Len() > 0 {
		_, _ = h.persistAndFanoutDelta(dbuf)
	}
}

func (h *Hub) enqueueDelta(sessionID, turnID, itemID, eventType, fieldName, text string, extra map[string]any) (EventEnvelope, error) {
	var toFlush *deltaBuffer

	h.mu.Lock()
	if h.closed {
		h.mu.Unlock()
		return EventEnvelope{}, nil
	}
	cur, ok := h.deltas[sessionID]
	if ok && (cur.eventType != eventType || cur.itemID != itemID || cur.turnID != turnID || cur.fieldName != fieldName) {
		if cur.timer != nil {
			cur.timer.Stop()
		}
		toFlush = cur
		delete(h.deltas, sessionID)
		ok = false
	}

	if !ok {
		cur = &deltaBuffer{
			sessionID: sessionID,
			turnID:    turnID,
			itemID:    itemID,
			eventType: eventType,
			fieldName: fieldName,
			extra:     extra,
		}
		h.deltas[sessionID] = cur
		cur.timer = time.AfterFunc(h.coalesceWindow, func() {
			h.FlushSession(sessionID)
		})
	}
	cur.buf.WriteString(text)

	var overflowFlush *deltaBuffer
	if cur.buf.Len() >= h.coalesceBytes {
		if cur.timer != nil {
			cur.timer.Stop()
		}
		overflowFlush = cur
		delete(h.deltas, sessionID)
	}
	h.mu.Unlock()

	var lastEnv EventEnvelope
	var err error
	if toFlush != nil {
		lastEnv, err = h.persistAndFanoutDelta(toFlush)
		if err != nil {
			return EventEnvelope{}, err
		}
	}
	if overflowFlush != nil {
		lastEnv, err = h.persistAndFanoutDelta(overflowFlush)
		if err != nil {
			return EventEnvelope{}, err
		}
	}
	return lastEnv, nil
}

func (h *Hub) persistAndFanoutDelta(dbuf *deltaBuffer) (EventEnvelope, error) {
	payload := make(map[string]any, len(dbuf.extra)+1)
	for k, v := range dbuf.extra {
		payload[k] = v
	}
	payload[dbuf.fieldName] = dbuf.buf.String()

	env, err := h.store.AppendEvent(dbuf.sessionID, dbuf.turnID, dbuf.itemID, dbuf.eventType, payload)
	if err != nil {
		return EventEnvelope{}, err
	}
	h.broadcast(env)
	return env, nil
}

func extractDeltaText(payload any) (text, fieldName string, extra map[string]any, ok bool) {
	var m map[string]any
	switch v := payload.(type) {
	case map[string]any:
		m = v
	default:
		raw, err := json.Marshal(v)
		if err != nil {
			return "", "", nil, false
		}
		if err := json.Unmarshal(raw, &m); err != nil {
			return "", "", nil, false
		}
	}
	for _, key := range []string{"delta", "chunk", "text"} {
		if s, isStr := m[key].(string); isStr {
			rest := make(map[string]any, len(m))
			for k, val := range m {
				if k != key {
					rest[k] = val
				}
			}
			return s, key, rest, true
		}
	}
	return "", "", nil, false
}

// SubscriptionResult holds replay events (or a snapshot_reset) and the live event channel.
type SubscriptionResult struct {
	Replay        []EventEnvelope
	SnapshotReset *EventEnvelope
	HeadSeq       int64
	Live          <-chan EventEnvelope
	Cancel        func()
}

// Subscribe attaches a live subscriber and computes exact catch-up replay from lastSeq,
// emitting a session.snapshot_reset if the gap exceeds the replay window.
func (h *Hub) Subscribe(sessionID string, lastSeq int64) (*SubscriptionResult, error) {
	h.FlushSession(sessionID)

	// Register live channel BEFORE reading SQLite so zero events are missed in the gap.
	ch := make(chan EventEnvelope, 1024)
	h.mu.Lock()
	if h.closed {
		h.mu.Unlock()
		close(ch)
		return &SubscriptionResult{Live: ch, Cancel: func() {}}, nil
	}
	h.nextSub++
	subID := h.nextSub
	h.subs[subID] = &subscriber{ch: ch, sessionID: sessionID}
	h.mu.Unlock()

	cancel := func() {
		h.mu.Lock()
		if sub, exists := h.subs[subID]; exists {
			delete(h.subs, subID)
			close(sub.ch)
		}
		h.mu.Unlock()
	}

	if sessionID == "*" || sessionID == NodeSessionID {
		return &SubscriptionResult{Live: ch, Cancel: cancel}, nil
	}

	minSeq, maxSeq, count, err := h.store.EventBounds(sessionID)
	if err != nil {
		cancel()
		return nil, err
	}

	needSnapshot := false
	if count > 0 {
		if lastSeq > 0 && lastSeq < minSeq-1 {
			needSnapshot = true
		} else if maxSeq-lastSeq > int64(h.replayWindow) {
			needSnapshot = true
		}
	}

	if needSnapshot {
		snap, err := h.buildSnapshotReset(sessionID, maxSeq)
		if err != nil {
			cancel()
			return nil, err
		}
		return &SubscriptionResult{
			SnapshotReset: &snap,
			HeadSeq:       maxSeq,
			Live:          ch,
			Cancel:        cancel,
		}, nil
	}

	replay, err := h.store.ListEventsAfter(sessionID, lastSeq, h.replayWindow)
	if err != nil {
		cancel()
		return nil, err
	}
	head := lastSeq
	if len(replay) > 0 {
		head = replay[len(replay)-1].Seq
	} else if maxSeq > head {
		head = maxSeq
	}

	return &SubscriptionResult{
		Replay:  replay,
		HeadSeq: head,
		Live:    ch,
		Cancel:  cancel,
	}, nil
}

func (h *Hub) buildSnapshotReset(sessionID string, headSeq int64) (EventEnvelope, error) {
	sess, _ := h.store.GetSession(sessionID)
	approvals, _ := h.store.ListPendingApprovals(sessionID)
	queued, _ := h.store.ListQueuedMessages(sessionID)
	if queued == nil {
		queued = []QueuedMessage{}
	}
	recentLimit := 200
	if h.replayWindow < recentLimit {
		recentLimit = h.replayWindow
	}
	recent, _ := h.store.ListRecentEvents(sessionID, recentLimit)

	payload, err := json.Marshal(map[string]any{
		"session":           sess,
		"head_seq":          headSeq,
		"pending_approvals": approvals,
		"queued_messages":   queued,
		"recent_events":     recent,
		"reason":            "replay_window_exceeded",
	})
	if err != nil {
		return EventEnvelope{}, err
	}
	return EventEnvelope{
		Proto:     ProtocolVersion,
		EventID:   "evt_snap_" + newEventUUID(),
		NodeID:    h.store.nodeID,
		SessionID: sessionID,
		Seq:       headSeq,
		TSMs:      time.Now().UnixMilli(),
		Type:      EventSessionSnapshotReset,
		Payload:   payload,
	}, nil
}

// RecordAck records that a client has received up to seq for sessionID.
func (h *Hub) RecordAck(sessionID string, seq int64) {
	h.mu.Lock()
	if seq > h.acks[sessionID] {
		h.acks[sessionID] = seq
	}
	h.mu.Unlock()
}

// IsAcked returns true if any client has acknowledged >= targetSeq for sessionID.
func (h *Hub) IsAcked(sessionID string, targetSeq int64) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.acks[sessionID] >= targetSeq
}

func (h *Hub) broadcast(env EventEnvelope) {
	h.mu.Lock()
	defer h.mu.Unlock()
	incomingDelta := IsDeltaEvent(env.Type)
	for _, sub := range h.subs {
		if sub.sessionID != "*" && sub.sessionID != env.SessionID {
			continue
		}
		select {
		case sub.ch <- env:
			continue
		default:
		}
		if incomingDelta {
			// Slow subscriber: shed streaming delta rather than evicting critical lifecycle events.
			continue
		}
		n := len(sub.ch)
		keep := make([]EventEnvelope, 0, n)
		evicted := false
		for i := 0; i < n; i++ {
			select {
			case old := <-sub.ch:
				if !evicted && IsDeltaEvent(old.Type) {
					evicted = true
					continue
				}
				keep = append(keep, old)
			default:
				i = n
			}
		}
		if !evicted && len(keep) >= cap(sub.ch) && len(keep) > 0 {
			// No buffered delta available to shed; drop the oldest unread item so the critical event fits.
			keep = keep[1:]
		}
		for _, old := range keep {
			select {
			case sub.ch <- old:
			default:
			}
		}
		select {
		case sub.ch <- env:
		default:
		}
	}
}
