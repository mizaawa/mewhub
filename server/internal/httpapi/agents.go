package httpapi

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"sort"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/mizaawa/mewhub/server/internal/auth"
	"github.com/mizaawa/mewhub/server/internal/engine"
	"github.com/mizaawa/mewhub/server/internal/protocol"
)

func isActiveAgentStatus(status string) bool {
	switch strings.ToLower(strings.TrimSpace(status)) {
	case "queued", "running", "pending":
		return true
	default:
		return false
	}
}

func isSyntheticOrPrimaryAgent(rec protocol.AgentRecord) bool {
	id := strings.ToLower(strings.TrimSpace(rec.AgentID))
	parent := strings.TrimSpace(rec.ParentAgentID)
	if parent == "" && (id == "agent_main" || id == "primary" || id == "main") {
		return true
	}
	switch id {
	case "coordinator", "researcher", "planner", "coder", "verifier":
		switch strings.TrimSpace(rec.TaskSummary) {
		case "Scan workspace structure and git state",
			"Draft structured execution plan",
			"Inspect git diff and status on turn completion":
			return true
		}
		switch strings.TrimSpace(rec.CurrentAction) {
		case "Orchestrating parallel sub-agents",
			"Executing primary worker turn",
			"Waiting for coder turn completion",
			"Workspace scan completed",
			"Workspace scan cancelled",
			"Finalizing background scan",
			"Scanning repository files",
			"Synthesizing plan from scan",
			"Plan ready",
			"Checking git status and diff",
			"Verification finished",
			"Verification cancelled",
			"All Ultra sub-agents finished",
			"Code turn completed",
			"Code turn failed",
			"Skipped due to turn failure",
			"Orchestration stopped",
			"Running turn",
			"Turn completed":
			return true
		}
	}
	if strings.HasPrefix(id, "call_") {
		switch strings.ToLower(strings.TrimSpace(rec.Name)) {
		case "wait", "close_agent", "send_input", "list_agents":
			return true
		}
	}
	return false
}

func (s *Server) upsertAgent(rec protocol.AgentRecord, eventType string) protocol.AgentRecord {
	now := time.Now().UnixMilli()
	if rec.StartedAt == 0 {
		rec.StartedAt = now
	}
	rec.UpdatedAt = now
	if isActiveAgentStatus(rec.Status) {
		rec.CompletedAt = 0
	} else {
		if rec.CompletedAt == 0 || rec.CompletedAt < rec.StartedAt {
			rec.CompletedAt = now
		}
		if rec.CompletedAt < rec.StartedAt {
			rec.CompletedAt = rec.StartedAt
		}
		if rec.UpdatedAt < rec.CompletedAt {
			rec.UpdatedAt = rec.CompletedAt
		}
	}

	s.agentsMu.Lock()
	if s.agents[rec.SessionID] == nil {
		s.agents[rec.SessionID] = make(map[string]*protocol.AgentRecord)
	}
	cp := rec
	s.agents[rec.SessionID][rec.AgentID] = &cp
	activeCount := 0
	for _, a := range s.agents[rec.SessionID] {
		if !isSyntheticOrPrimaryAgent(*a) && isActiveAgentStatus(a.Status) {
			activeCount++
		}
	}
	s.agentsMu.Unlock()

	if s.store != nil {
		_ = s.store.UpdateSessionActiveAgents(rec.SessionID, activeCount)
	}
	if eventType != "" && s.hub != nil {
		_, _ = s.hub.Publish(rec.SessionID, rec.TurnID, rec.AgentID, eventType, rec)
	}
	s.publishSessionUpdated(rec.SessionID)
	return rec
}

func (s *Server) trackAgentEventFromEngine(sessionID, turnID, itemID, evType string, payload map[string]any) {
	if payload == nil {
		return
	}
	str := func(keys ...string) string {
		for _, k := range keys {
			if v, ok := payload[k].(string); ok && v != "" {
				return v
			}
		}
		return ""
	}
	agentID := str("agent_id")
	if agentID == "" {
		agentID = itemID
	}
	if agentID == "" {
		return
	}
	now := time.Now().UnixMilli()
	s.agentsMu.Lock()
	if s.agents[sessionID] == nil {
		s.agents[sessionID] = make(map[string]*protocol.AgentRecord)
	}
	existing := s.agents[sessionID][agentID]
	var rec protocol.AgentRecord
	if existing != nil {
		rec = *existing
	} else {
		rec = protocol.AgentRecord{
			AgentID:       agentID,
			SessionID:     sessionID,
			ParentAgentID: "agent_main",
			Name:          "Sub-Agent",
			Role:          "helper",
			StartedAt:     now,
		}
	}
	if turnID != "" {
		rec.TurnID = turnID
	}
	if v := str("parent_agent_id"); v != "" {
		rec.ParentAgentID = v
	}
	if v := str("name"); v != "" {
		rec.Name = v
	}
	if v := str("role"); v != "" {
		rec.Role = v
	}
	if v := str("status"); v != "" {
		rec.Status = v
	} else {
		switch evType {
		case protocol.EventAgentSpawned:
			rec.Status = "running"
		case protocol.EventAgentCompleted:
			rec.Status = "completed"
		case protocol.EventAgentFailed:
			rec.Status = "failed"
		}
	}
	if v := str("task_summary"); v != "" {
		rec.TaskSummary = v
	}
	if v := str("prompt"); v != "" {
		rec.Prompt = v
	}
	if v := str("current_action"); v != "" {
		rec.CurrentAction = v
	}
	if v := str("output_preview"); v != "" {
		rec.OutputPreview = v
	}
	if v := str("model_ref"); v != "" {
		rec.ModelRef = v
	}
	if v := str("reasoning_effort"); v != "" {
		rec.ReasoningEffort = v
	}
	rec.UpdatedAt = now
	if isActiveAgentStatus(rec.Status) {
		rec.CompletedAt = 0
	} else {
		if ct := int64FromAny(payload["completed_at"]); ct > 0 {
			rec.CompletedAt = ct
		}
		if rec.CompletedAt == 0 || rec.CompletedAt < rec.StartedAt {
			rec.CompletedAt = now
		}
		if rec.CompletedAt < rec.StartedAt {
			rec.CompletedAt = rec.StartedAt
		}
		if rec.UpdatedAt < rec.CompletedAt {
			rec.UpdatedAt = rec.CompletedAt
		}
	}
	cp := rec
	s.agents[sessionID][agentID] = &cp
	activeCount := 0
	for _, a := range s.agents[sessionID] {
		if !isSyntheticOrPrimaryAgent(*a) && isActiveAgentStatus(a.Status) {
			activeCount++
		}
	}
	s.agentsMu.Unlock()

	if s.store != nil {
		_ = s.store.UpdateSessionActiveAgents(sessionID, activeCount)
	}
}

func (s *Server) reconstructAgentsFromStore(sessionID string) map[string]*protocol.AgentRecord {
	rebuilt := make(map[string]*protocol.AgentRecord)
	if s.store == nil {
		return rebuilt
	}
	evs, err := s.store.ListEventsByTypePrefixes(sessionID, []string{
		"agent.",
		protocol.EventTurnCompleted,
		protocol.EventTurnFailed,
		protocol.EventTurnInterrupted,
		protocol.EventSessionStateChanged,
	})
	if err != nil || len(evs) == 0 {
		return rebuilt
	}

	prefix := sessionID + "\x00"
	s.agentsMu.Lock()
	var liveCancels map[string]bool
	for k := range s.agentCancels {
		if strings.HasPrefix(k, prefix) {
			if liveCancels == nil {
				liveCancels = make(map[string]bool)
			}
			liveCancels[strings.TrimPrefix(k, prefix)] = true
		}
	}
	s.agentsMu.Unlock()

	finalizeActive := func(status, action string, ts int64) {
		for _, rec := range rebuilt {
			if rec == nil || isSyntheticOrPrimaryAgent(*rec) || !isActiveAgentStatus(rec.Status) {
				continue
			}
			if liveCancels[rec.AgentID] {
				continue
			}
			rec.Status = status
			if action != "" {
				rec.CurrentAction = action
			}
			if rec.CompletedAt == 0 || rec.CompletedAt < rec.StartedAt {
				rec.CompletedAt = ts
			}
			if rec.CompletedAt < rec.StartedAt {
				rec.CompletedAt = rec.StartedAt
			}
			if rec.UpdatedAt < rec.CompletedAt {
				rec.UpdatedAt = rec.CompletedAt
			}
		}
	}

	for _, ev := range evs {
		var p map[string]any
		if len(ev.Payload) > 0 {
			if err := json.Unmarshal(ev.Payload, &p); err != nil {
				p = nil
			}
		}
		str := func(keys ...string) string {
			if p == nil {
				return ""
			}
			for _, k := range keys {
				if v, ok := p[k].(string); ok && v != "" {
					return v
				}
			}
			return ""
		}

		switch ev.Type {
		case protocol.EventTurnCompleted:
			finalizeActive("completed", "Turn completed", ev.TSMs)
			continue
		case protocol.EventTurnInterrupted:
			finalizeActive("cancelled", "Interrupted", ev.TSMs)
			continue
		case protocol.EventTurnFailed:
			finalizeActive("failed", firstNonEmpty(str("error"), "Turn failed"), ev.TSMs)
			continue
		case protocol.EventSessionStateChanged:
			state := strings.ToLower(strings.TrimSpace(str("state")))
			reason := strings.ToLower(strings.TrimSpace(str("reason")))
			switch state {
			case protocol.SessionStateError:
				finalizeActive("failed", firstNonEmpty(str("error"), "Turn failed"), ev.TSMs)
			case protocol.SessionStateIdle:
				if reason == "recovered_after_restart" || reason == "hard_kill" {
					finalizeActive("cancelled", "Interrupted", ev.TSMs)
				} else {
					finalizeActive("completed", "Turn completed", ev.TSMs)
				}
			}
			continue
		}

		if p == nil {
			continue
		}
		agentID := str("agent_id")
		if agentID == "" {
			agentID = ev.ItemID
		}
		if agentID == "" {
			continue
		}
		rec := rebuilt[agentID]
		if rec == nil {
			rec = &protocol.AgentRecord{
				AgentID:   agentID,
				SessionID: sessionID,
				Name:      "Sub-Agent",
				Role:      "helper",
				StartedAt: ev.TSMs,
			}
			rebuilt[agentID] = rec
		}
		if ev.TurnID != "" {
			rec.TurnID = ev.TurnID
		} else if v := str("turn_id"); v != "" {
			rec.TurnID = v
		}
		if v := str("parent_agent_id"); v != "" {
			rec.ParentAgentID = v
		}
		if v := str("name"); v != "" {
			rec.Name = v
		}
		if v := str("role"); v != "" {
			rec.Role = v
		}
		if v := str("status"); v != "" {
			rec.Status = v
		} else {
			switch ev.Type {
			case protocol.EventAgentSpawned:
				rec.Status = "running"
			case protocol.EventAgentCompleted:
				rec.Status = "completed"
			case protocol.EventAgentFailed:
				rec.Status = "failed"
			}
		}
		if v := str("model_ref"); v != "" {
			rec.ModelRef = v
		}
		if v := str("reasoning_effort"); v != "" {
			rec.ReasoningEffort = v
		}
		if v := str("task_summary"); v != "" {
			rec.TaskSummary = v
		}
		if v := str("prompt"); v != "" {
			rec.Prompt = v
		}
		if v := str("current_action"); v != "" {
			rec.CurrentAction = v
		}
		if v := str("output_preview"); v != "" {
			rec.OutputPreview = v
		}
		if tok := int64FromAny(p["tokens_used"]); tok > 0 {
			rec.TokensUsed = tok
		}
		if st := int64FromAny(p["started_at"]); st > 0 {
			rec.StartedAt = st
		} else if rec.StartedAt == 0 {
			rec.StartedAt = ev.TSMs
		}
		if ut := int64FromAny(p["updated_at"]); ut > 0 {
			rec.UpdatedAt = ut
		} else {
			rec.UpdatedAt = ev.TSMs
		}
		if isActiveAgentStatus(rec.Status) {
			rec.CompletedAt = 0
		} else {
			if ct := int64FromAny(p["completed_at"]); ct > 0 {
				rec.CompletedAt = ct
			}
			if rec.CompletedAt == 0 || rec.CompletedAt < rec.StartedAt {
				rec.CompletedAt = ev.TSMs
			}
			if rec.CompletedAt < rec.StartedAt {
				rec.CompletedAt = rec.StartedAt
			}
			if rec.UpdatedAt < rec.CompletedAt {
				rec.UpdatedAt = rec.CompletedAt
			}
		}
	}

	if sess, sessErr := s.store.GetSession(sessionID); sessErr == nil && sess != nil {
		ts := sess.UpdatedAt
		if ts == 0 {
			ts = time.Now().UnixMilli()
		}
		switch sess.State {
		case protocol.SessionStateIdle:
			finalizeActive("completed", "Turn completed", ts)
		case protocol.SessionStateError:
			finalizeActive("failed", "Turn failed", ts)
		}
	}
	return rebuilt
}

func (s *Server) ensureSessionAgentsLoaded(sessionID string) map[string]protocol.AgentRecord {
	s.agentsMu.Lock()
	m := s.agents[sessionID]
	if len(m) > 0 {
		snap := make(map[string]protocol.AgentRecord, len(m))
		for k, v := range m {
			snap[k] = *v
		}
		s.agentsMu.Unlock()
		return snap
	}
	s.agentsMu.Unlock()

	rebuilt := s.reconstructAgentsFromStore(sessionID)
	if len(rebuilt) == 0 {
		return map[string]protocol.AgentRecord{}
	}

	s.agentsMu.Lock()
	if len(s.agents[sessionID]) == 0 {
		s.agents[sessionID] = rebuilt
	}
	snap := make(map[string]protocol.AgentRecord, len(s.agents[sessionID]))
	for k, v := range s.agents[sessionID] {
		snap[k] = *v
	}
	s.agentsMu.Unlock()
	return snap
}

func (s *Server) listSessionAgents(sessionID string) (agents []protocol.AgentRecord, active, total int) {
	m := s.ensureSessionAgentsLoaded(sessionID)
	agents = make([]protocol.AgentRecord, 0, len(m))
	for _, a := range m {
		if isSyntheticOrPrimaryAgent(a) {
			continue
		}
		if a.SessionID != "" && a.SessionID != sessionID {
			continue
		}
		agents = append(agents, a)
		if isActiveAgentStatus(a.Status) {
			active++
		}
	}

	sort.Slice(agents, func(i, j int) bool {
		if agents[i].StartedAt != agents[j].StartedAt {
			return agents[i].StartedAt < agents[j].StartedAt
		}
		return agents[i].AgentID < agents[j].AgentID
	})
	return agents, active, len(agents)
}

func (s *Server) listAllAgents() []protocol.AgentRecord {
	s.agentsMu.Lock()
	var out []protocol.AgentRecord
	for _, m := range s.agents {
		for _, a := range m {
			if isSyntheticOrPrimaryAgent(*a) {
				continue
			}
			out = append(out, *a)
		}
	}
	s.agentsMu.Unlock()
	if out == nil {
		out = []protocol.AgentRecord{}
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].UpdatedAt > out[j].UpdatedAt
	})
	return out
}

func (s *Server) getAgent(sessionID, agentID string) (protocol.AgentRecord, bool) {
	s.agentsMu.Lock()
	if m := s.agents[sessionID]; m != nil {
		if a, ok := m[agentID]; ok {
			s.agentsMu.Unlock()
			return *a, true
		}
		if len(m) > 0 {
			s.agentsMu.Unlock()
			return protocol.AgentRecord{}, false
		}
	}
	s.agentsMu.Unlock()

	loaded := s.ensureSessionAgentsLoaded(sessionID)
	a, ok := loaded[agentID]
	return a, ok
}

func formatScanOutput(scan engine.WorkspaceScan) string {
	var b strings.Builder
	b.WriteString(scan.Summary)
	if len(scan.TopLevel) > 0 {
		b.WriteString("\n\nTop-level entries:\n- ")
		b.WriteString(strings.Join(scan.TopLevel, "\n- "))
	}
	if len(scan.DirtySamples) > 0 {
		b.WriteString("\n\nDirty files:\n- ")
		b.WriteString(strings.Join(scan.DirtySamples, "\n- "))
	}
	return truncateRunes(b.String(), 8000)
}

func formatVerifyOutput(v engine.WorkspaceVerification) string {
	var b strings.Builder
	b.WriteString(v.Summary)
	if len(v.ChangedPaths) > 0 {
		b.WriteString("\n\nChanged files:\n- ")
		b.WriteString(strings.Join(v.ChangedPaths, "\n- "))
	}
	return truncateRunes(b.String(), 8000)
}

func truncateRunes(s string, maxRunes int) string {
	runes := []rune(s)
	if len(runes) <= maxRunes {
		return s
	}
	return string(runes[:maxRunes]) + "…"
}

func (s *Server) cancelKey(sessionID, agentID string) string {
	return sessionID + "\x00" + agentID
}

func (s *Server) finishTurnAgents(sessionID, turnID string, succeeded bool, errMsg string) {
	sess, _ := s.store.GetSession(sessionID)
	isUltra := sess != nil && engine.NormalizeExecutionTier(sess.ExecutionTier) == "ultra"
	handled := make(map[string]bool)

	if !isUltra {
		if existing, ok := s.getAgent(sessionID, "agent_main"); ok {
			handled["agent_main"] = true
			if succeeded {
				existing.Status = "completed"
				existing.CurrentAction = "Turn completed"
				if existing.OutputPreview == "" {
					existing.OutputPreview = "Turn completed."
				}
				s.upsertAgent(existing, protocol.EventAgentCompleted)
			} else {
				existing.Status = "failed"
				existing.CurrentAction = firstNonEmpty(errMsg, "Turn failed")
				if errMsg != "" {
					existing.OutputPreview = truncateRunes(errMsg, 8000)
				}
				s.upsertAgent(existing, protocol.EventAgentFailed)
			}
		}
	} else {
		if coder, ok := s.getAgent(sessionID, "coder"); ok {
			handled["coder"] = true
			if succeeded {
				coder.Status = "completed"
				coder.CurrentAction = "Code turn completed"
				if coder.OutputPreview == "" {
					coder.OutputPreview = "Code turn completed."
				}
				s.upsertAgent(coder, protocol.EventAgentCompleted)
			} else {
				coder.Status = "failed"
				coder.CurrentAction = firstNonEmpty(errMsg, "Code turn failed")
				if errMsg != "" {
					coder.OutputPreview = truncateRunes(errMsg, 8000)
				}
				s.upsertAgent(coder, protocol.EventAgentFailed)
			}
		}

		ver, hasVer := s.getAgent(sessionID, "verifier")
		coord, hasCoord := s.getAgent(sessionID, "coordinator")
		if hasVer {
			handled["verifier"] = true
		}
		if hasCoord {
			handled["coordinator"] = true
		}

		if !succeeded {
			if hasVer && isActiveAgentStatus(ver.Status) {
				ver.Status = "cancelled"
				ver.CurrentAction = "Skipped due to turn failure"
				ver.OutputPreview = firstNonEmpty(errMsg, "Skipped due to turn failure")
				s.upsertAgent(ver, protocol.EventAgentFailed)
			}
			if hasCoord {
				coord.Status = "failed"
				coord.CurrentAction = firstNonEmpty(errMsg, "Orchestration stopped")
				coord.OutputPreview = truncateRunes(firstNonEmpty(errMsg, "Orchestration stopped"), 8000)
				s.upsertAgent(coord, protocol.EventAgentFailed)
			}
		} else if hasVer || hasCoord {
			// Run verifier asynchronously only if a real/legacy verifier or coordinator record exists.
			var workPath string
			if sess != nil {
				if ws, err := s.resolveWorkspace(sess.WorkspaceID); err == nil {
					workPath = ws.Path
					if sess.WorktreePath != "" {
						workPath = sess.WorktreePath
					}
				}
			}
			vCtx, vCancel := context.WithTimeout(context.Background(), 5*time.Second)
			s.agentsMu.Lock()
			s.agentCancels[s.cancelKey(sessionID, "verifier")] = vCancel
			s.agentsMu.Unlock()

			if hasVer {
				ver.Status = "running"
				if ver.TurnID == "" {
					ver.TurnID = turnID
				}
				ver.CurrentAction = "Checking git status and diff"
				s.upsertAgent(ver, protocol.EventAgentUpdated)
			}
			go func() {
				defer vCancel()
				defer func() {
					s.agentsMu.Lock()
					delete(s.agentCancels, s.cancelKey(sessionID, "verifier"))
					s.agentsMu.Unlock()
				}()
				report := engine.VerifyWorkspaceChanges(vCtx, workPath)
				verifyOut := formatVerifyOutput(report)
				cancelled := vCtx.Err() != nil
				if vRec, ok := s.getAgent(sessionID, "verifier"); ok {
					if cancelled {
						vRec.Status = "cancelled"
						vRec.CurrentAction = "Verification cancelled"
						s.upsertAgent(vRec, protocol.EventAgentFailed)
					} else {
						vRec.Status = "completed"
						vRec.CurrentAction = "Verification finished"
						vRec.OutputPreview = verifyOut
						s.upsertAgent(vRec, protocol.EventAgentCompleted)
					}
				}
				if cRec, ok := s.getAgent(sessionID, "coordinator"); ok {
					if cancelled {
						cRec.Status = "cancelled"
						cRec.CurrentAction = "Verification cancelled"
						s.upsertAgent(cRec, protocol.EventAgentFailed)
					} else {
						cRec.Status = "completed"
						cRec.CurrentAction = "All Ultra sub-agents finished"
						cRec.OutputPreview = verifyOut
						s.upsertAgent(cRec, protocol.EventAgentCompleted)
					}
				}
			}()
		}
	}

	s.workMu.Lock()
	hasActiveTurn := s.activeTurns[sessionID] != ""
	s.workMu.Unlock()

	for _, a := range s.ensureSessionAgentsLoaded(sessionID) {
		if handled[a.AgentID] || isSyntheticOrPrimaryAgent(a) || !isActiveAgentStatus(a.Status) {
			continue
		}
		s.agentsMu.Lock()
		_, hasLiveHelperCancel := s.agentCancels[s.cancelKey(sessionID, a.AgentID)]
		s.agentsMu.Unlock()
		if hasLiveHelperCancel {
			continue
		}
		if !((turnID != "" && a.TurnID == turnID) || !hasActiveTurn || a.TurnID == "") {
			continue
		}
		if succeeded {
			a.Status = "completed"
			a.CurrentAction = "Completed"
			s.upsertAgent(a, protocol.EventAgentCompleted)
		} else {
			if strings.EqualFold(strings.TrimSpace(errMsg), "Interrupted") {
				a.Status = "cancelled"
			} else {
				a.Status = "failed"
			}
			a.CurrentAction = firstNonEmpty(errMsg, "Turn failed")
			if errMsg != "" {
				a.OutputPreview = truncateRunes(errMsg, 8000)
			}
			s.upsertAgent(a, protocol.EventAgentFailed)
		}
	}
}

func (s *Server) reconcileIdleSessionActiveAgents(sessionID string) {
	if s.store == nil || sessionID == "" {
		return
	}
	s.workMu.Lock()
	hasActiveTurn := s.activeTurns[sessionID] != ""
	s.workMu.Unlock()

	activeCount := 0
	s.agentsMu.Lock()
	if m := s.agents[sessionID]; len(m) > 0 {
		for _, a := range m {
			if a == nil || isSyntheticOrPrimaryAgent(*a) || !isActiveAgentStatus(a.Status) {
				continue
			}
			if !hasActiveTurn {
				if _, hasLiveHelperCancel := s.agentCancels[s.cancelKey(sessionID, a.AgentID)]; !hasLiveHelperCancel {
					continue
				}
			}
			activeCount++
		}
	}
	s.agentsMu.Unlock()

	_ = s.store.UpdateSessionActiveAgents(sessionID, activeCount)
}

func (s *Server) spawnHelperAgent(sessionID, name, role, prompt, modelRef, reasoningEffort string) (protocol.AgentRecord, error) {
	sess, err := s.store.GetSession(sessionID)
	if err != nil {
		return protocol.AgentRecord{}, err
	}
	if strings.TrimSpace(prompt) == "" {
		return protocol.AgentRecord{}, errors.New("prompt is required")
	}
	role = strings.ToLower(strings.TrimSpace(role))
	if role == "" {
		role = "helper"
	}
	name = strings.TrimSpace(name)
	if name == "" {
		runes := []rune(role)
		name = strings.ToUpper(string(runes[0])) + string(runes[1:])
	}
	parent := "agent_main"
	if engine.NormalizeExecutionTier(sess.ExecutionTier) == "ultra" {
		parent = "coordinator"
	}
	if strings.TrimSpace(modelRef) == "" {
		modelRef = sess.ModelRef
	}
	if strings.TrimSpace(reasoningEffort) == "" {
		reasoningEffort = sess.ReasoningEffort
	}

	aid := "agent_sub_" + uuid.NewString()[:8]
	rec := protocol.AgentRecord{
		AgentID:         aid,
		SessionID:       sessionID,
		ParentAgentID:   parent,
		Name:            name,
		Role:            role,
		Status:          "running",
		ModelRef:        modelRef,
		ReasoningEffort: reasoningEffort,
		TaskSummary:     autoTitleFromPrompt(prompt),
		Prompt:          prompt,
		CurrentAction:   "Starting helper task",
		StartedAt:       time.Now().UnixMilli(),
	}
	rec = s.upsertAgent(rec, protocol.EventAgentSpawned)

	var workPath string
	if ws, wsErr := s.resolveWorkspace(sess.WorkspaceID); wsErr == nil {
		workPath = ws.Path
		if sess.WorktreePath != "" {
			workPath = sess.WorktreePath
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	s.agentsMu.Lock()
	s.agentCancels[s.cancelKey(sessionID, aid)] = cancel
	s.agentsMu.Unlock()

	go func() {
		defer cancel()
		defer func() {
			s.agentsMu.Lock()
			delete(s.agentCancels, s.cancelKey(sessionID, aid))
			s.agentsMu.Unlock()
		}()
		var out string
		switch role {
		case "researcher":
			scan := engine.ScanWorkspace(ctx, workPath)
			out = formatScanOutput(scan)
		case "planner":
			scan := engine.ScanWorkspace(ctx, workPath)
			out = truncateRunes(engine.BuildUltraPlan(prompt, scan), 8000)
		case "verifier":
			v := engine.VerifyWorkspaceChanges(ctx, workPath)
			out = formatVerifyOutput(v)
		default:
			scan := engine.ScanWorkspace(ctx, workPath)
			out = truncateRunes(fmt.Sprintf("Helper [%s] scoped task:\nPrompt: %s\n\nWorkspace: %s", role, prompt, formatScanOutput(scan)), 8000)
		}
		if ctx.Err() != nil {
			rec.Status = "cancelled"
			rec.CurrentAction = "Cancelled by user"
			s.upsertAgent(rec, protocol.EventAgentFailed)
			return
		}
		rec.OutputPreview = out
		rec.CurrentAction = "Output ready"
		s.upsertAgent(rec, protocol.EventAgentOutput)

		rec.Status = "completed"
		rec.CurrentAction = "Completed"
		s.upsertAgent(rec, protocol.EventAgentCompleted)
	}()

	return rec, nil
}

func (s *Server) cancelAgent(sessionID, agentID string) (protocol.AgentRecord, error) {
	key := s.cancelKey(sessionID, agentID)
	s.agentsMu.Lock()
	cancel := s.agentCancels[key]
	delete(s.agentCancels, key)
	s.agentsMu.Unlock()
	if cancel != nil {
		cancel()
	}
	rec, ok := s.getAgent(sessionID, agentID)
	if !ok {
		return protocol.AgentRecord{}, fmt.Errorf("agent %q not found in session %q", agentID, sessionID)
	}
	if isActiveAgentStatus(rec.Status) {
		rec.Status = "cancelled"
		rec.CurrentAction = "Cancelled by user"
		rec = s.upsertAgent(rec, protocol.EventAgentFailed)
	}
	return rec, nil
}

func (s *Server) handleListSessionAgents(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	sess, err := s.store.GetSession(sid)
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	agents, active, total := s.listSessionAgents(sid)
	if filterAID := strings.TrimSpace(r.URL.Query().Get("agent_id")); filterAID != "" {
		filtered := make([]protocol.AgentRecord, 0, 1)
		filteredActive := 0
		for _, a := range agents {
			if a.AgentID == filterAID {
				filtered = append(filtered, a)
				if isActiveAgentStatus(a.Status) {
					filteredActive++
				}
			}
		}
		agents = filtered
		active = filteredActive
		total = len(filtered)
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"agents":         agents,
		"active_count":   active,
		"total_count":    total,
		"execution_tier": engine.NormalizeExecutionTier(sess.ExecutionTier),
	})
}

func (s *Server) handleGetSessionAgent(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	aid := r.PathValue("aid")
	rec, ok := s.getAgent(sid, aid)
	if !ok {
		writeError(w, http.StatusNotFound, "agent not found")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"agent": rec})
}

func (s *Server) handleGetSessionAgentEvents(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	aid := r.PathValue("aid")
	if _, err := s.store.GetSession(sid); err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	if s.hub != nil {
		s.hub.FlushSession(sid)
	}
	rec, ok := s.getAgent(sid, aid)
	if !ok {
		writeError(w, http.StatusNotFound, "agent not found")
		return
	}
	evs, err := s.store.ListEventsByTypePrefixes(sid, []string{"agent.", "reasoning.", "tool.", "message."})
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	isPrimary := aid == "coder" || aid == "agent_main"
	seenEventIDs := make(map[string]struct{}, len(evs))
	filtered := []protocol.EventEnvelope{}
	for _, ev := range evs {
		if ev.EventID != "" {
			if _, dup := seenEventIDs[ev.EventID]; dup {
				continue
			}
		}
		var meta struct {
			AgentID string `json:"agent_id"`
		}
		_ = json.Unmarshal(ev.Payload, &meta)
		if ev.ItemID == aid || meta.AgentID == aid {
			if ev.EventID != "" {
				seenEventIDs[ev.EventID] = struct{}{}
			}
			filtered = append(filtered, ev)
			continue
		}
		// Never leak sub-agent-scoped events (non-empty meta.AgentID) into the primary agent timeline.
		if isPrimary && meta.AgentID == "" && rec.TurnID != "" && ev.TurnID == rec.TurnID &&
			(strings.HasPrefix(ev.Type, "reasoning.") || strings.HasPrefix(ev.Type, "tool.") || strings.HasPrefix(ev.Type, "message.")) {
			if ev.EventID != "" {
				seenEventIDs[ev.EventID] = struct{}{}
			}
			filtered = append(filtered, ev)
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"agent":  rec,
		"events": filtered,
	})
}

func (s *Server) handleSpawnSessionAgent(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		Name            string `json:"name"`
		Role            string `json:"role"`
		Prompt          string `json:"prompt"`
		ModelRef        string `json:"model_ref"`
		ReasoningEffort string `json:"reasoning_effort"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	rec, err := s.spawnHelperAgent(sid, req.Name, req.Role, req.Prompt, req.ModelRef, req.ReasoningEffort)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{"agent": rec})
}

func (s *Server) handleCancelSessionAgent(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	aid := r.PathValue("aid")
	rec, err := s.cancelAgent(sid, aid)
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "agent": rec})
}

func (s *Server) handleListAllAgents(w http.ResponseWriter, _ *http.Request, _ *auth.Device) {
	agents := s.listAllAgents()
	active := 0
	for _, a := range agents {
		if isActiveAgentStatus(a.Status) {
			active++
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"agents":       agents,
		"active_count": active,
		"total_count":  len(agents),
	})
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if strings.TrimSpace(v) != "" {
			return v
		}
	}
	return ""
}
