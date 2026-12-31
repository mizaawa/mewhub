package httpapi

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unicode"

	"github.com/google/uuid"

	"github.com/mizaawa/mewhub/server/internal/auth"
	"github.com/mizaawa/mewhub/server/internal/config"
	"github.com/mizaawa/mewhub/server/internal/engine"
	"github.com/mizaawa/mewhub/server/internal/notify"
	"github.com/mizaawa/mewhub/server/internal/protocol"
	"github.com/mizaawa/mewhub/server/internal/sandbox"
	"github.com/mizaawa/mewhub/server/internal/updater"
	"github.com/mizaawa/mewhub/server/internal/vault"
	"github.com/mizaawa/mewhub/server/internal/workspace"
)

func (s *Server) handleHealthz(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"status":  "ok",
		"node_id": s.cfg.NodeID,
	})
}

func (s *Server) handleReadyz(w http.ResponseWriter, _ *http.Request) {
	if s.draining.Load() {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{
			"status": "draining",
		})
		return
	}
	if err := s.store.DB().Ping(); err != nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{
			"status": "db_unhealthy",
			"error":  err.Error(),
		})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"status":        "ready",
		"security_tier": string(s.sandboxProbe.Tier),
	})
}

func (s *Server) handleAuthConnect(w http.ResponseWriter, r *http.Request) {
	var req auth.ConnectRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	clientIP := auth.ClientIP(r, s.cfg.BehindProxy)
	resp, retryAfter, err := s.auth.Connect(clientIP, req)
	if err != nil {
		switch {
		case errors.Is(err, auth.ErrIPBanned), errors.Is(err, auth.ErrRateLimited):
			if retryAfter > 0 {
				w.Header().Set("Retry-After", strconv.Itoa(int(retryAfter.Seconds())+1))
			}
			writeError(w, http.StatusTooManyRequests, err.Error())
		case errors.Is(err, auth.ErrInvalidSecret):
			writeError(w, http.StatusUnauthorized, err.Error())
		default:
			writeError(w, http.StatusBadRequest, err.Error())
		}
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleAuthRefresh(w http.ResponseWriter, r *http.Request) {
	resp, err := s.auth.RefreshToken(r)
	if err != nil {
		status := http.StatusUnauthorized
		if errors.Is(err, auth.ErrDeviceRevoked) {
			status = http.StatusForbidden
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleCapabilities(w http.ResponseWriter, _ *http.Request, _ *auth.Device) {
	writeJSON(w, http.StatusOK, s.CapabilitiesPayload())
}

func (s *Server) handleUpdateNodeConfig(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	var req struct {
		SandboxNetwork *bool `json:"sandbox_network"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}

	s.cfgMu.Lock()
	prevSandboxNet := s.cfg.SandboxNetwork
	if req.SandboxNetwork != nil {
		v := *req.SandboxNetwork
		s.cfg.SandboxNetwork = &v
	}
	if s.cfgPath != "" {
		if err := config.Save(s.cfgPath, s.cfg); err != nil {
			s.cfg.SandboxNetwork = prevSandboxNet
			s.cfgMu.Unlock()
			writeError(w, http.StatusInternalServerError, fmt.Sprintf("save config: %v", err))
			return
		}
	}
	sandboxNet := s.cfg.EffectiveSandboxNetwork()
	s.cfgMu.Unlock()

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":              true,
		"sandbox_network": sandboxNet,
		"capabilities":    s.CapabilitiesPayload(),
	})
}

func (s *Server) handleListDevices(w http.ResponseWriter, _ *http.Request, _ *auth.Device) {
	devs, err := s.auth.ListDevices()
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"devices": devs})
}

func (s *Server) handleRevokeDevice(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	id := r.PathValue("device_id")
	if err := s.auth.RevokeDevice(id); err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"revoked": true, "device_id": id})
}

func (s *Server) handleWS(w http.ResponseWriter, r *http.Request, dev *auth.Device) {
	s.transport.ServeWS(w, r, dev.DeviceID)
}

func (s *Server) handleSSE(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	s.transport.ServeSSE(w, r)
}

func (s *Server) handleRPC(w http.ResponseWriter, r *http.Request, dev *auth.Device) {
	s.transport.ServeRPC(w, r, dev.DeviceID)
}

// --- Sessions & Approvals ---

func (s *Server) handleListSessions(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	inc := r.URL.Query().Get("include_archived") == "1"
	list, err := s.store.ListSessions(inc)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"sessions": list})
}

func (s *Server) handleCreateSession(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	var req struct {
		WorkspaceID     string `json:"workspace_id"`
		Title           string `json:"title"`
		EngineID        string `json:"engine_id"`
		ModelRef        string `json:"model_ref"`
		ApprovalPolicy  string `json:"approval_policy"`
		ReasoningEffort string `json:"reasoning_effort"`
		ExecutionTier   string `json:"execution_tier"`
		Pinned          bool   `json:"pinned"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	sess, err := s.createSessionWithOpts(req.WorkspaceID, req.Title, req.EngineID, req.ModelRef, req.ApprovalPolicy, req.ReasoningEffort, req.ExecutionTier, req.Pinned)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusCreated, sess)
}

func (s *Server) handleGetSession(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	sess, err := s.store.GetSession(sid)
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	approvals, _ := s.store.ListPendingApprovals(sid)
	queued, _ := s.store.ListQueuedMessages(sid)
	if queued == nil {
		queued = []protocol.QueuedMessage{}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"session":           sess,
		"pending_approvals": approvals,
		"queued_messages":   queued,
	})
}

func (s *Server) handleUpdateSession(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		Title           *string `json:"title"`
		ModelRef        *string `json:"model_ref"`
		ApprovalPolicy  *string `json:"approval_policy"`
		ReasoningEffort *string `json:"reasoning_effort"`
		ExecutionTier   *string `json:"execution_tier"`
		Pinned          *bool   `json:"pinned"`
		Archived        *bool   `json:"archived"`
		WorkspaceID     *string `json:"workspace_id"`
		GitBranch       *string `json:"git_branch"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	updated, err := s.updateSessionFields(sid, protocol.SessionUpdate{
		Title:           req.Title,
		ModelRef:        req.ModelRef,
		ApprovalPolicy:  req.ApprovalPolicy,
		ReasoningEffort: req.ReasoningEffort,
		ExecutionTier:   req.ExecutionTier,
		Pinned:          req.Pinned,
		Archived:        req.Archived,
		WorkspaceID:     req.WorkspaceID,
		GitBranch:       req.GitBranch,
	})
	if err != nil {
		status := http.StatusBadRequest
		switch {
		case errors.Is(err, protocol.ErrSessionNotFound):
			status = http.StatusNotFound
		case errors.Is(err, ErrSessionNotRebindable):
			status = http.StatusConflict
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, updated)
}

func (s *Server) handleMarkSessionRead(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		LastReadSeq int64 `json:"last_read_seq"`
	}
	if r.Body != nil {
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil && !errors.Is(err, io.EOF) {
			writeError(w, http.StatusBadRequest, "invalid json body")
			return
		}
	}
	updated, err := s.store.MarkSessionRead(sid, req.LastReadSeq)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	s.publishSessionUpdated(sid)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "session": updated})
}

func (s *Server) handleUnarchiveSession(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	archived := false
	updated, err := s.updateSessionFields(sid, protocol.SessionUpdate{Archived: &archived})
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "session": updated})
}

func (s *Server) handleArchiveSession(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	_ = s.hardKillSession(r.Context(), sid)
	if err := s.store.ArchiveSession(sid); err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	_, _ = s.hub.Publish(protocol.NodeSessionID, "", "", protocol.EventSessionArchived, map[string]any{
		"session_id": sid,
	})
	writeJSON(w, http.StatusOK, map[string]any{"archived": true, "session_id": sid})
}

func (s *Server) handleSessionEvents(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	afterSeq, _ := strconv.ParseInt(r.URL.Query().Get("after_seq"), 10, 64)
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	if limit <= 0 {
		limit = 500
	} else if limit > 2000 {
		limit = 2000
	}
	s.hub.FlushSession(sid)
	evs, err := s.store.ListEventsAfter(sid, afterSeq, limit)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if evs == nil {
		evs = []protocol.EventEnvelope{}
	}
	_, maxSeq, _, _ := s.store.EventBounds(sid)
	hasMore := len(evs) > 0 && evs[len(evs)-1].Seq < maxSeq
	writeJSON(w, http.StatusOK, map[string]any{
		"events":   evs,
		"head_seq": maxSeq,
		"has_more": hasMore,
	})
}

func (s *Server) handleStartTurnREST(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		Text            string   `json:"text"`
		Prompt          string   `json:"prompt"`
		Images          []string `json:"images"`
		Attachments     []string `json:"attachments"`
		ModelRef        string   `json:"model_ref"`
		ModelID         string   `json:"model_id"`
		ReasoningEffort string   `json:"reasoning_effort"`
		ExecutionTier   string   `json:"execution_tier"`
		ApprovalPolicy  string   `json:"approval_policy"`
		ClientMsgID     string   `json:"client_msg_id"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	clientMsgID := strings.TrimSpace(req.ClientMsgID)
	if clientMsgID != "" && s.store != nil {
		if found, cached, err := s.store.CheckDedup(clientMsgID); err == nil && found {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusAccepted)
			_, _ = w.Write(cached)
			return
		}
	}
	prompt := req.Prompt
	if prompt == "" {
		prompt = req.Text
	}
	modelRef := req.ModelRef
	if modelRef == "" {
		modelRef = req.ModelID
	}
	images := mergeUniqueStrings(req.Images, req.Attachments)
	res, err := s.startTurnOrEnqueue(r.Context(), sid, prompt, images, modelRef, req.ReasoningEffort, req.ExecutionTier, req.ApprovalPolicy, clientMsgID)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	if clientMsgID != "" && s.store != nil {
		_ = s.store.RecordDedup(clientMsgID, res)
	}
	writeJSON(w, http.StatusAccepted, res)
}

func (s *Server) handleListQueueREST(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	if _, err := s.store.GetSession(sid); err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	items, err := s.store.ListQueuedMessages(sid)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"session_id":   sid,
		"items":        items,
		"queued_count": len(items),
	})
}

func (s *Server) handleEnqueueQueueREST(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		Text            string   `json:"text"`
		Prompt          string   `json:"prompt"`
		Images          []string `json:"images"`
		Attachments     []string `json:"attachments"`
		ModelRef        string   `json:"model_ref"`
		ModelID         string   `json:"model_id"`
		ReasoningEffort string   `json:"reasoning_effort"`
		ExecutionTier   string   `json:"execution_tier"`
		ApprovalPolicy  string   `json:"approval_policy"`
		ClientMsgID     string   `json:"client_msg_id"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	prompt := req.Prompt
	if prompt == "" {
		prompt = req.Text
	}
	modelRef := req.ModelRef
	if modelRef == "" {
		modelRef = req.ModelID
	}
	images := mergeUniqueStrings(req.Images, req.Attachments)
	item, items, err := s.enqueueSessionMessage(sid, prompt, images, modelRef, req.ReasoningEffort, req.ExecutionTier, req.ApprovalPolicy, req.ClientMsgID)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{
		"queued":     true,
		"session_id": sid,
		"queue_item": item,
		"items":      items,
	})
}

func (s *Server) handleEditQueueREST(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	qid := r.PathValue("qid")
	var req struct {
		Prompt          *string   `json:"prompt"`
		Text            *string   `json:"text"`
		Images          *[]string `json:"images"`
		Attachments     *[]string `json:"attachments"`
		ModelRef        *string   `json:"model_ref"`
		ModelID         *string   `json:"model_id"`
		ReasoningEffort *string   `json:"reasoning_effort"`
		ExecutionTier   *string   `json:"execution_tier"`
		ApprovalPolicy  *string   `json:"approval_policy"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	promptPtr := req.Prompt
	if promptPtr == nil {
		promptPtr = req.Text
	}
	imagesPtr := req.Images
	if imagesPtr == nil {
		imagesPtr = req.Attachments
	}
	modelRefPtr := req.ModelRef
	if modelRefPtr == nil {
		modelRefPtr = req.ModelID
	}
	item, items, err := s.editQueuedMessage(sid, qid, protocol.QueuePatch{
		Prompt:          promptPtr,
		Images:          imagesPtr,
		ModelRef:        modelRefPtr,
		ReasoningEffort: req.ReasoningEffort,
		ExecutionTier:   req.ExecutionTier,
		ApprovalPolicy:  req.ApprovalPolicy,
	})
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrQueueItemNotFound) || errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"session_id": sid,
		"queue_item": item,
		"items":      items,
	})
}

func (s *Server) handlePopQueueREST(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	qid := r.PathValue("qid")
	item, items, err := s.popQueuedMessage(sid, qid)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrQueueItemNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"session_id": sid,
		"queue_item": item,
		"items":      items,
	})
}

func (s *Server) handleDeleteQueueREST(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	qid := r.PathValue("qid")
	item, items, err := s.deleteQueuedMessage(sid, qid)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrQueueItemNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":         true,
		"deleted":    true,
		"session_id": sid,
		"queue_id":   qid,
		"queue_item": item,
		"items":      items,
	})
}

func (s *Server) handleSteerQueueREST(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	qid := r.PathValue("qid")
	res, err := s.steerQueuedMessage(r.Context(), sid, qid)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrQueueItemNotFound) || errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleSteerREST(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		TurnID string `json:"turn_id"`
		Text   string `json:"text"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	res, err := s.steerSessionWithMode(r.Context(), sid, req.TurnID, req.Text)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleInterruptREST(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	if err := s.interruptSession(r.Context(), sid); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleForkREST(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		Title             string `json:"title"`
		CreateGitWorktree bool   `json:"create_git_worktree"`
	}
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req)
	forked, err := s.forkSession(r.Context(), sid, req.Title, req.CreateGitWorktree)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusCreated, forked)
}

func (s *Server) handleCompactSession(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	res, err := s.compactSession(r.Context(), sid)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		} else if errors.Is(err, ErrTurnAlreadyActive) {
			status = http.StatusConflict
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleReviewSession(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		Instructions string `json:"instructions"`
		BaseBranch   string `json:"base_branch"`
		CommitSHA    string `json:"commit_sha"`
	}
	if r.Body != nil {
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil && !errors.Is(err, io.EOF) {
			writeError(w, http.StatusBadRequest, "invalid json body")
			return
		}
	}
	res, err := s.reviewSessionWithTarget(r.Context(), sid, req.Instructions, req.BaseBranch, req.CommitSHA)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		} else if errors.Is(err, ErrTurnAlreadyActive) {
			status = http.StatusConflict
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleKillSessionREST(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		Level string `json:"level"`
	}
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req)
	lvl := sandbox.KillLevel(req.Level)
	if lvl == "" {
		lvl = sandbox.KillHard
	}
	if err := s.killSwitch.Trigger(r.Context(), lvl, sid); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "level": lvl})
}

func (s *Server) handleBudgetTopUp(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		DeltaUSD float64 `json:"delta_usd"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil || req.DeltaUSD <= 0 {
		writeError(w, http.StatusBadRequest, "positive delta_usd required")
		return
	}
	if s.tokens != nil {
		s.tokens.TopUpTurnUSD(sid, req.DeltaUSD)
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "usage": s.tokens.UsageOf(sid)})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleApprovalRespondREST(w http.ResponseWriter, r *http.Request, dev *auth.Device) {
	aid := r.PathValue("aid")
	var req struct {
		SessionID   string              `json:"session_id"`
		Decision    string              `json:"decision"`
		SteerText   string              `json:"steer_text"`
		Feedback    string              `json:"feedback"`
		RulePattern string              `json:"rule_pattern"`
		Answers     map[string][]string `json:"answers"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	if err := s.respondApprovalFull(r.Context(), aid, req.SessionID, req.Decision, firstNonEmpty(req.SteerText, req.Feedback), dev.DeviceID, req.Answers, req.RulePattern); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleReadBlob(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	hash := r.PathValue("hash")
	data, err := s.store.ReadBlob(hash)
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(data)
}

// --- E2EE Vault Sync ---

func (s *Server) handleSyncStatus(w http.ResponseWriter, _ *http.Request, _ *auth.Device) {
	if s.vault == nil {
		writeError(w, http.StatusServiceUnavailable, "vault not initialized")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"summary":   s.vault.Summary(),
		"conflicts": s.vault.ListConflicts(),
		"providers": s.vault.ProviderInventory(),
	})
}

func (s *Server) openSyncEntities(w http.ResponseWriter, r *http.Request, dev *auth.Device) ([]vault.SyncEntity, error) {
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 16<<20))
	if err != nil {
		return nil, fmt.Errorf("read sync body: %w", err)
	}
	var env vault.EnvelopeV1
	if err := json.Unmarshal(raw, &env); err != nil {
		return nil, fmt.Errorf("invalid envelope json: %w", err)
	}
	if env.Ciphertext == "" || env.EphemeralPub == "" || env.Sig == "" {
		return nil, errors.New("e2ee envelope fields (ephemeral_pub, nonce, ciphertext, sig) are required")
	}
	if strings.TrimSpace(env.DeviceID) == "" {
		return nil, errors.New("envelope device_id is required")
	}
	if env.DeviceID != dev.DeviceID {
		return nil, errors.New("envelope device_id mismatch")
	}
	expectedAAD := fmt.Sprintf("%s:%s:sync:v1", s.cfg.NodeID, dev.DeviceID)
	if env.AAD != expectedAAD {
		return nil, errors.New("envelope aad mismatch")
	}

	nodeXPriv, err := s.cfg.X25519PrivateKey()
	if err != nil {
		return nil, fmt.Errorf("load node x25519 key: %w", err)
	}
	devEdPub, err := dev.Ed25519PublicKey()
	if err != nil {
		return nil, err
	}

	plaintext, err := vault.OpenEnvelope(env, nodeXPriv, devEdPub)
	if err != nil {
		return nil, fmt.Errorf("decrypt e2ee envelope: %w", err)
	}

	// Accept either {"entities":[...]} wrapper or bare [...] array.
	var wrapper struct {
		Entities []vault.SyncEntity `json:"entities"`
	}
	if err := json.Unmarshal(plaintext, &wrapper); err == nil && wrapper.Entities != nil {
		return wrapper.Entities, nil
	}
	var entities []vault.SyncEntity
	if err := json.Unmarshal(plaintext, &entities); err != nil {
		return nil, fmt.Errorf("decode decrypted sync entities: %w", err)
	}
	return entities, nil
}

func (s *Server) handleSyncSnapshot(w http.ResponseWriter, r *http.Request, dev *auth.Device) {
	if s.vault == nil {
		writeError(w, http.StatusServiceUnavailable, "vault not initialized")
		return
	}
	entities, err := s.openSyncEntities(w, r, dev)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	for i := range entities {
		if w := strings.TrimSpace(entities[i].WriterDevice); w == "" || w == "_cloud_node" {
			entities[i].WriterDevice = dev.DeviceID
		}
	}
	if strings.EqualFold(strings.TrimSpace(r.URL.Query().Get("mode")), "replace") {
		rev, err := s.vault.ApplySnapshotReplace(entities)
		if err != nil {
			writeError(w, http.StatusInternalServerError, err.Error())
			return
		}
		s.materializeVaultSkills()
		s.syncGitRuntime()
		s.maybeBackfillMissingTitles()
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":        true,
			"revision":  rev,
			"summary":   s.vault.Summary(),
			"conflicts": []vault.SyncConflict{},
		})
		return
	}
	rev, report, err := s.vault.ApplySnapshotWithReport(entities, dev.DeviceID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.materializeVaultSkills()
	s.syncGitRuntime()
	s.maybeBackfillMissingTitles()
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":           true,
		"revision":     rev,
		"summary":      s.vault.Summary(),
		"conflicts":    []vault.SyncConflict{},
		"merge_report": report,
	})
}

func (s *Server) handleSyncDelta(w http.ResponseWriter, r *http.Request, dev *auth.Device) {
	if s.vault == nil {
		writeError(w, http.StatusServiceUnavailable, "vault not initialized")
		return
	}
	entities, err := s.openSyncEntities(w, r, dev)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	for i := range entities {
		if w := strings.TrimSpace(entities[i].WriterDevice); w == "" || w == "_cloud_node" {
			entities[i].WriterDevice = dev.DeviceID
		}
	}
	rev, conflicts, report, err := s.vault.ApplyDeltaWithReport(entities, dev.DeviceID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.materializeVaultSkills()
	s.syncGitRuntime()
	s.maybeBackfillMissingTitles()
	if conflicts == nil {
		conflicts = []vault.SyncConflict{}
	}
	if len(conflicts) > 0 {
		_, _ = s.hub.Publish(protocol.NodeSessionID, "", "", protocol.EventSyncConflictDetected, map[string]any{
			"conflicts": conflicts,
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":           true,
		"revision":     rev,
		"conflicts":    conflicts,
		"summary":      s.vault.Summary(),
		"merge_report": report,
	})
}

func (s *Server) handleSyncRevoke(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	if s.vault == nil {
		writeError(w, http.StatusServiceUnavailable, "vault not initialized")
		return
	}
	var req struct {
		EntityIDs []string `json:"entity_ids"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	if err := s.vault.RevokeEntities(req.EntityIDs); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	// Immediately revoke all active ephemeral session tokens so revoked keys can no longer be used.
	if s.tokens != nil {
		s.tokens.RevokeAll()
	}
	s.materializeVaultSkills()
	s.syncGitRuntime()
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "summary": s.vault.Summary()})
}

func (s *Server) handleListConflicts(w http.ResponseWriter, _ *http.Request, _ *auth.Device) {
	if s.vault == nil {
		writeJSON(w, http.StatusOK, map[string]any{"conflicts": []any{}})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"conflicts": s.vault.ListConflicts()})
}

func (s *Server) handleResolveConflict(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	if s.vault == nil {
		writeError(w, http.StatusServiceUnavailable, "vault not initialized")
		return
	}
	var req struct {
		EntityID   string `json:"entity_id"`
		Resolution string `json:"resolution"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	if req.EntityID == "" {
		req.EntityID = r.PathValue("entity_id")
	}
	if err := s.vault.ResolveConflict(req.EntityID, req.Resolution); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	s.syncGitRuntime()
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "summary": s.vault.Summary()})
}

func collapseDuplicateTopHeading(body string) string {
	for strings.HasPrefix(body, "# ") {
		nl := strings.IndexByte(body, '\n')
		if nl < 0 {
			break
		}
		firstLine := strings.TrimRight(body[:nl], " \t")
		trimmedRest := strings.TrimLeft(body[nl+1:], "\n")
		nextLine := trimmedRest
		if nextNL := strings.IndexByte(trimmedRest, '\n'); nextNL >= 0 {
			nextLine = trimmedRest[:nextNL]
		}
		if strings.TrimRight(nextLine, " \t") == firstLine {
			body = trimmedRest
			continue
		}
		break
	}
	return body
}

func (s *Server) materializeVaultSkills() {
	if s.vault == nil || s.paths.SkillsDir == "" {
		return
	}
	s.skillsMu.Lock()
	defer s.skillsMu.Unlock()

	if err := os.MkdirAll(s.paths.SkillsDir, 0o755); err != nil {
		return
	}
	wantDirs := make(map[string]bool)
	for _, sk := range s.vault.ListSkills() {
		slug := strings.TrimSpace(sk.Slug)
		if slug == "" {
			slug = strings.TrimSpace(sk.ID)
		}
		if slug == "" || strings.ContainsAny(slug, `/\..`) {
			continue
		}
		dirName := "mewhub-" + slug
		wantDirs[dirName] = true
		dir := filepath.Join(s.paths.SkillsDir, dirName)
		if err := os.MkdirAll(dir, 0o755); err != nil {
			continue
		}
		normalized := collapseDuplicateTopHeading(strings.ReplaceAll(sk.Content, "\r\n", "\n"))
		if strings.HasPrefix(normalized, "# ") {
			if nl := strings.IndexByte(normalized, '\n'); nl >= 0 && strings.HasPrefix(normalized[nl+1:], "\n") {
				rest := strings.TrimLeft(normalized[nl+1:], "\n")
				if strings.HasPrefix(rest, "---\n") && !strings.HasPrefix(rest[4:], "\n") && strings.Contains(rest[4:], "\n---") {
					normalized = rest
				}
			}
		}
		var md string
		if strings.HasPrefix(normalized, "---\n") && strings.Contains(normalized[4:], "\n---") {
			if closeIdx := strings.Index(normalized[4:], "\n---"); closeIdx >= 0 {
				afterClose := normalized[4+closeIdx+4:]
				if strings.HasPrefix(afterClose, "\n") {
					prefix := normalized[:4+closeIdx+4]
					bodyStart := strings.TrimLeft(afterClose, "\n")
					leadingNL := afterClose[:len(afterClose)-len(bodyStart)]
					normalized = prefix + leadingNL + collapseDuplicateTopHeading(bodyStart)
				}
			}
			md = normalized
			if !strings.HasSuffix(md, "\n") {
				md += "\n"
			}
		} else {
			desc := strings.TrimSpace(sk.Title)
			if desc == "" {
				desc = slug
			}
			md = formatSkillMarkdown(slug, desc, normalized)
		}
		_ = os.WriteFile(filepath.Join(dir, "SKILL.md"), []byte(md), 0o644)
	}
	if entries, err := os.ReadDir(s.paths.SkillsDir); err == nil {
		for _, e := range entries {
			if !e.IsDir() || !strings.HasPrefix(e.Name(), "mewhub-") {
				continue
			}
			if !wantDirs[e.Name()] {
				_ = os.RemoveAll(filepath.Join(s.paths.SkillsDir, e.Name()))
			}
		}
	}
}

// --- Workspaces, Files, Git, Previews ---

func (s *Server) handleListWorkspaces(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	s.cfgMu.Lock()
	list := append([]config.WorkspaceConfig(nil), s.cfg.Workspaces...)
	s.cfgMu.Unlock()
	enrichCtx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
	defer cancel()
	out := make([]workspaceResponse, 0, len(list))
	for _, ws := range list {
		out = append(out, enrichWorkspace(enrichCtx, ws))
	}
	writeJSON(w, http.StatusOK, map[string]any{"workspaces": out})
}

type workspaceResponse struct {
	config.WorkspaceConfig
	IsGitRepo   bool   `json:"is_git_repo"`
	GitBranch   string `json:"git_branch,omitempty"`
	DirtyCount  int    `json:"dirty_count"`
	BranchCount int    `json:"branch_count"`
	HasBranches bool   `json:"has_branches"`
}

func cleanWorkspacePath(p string) (string, error) {
	p = strings.TrimSpace(p)
	if p == "" {
		return "", nil
	}
	p = filepath.Clean(p)
	if len(p) > 1 {
		if trimmed := strings.TrimRight(p, `/\`); trimmed != "" {
			p = trimmed
		} else {
			p = string(filepath.Separator)
		}
	}
	abs, err := filepath.Abs(p)
	if err != nil {
		return "", err
	}
	abs = filepath.Clean(abs)
	if len(abs) > 1 {
		if trimmed := strings.TrimRight(abs, `/\`); trimmed != "" {
			return trimmed, nil
		}
		return string(filepath.Separator), nil
	}
	return abs, nil
}

func enrichWorkspace(ctx context.Context, ws config.WorkspaceConfig) workspaceResponse {
	resp := workspaceResponse{WorkspaceConfig: ws}
	if fi, err := os.Stat(ws.Path); err == nil && fi.IsDir() {
		if st, err := workspace.GitStatus(ctx, ws.Path); err == nil && st != nil {
			resp.IsGitRepo = st.IsGitRepo
			resp.GitBranch = st.Branch
			resp.DirtyCount = len(st.Files)
			if st.IsGitRepo {
				if branches, bErr := workspace.GitBranches(ctx, ws.Path); bErr == nil && len(branches) > 0 {
					resp.BranchCount = len(branches)
					resp.HasBranches = true
				} else {
					resp.BranchCount = 0
					resp.HasBranches = false
				}
			}
		}
	}
	return resp
}

func cleanPathEquals(a, b string) bool {
	ea := expandUserPath(a)
	eb := expandUserPath(b)
	if ea == "" || eb == "" || !filepath.IsAbs(ea) || !filepath.IsAbs(eb) {
		return false
	}
	ca, errA := cleanWorkspacePath(ea)
	cb, errB := cleanWorkspacePath(eb)
	if errA != nil || errB != nil || ca == "" || cb == "" {
		return false
	}
	return ca == cb
}

func uniquePathsWithNearestParent(cleaned string) []string {
	out := uniquePaths(cleaned)
	if len(out) > 1 {
		return out
	}
	var tail []string
	cur := cleaned
	for {
		if _, err := os.Lstat(cur); err == nil {
			if realCur, rErr := filepath.EvalSymlinks(cur); rErr == nil {
				rebuilt := filepath.Clean(realCur)
				for i := len(tail) - 1; i >= 0; i-- {
					rebuilt = filepath.Join(rebuilt, tail[i])
				}
				if rebuilt != "" && (len(out) == 0 || rebuilt != out[0]) {
					out = append(out, rebuilt)
				}
			}
			break
		}
		parent := filepath.Dir(cur)
		if parent == cur {
			break
		}
		tail = append(tail, filepath.Base(cur))
		cur = parent
	}
	return out
}

func isForbiddenWorkspaceDir(absPath string, paths config.Paths) bool {
	trimmed := strings.TrimSpace(absPath)
	if trimmed == "" {
		return true
	}
	cleaned, err := cleanWorkspacePath(trimmed)
	if err != nil || cleaned == "" {
		return true
	}
	candidates := uniquePathsWithNearestParent(cleaned)
	if len(candidates) == 0 {
		candidates = []string{cleaned}
	}
	for _, c := range candidates {
		if c == "" || c == "/" || filepath.Dir(c) == c {
			return true
		}
	}

	var exactForbidden []string
	var ancestorOrSelfForbidden []string
	var selfOrDescendantForbidden []string

	if paths.HomeDir != "" {
		ancestorOrSelfForbidden = append(ancestorOrSelfForbidden, uniquePaths(paths.HomeDir)...)
		exactForbidden = append(exactForbidden, uniquePaths(filepath.Join(paths.HomeDir, "workspaces"))...)
	}
	if paths.DataDir != "" {
		dataCands := uniquePaths(paths.DataDir)
		ancestorOrSelfForbidden = append(ancestorOrSelfForbidden, dataCands...)
		selfOrDescendantForbidden = append(selfOrDescendantForbidden, dataCands...)
	}
	for _, p := range []string{paths.ReleasesDir, paths.StagingDir, paths.RuntimesDir} {
		if p != "" {
			selfOrDescendantForbidden = append(selfOrDescendantForbidden, uniquePaths(p)...)
		}
	}

	for _, c := range candidates {
		for _, ex := range exactForbidden {
			if c == ex {
				return true
			}
		}
		for _, root := range ancestorOrSelfForbidden {
			if isSameOrAncestor(c, root) {
				return true
			}
		}
		for _, root := range selfOrDescendantForbidden {
			if isSameOrAncestor(root, c) {
				return true
			}
		}
	}
	return false
}

func sanitizeWorkspaceFolderName(name string) string {
	s := strings.TrimSpace(name)
	var b strings.Builder
	b.Grow(len(s))
	lastDash := false
	for _, r := range s {
		switch {
		case r < 0x20 || r == 0x7f:
			continue
		case r == '/' || r == '\\' || r == ':' || r == '*' || r == '?' || r == '"' || r == '<' || r == '>' || r == '|':
			if !lastDash && b.Len() > 0 {
				b.WriteByte('-')
				lastDash = true
			}
		case r == '-' || unicode.IsSpace(r):
			if !lastDash && b.Len() > 0 {
				b.WriteByte('-')
				lastDash = true
			}
		default:
			b.WriteRune(r)
			lastDash = false
		}
	}
	out := b.String()
	for strings.Contains(out, "..") {
		out = strings.ReplaceAll(out, "..", "")
	}
	for strings.Contains(out, "--") {
		out = strings.ReplaceAll(out, "--", "-")
	}
	trimEdge := func(r rune) bool {
		return r == '.' || r == '-' || unicode.IsSpace(r)
	}
	out = strings.TrimFunc(out, trimEdge)
	if runes := []rune(out); len(runes) > 64 {
		out = strings.TrimFunc(string(runes[:64]), trimEdge)
	}
	if out == "" || out == "." {
		return "project"
	}
	return out
}

func (s *Server) managedWorkspacesDir() string {
	if strings.TrimSpace(s.paths.HomeDir) != "" {
		return filepath.Join(s.paths.HomeDir, "workspaces")
	}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		return filepath.Join(home, "workspaces")
	}
	return filepath.Join(os.TempDir(), "mewhub-workspaces")
}

func (s *Server) allocateManagedWorkspacePath(baseDir, name string) (string, error) {
	cleanBase, err := cleanWorkspacePath(baseDir)
	if err != nil {
		return "", err
	}
	if err := os.MkdirAll(cleanBase, 0o755); err != nil {
		return "", err
	}
	slug := sanitizeWorkspaceFolderName(name)

	s.cfgMu.Lock()
	registered := make(map[string]bool, len(s.cfg.Workspaces))
	for _, ws := range s.cfg.Workspaces {
		if exp := expandUserPath(ws.Path); exp != "" {
			if c, cErr := cleanWorkspacePath(exp); cErr == nil && c != "" {
				registered[c] = true
			}
		}
	}
	s.cfgMu.Unlock()

	isTaken := func(candidate string) bool {
		if registered[candidate] {
			return true
		}
		_, lErr := os.Lstat(candidate)
		return lErr == nil
	}

	cand := filepath.Join(cleanBase, slug)
	if !isTaken(cand) {
		return cleanWorkspacePath(cand)
	}
	for i := 2; i <= 99; i++ {
		cand = filepath.Join(cleanBase, fmt.Sprintf("%s-%d", slug, i))
		if !isTaken(cand) {
			return cleanWorkspacePath(cand)
		}
	}
	cand = filepath.Join(cleanBase, fmt.Sprintf("%s-%s", slug, uuid.NewString()[:8]))
	return cleanWorkspacePath(cand)
}

func pathsOverlap(a, b string) bool {
	if cleanPathEquals(a, b) {
		return true
	}
	ea := expandUserPath(a)
	eb := expandUserPath(b)
	if ea == "" || eb == "" || !filepath.IsAbs(ea) || !filepath.IsAbs(eb) {
		return false
	}
	ca := uniquePaths(ea)
	cb := uniquePaths(eb)
	for _, x := range ca {
		for _, y := range cb {
			if x == y {
				return true
			}
		}
	}
	return false
}

func (s *Server) handleAddWorkspace(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	var req struct {
		ID              string `json:"id"`
		Name            string `json:"name"`
		Path            string `json:"path"`
		Mode            string `json:"mode"` // existing (default) | create | clone
		CreateIfMissing bool   `json:"create_if_missing"`
		RepoURL         string `json:"repo_url"`
		Branch          string `json:"branch"`
		GitInit         bool   `json:"git_init"`
		GitHubToken     string `json:"github_token"`
		DefaultEngine   string `json:"default_engine"`
		DefaultModel    string `json:"default_model"`
		ApprovalPolicy  string `json:"approval_policy"`
		SandboxNetwork  bool   `json:"sandbox_network"`
		Pinned          bool   `json:"pinned"`
		AdoptKey        string `json:"adopt_key"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	wsID := strings.TrimSpace(req.ID)
	if wsID == NoProjectWorkspaceID {
		writeError(w, http.StatusBadRequest, "workspace id _none is reserved")
		return
	}

	mode := strings.ToLower(strings.TrimSpace(req.Mode))
	if mode == "" {
		if req.GitInit || req.CreateIfMissing {
			mode = "create"
		} else {
			mode = "existing"
		}
	}
	if mode != "existing" && mode != "create" && mode != "clone" {
		writeError(w, http.StatusBadRequest, fmt.Sprintf("unsupported workspace mode %q", req.Mode))
		return
	}

	rawPath := strings.TrimSpace(req.Path)
	if rawPath == "" {
		switch mode {
		case "create":
			if strings.TrimSpace(req.Name) == "" {
				writeError(w, http.StatusBadRequest, "project name is required")
				return
			}
			allocated, err := s.allocateManagedWorkspacePath(s.managedWorkspacesDir(), req.Name)
			if err != nil {
				writeError(w, http.StatusInternalServerError, fmt.Sprintf("allocate workspace dir: %v", err))
				return
			}
			rawPath = allocated
		case "clone":
			if strings.TrimSpace(req.RepoURL) == "" {
				writeError(w, http.StatusBadRequest, "repo_url is required for clone mode")
				return
			}
			_, repo, err := workspace.ParseRepoSlugFromURL(req.RepoURL)
			if err != nil || strings.TrimSpace(repo) == "" {
				writeError(w, http.StatusBadRequest, "path is required or repo_url must specify a valid repository name")
				return
			}
			allocated, err := s.allocateManagedWorkspacePath(s.managedWorkspacesDir(), repo)
			if err != nil {
				writeError(w, http.StatusInternalServerError, fmt.Sprintf("allocate workspace dir: %v", err))
				return
			}
			rawPath = allocated
		default:
			writeError(w, http.StatusBadRequest, "path is required")
			return
		}
	} else {
		rawPath = expandUserPath(rawPath)
		if !filepath.IsAbs(rawPath) {
			writeError(w, http.StatusBadRequest, "workspace path must be an absolute path")
			return
		}
	}

	absPath, err := cleanWorkspacePath(rawPath)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	if isForbiddenWorkspaceDir(absPath, s.paths) {
		writeError(w, http.StatusBadRequest, "workspace path is protected or forbidden")
		return
	}

	s.cfgMu.Lock()
	for _, existing := range s.cfg.Workspaces {
		if wsID != "" && existing.ID == wsID {
			s.cfgMu.Unlock()
			writeError(w, http.StatusConflict, fmt.Sprintf("workspace %q already exists", wsID))
			return
		}
		if pathsOverlap(existing.Path, absPath) {
			s.cfgMu.Unlock()
			writeError(w, http.StatusConflict, fmt.Sprintf("workspace path %q is already registered", absPath))
			return
		}
	}
	s.cfgMu.Unlock()

	switch mode {
	case "existing":
		if fi, err := os.Stat(absPath); err != nil || !fi.IsDir() {
			writeError(w, http.StatusBadRequest, "workspace path must be an existing directory")
			return
		}
	case "create":
		if err := os.MkdirAll(absPath, 0o755); err != nil {
			writeError(w, http.StatusBadRequest, fmt.Sprintf("create workspace dir: %v", err))
			return
		}
		if req.GitInit {
			if err := workspace.GitInit(r.Context(), absPath); err != nil {
				writeError(w, http.StatusBadRequest, err.Error())
				return
			}
		}
	case "clone":
		if strings.TrimSpace(req.RepoURL) == "" {
			writeError(w, http.StatusBadRequest, "repo_url is required for clone mode")
			return
		}
		if _, err := os.Stat(absPath); err == nil {
			writeError(w, http.StatusConflict, "destination path already exists")
			return
		}
		ga := s.resolveGitAuth(req.GitHubToken)
		if err := workspace.GitClone(r.Context(), req.RepoURL, absPath, req.Branch, ga); err != nil {
			writeError(w, http.StatusBadGateway, s.scrubErrorText(err.Error(), req.GitHubToken))
			return
		}
	}

	ws := config.WorkspaceConfig{
		ID:             wsID,
		Name:           strings.TrimSpace(req.Name),
		Path:           absPath,
		DefaultEngine:  strings.TrimSpace(req.DefaultEngine),
		DefaultModel:   strings.TrimSpace(req.DefaultModel),
		ApprovalPolicy: strings.TrimSpace(req.ApprovalPolicy),
		SandboxNetwork: req.SandboxNetwork,
		Pinned:         req.Pinned,
	}
	if ws.ID == "" {
		ws.ID = "ws_" + uuid.NewString()[:8]
	}
	if ws.Name == "" {
		ws.Name = filepath.Base(absPath)
	}

	s.cfgMu.Lock()
	for _, existing := range s.cfg.Workspaces {
		if existing.ID == ws.ID {
			s.cfgMu.Unlock()
			writeError(w, http.StatusConflict, fmt.Sprintf("workspace %q already exists", ws.ID))
			return
		}
		if pathsOverlap(existing.Path, ws.Path) {
			s.cfgMu.Unlock()
			writeError(w, http.StatusConflict, fmt.Sprintf("workspace path %q is already registered", ws.Path))
			return
		}
	}
	prevLen := len(s.cfg.Workspaces)
	s.cfg.Workspaces = append(s.cfg.Workspaces, ws)
	if s.cfgPath != "" {
		if err := config.Save(s.cfgPath, s.cfg); err != nil {
			s.cfg.Workspaces = s.cfg.Workspaces[:prevLen]
			s.cfgMu.Unlock()
			writeError(w, http.StatusInternalServerError, fmt.Sprintf("save config: %v", err))
			return
		}
	}
	s.cfgMu.Unlock()

	if adoptKey := strings.TrimSpace(req.AdoptKey); adoptKey != "" && adoptKey != NoProjectWorkspaceID && s.store != nil {
		_, _ = s.store.AdoptWorkspaceSessions(adoptKey, ws.ID, ws.Name, ws.Path)
	}
	if s.metrics != nil {
		s.metrics.InvalidateDirSizeCache()
		s.invalidateStorageOverviewCache()
	}

	writeJSON(w, http.StatusCreated, enrichWorkspace(r.Context(), ws))
}

func (s *Server) handleUpdateWorkspace(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	wid := strings.TrimSpace(r.PathValue("wid"))
	if wid == NoProjectWorkspaceID {
		writeError(w, http.StatusBadRequest, "cannot modify reserved scratch workspace")
		return
	}

	var req struct {
		Name            *string `json:"name"`
		Path            *string `json:"path"`
		CreateIfMissing *bool   `json:"create_if_missing"`
		MoveFiles       *bool   `json:"move_files"`
		DefaultEngine   *string `json:"default_engine"`
		DefaultModel    *string `json:"default_model"`
		ApprovalPolicy  *string `json:"approval_policy"`
		SandboxNetwork  *bool   `json:"sandbox_network"`
		Pinned          *bool   `json:"pinned"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}

	s.cfgMu.Lock()
	idx := -1
	var current config.WorkspaceConfig
	for i, ws := range s.cfg.Workspaces {
		if ws.ID == wid {
			idx = i
			current = ws
			break
		}
	}
	if idx < 0 {
		s.cfgMu.Unlock()
		writeError(w, http.StatusNotFound, "workspace not found")
		return
	}
	s.cfgMu.Unlock()

	newPath := current.Path
	pathChanged := false
	didMoveFiles := false
	moveSrcPath := ""
	if req.Path != nil {
		rawPath := expandUserPath(*req.Path)
		if rawPath == "" {
			writeError(w, http.StatusBadRequest, "path cannot be empty")
			return
		}
		if !filepath.IsAbs(rawPath) {
			writeError(w, http.StatusBadRequest, "workspace path must be an absolute path")
			return
		}
		absPath, err := cleanWorkspacePath(rawPath)
		if err != nil {
			writeError(w, http.StatusBadRequest, err.Error())
			return
		}
		if isForbiddenWorkspaceDir(absPath, s.paths) {
			writeError(w, http.StatusBadRequest, "workspace path is protected or forbidden")
			return
		}
		if absPath != current.Path {
			s.cfgMu.Lock()
			for _, other := range s.cfg.Workspaces {
				if other.ID == wid {
					continue
				}
				if pathsOverlap(other.Path, absPath) {
					s.cfgMu.Unlock()
					writeError(w, http.StatusConflict, fmt.Sprintf("workspace path %q is already registered", absPath))
					return
				}
			}
			s.cfgMu.Unlock()

			moveFiles := req.MoveFiles != nil && *req.MoveFiles && !cleanPathEquals(current.Path, absPath)
			createIfMissing := req.CreateIfMissing != nil && *req.CreateIfMissing
			if moveFiles {
				srcTrimmed := strings.TrimRight(expandUserPath(current.Path), `/\`)
				if srcTrimmed == "" {
					writeError(w, http.StatusBadRequest, "current workspace directory does not exist")
					return
				}
				srcInfo, lErr := os.Lstat(srcTrimmed)
				if lErr != nil {
					writeError(w, http.StatusBadRequest, fmt.Sprintf("current workspace directory unavailable: %v", lErr))
					return
				}
				if srcInfo.Mode()&os.ModeSymlink != 0 {
					writeError(w, http.StatusBadRequest, "cannot move symlinked workspace directory")
					return
				}
				if !srcInfo.IsDir() {
					writeError(w, http.StatusBadRequest, "current workspace path is not a directory")
					return
				}
				if !isSafeToDeleteWorkspaceDir(srcTrimmed, s.paths) {
					writeError(w, http.StatusBadRequest, "refusing to move unsafe or protected workspace path")
					return
				}
				if _, dstErr := os.Lstat(absPath); dstErr == nil {
					writeError(w, http.StatusConflict, "destination path already exists")
					return
				} else if !errors.Is(dstErr, os.ErrNotExist) {
					writeError(w, http.StatusBadRequest, fmt.Sprintf("check destination path: %v", dstErr))
					return
				}
				srcClean, _ := cleanWorkspacePath(srcTrimmed)
				srcCands := uniquePathsWithNearestParent(srcClean)
				dstCands := uniquePathsWithNearestParent(absPath)
				for _, sc := range srcCands {
					for _, dc := range dstCands {
						if isSameOrAncestor(sc, dc) {
							writeError(w, http.StatusBadRequest, "destination path cannot be inside current workspace directory")
							return
						}
					}
				}
				if err := os.MkdirAll(filepath.Dir(absPath), 0o755); err != nil {
					writeError(w, http.StatusBadRequest, fmt.Sprintf("create destination parent dir: %v", err))
					return
				}
				if err := os.Rename(srcTrimmed, absPath); err != nil {
					status := http.StatusInternalServerError
					if errors.Is(err, syscall.EXDEV) {
						status = http.StatusBadRequest
					}
					writeError(w, status, fmt.Sprintf("move workspace dir: %v", err))
					return
				}
				didMoveFiles = true
				moveSrcPath = srcTrimmed
			} else if createIfMissing {
				if err := os.MkdirAll(absPath, 0o755); err != nil {
					writeError(w, http.StatusBadRequest, fmt.Sprintf("create workspace dir: %v", err))
					return
				}
			} else {
				if fi, err := os.Stat(absPath); err != nil || !fi.IsDir() {
					writeError(w, http.StatusBadRequest, "workspace path must be an existing directory")
					return
				}
			}
			newPath = absPath
			pathChanged = true
		}
	}

	s.cfgMu.Lock()
	idx = -1
	for i, ws := range s.cfg.Workspaces {
		if ws.ID == wid {
			idx = i
			break
		}
	}
	if idx < 0 {
		s.cfgMu.Unlock()
		if didMoveFiles {
			_ = os.Rename(newPath, moveSrcPath)
		}
		writeError(w, http.StatusNotFound, "workspace not found")
		return
	}
	if pathChanged {
		for _, other := range s.cfg.Workspaces {
			if other.ID == wid {
				continue
			}
			if pathsOverlap(other.Path, newPath) {
				s.cfgMu.Unlock()
				if didMoveFiles {
					_ = os.Rename(newPath, moveSrcPath)
				}
				writeError(w, http.StatusConflict, fmt.Sprintf("workspace path %q is already registered", newPath))
				return
			}
		}
	}

	prev := s.cfg.Workspaces[idx]
	updated := prev
	if pathChanged {
		updated.Path = newPath
	}
	if req.Name != nil {
		if n := strings.TrimSpace(*req.Name); n != "" {
			updated.Name = n
		}
	}
	if req.DefaultEngine != nil {
		updated.DefaultEngine = strings.TrimSpace(*req.DefaultEngine)
	}
	if req.DefaultModel != nil {
		updated.DefaultModel = strings.TrimSpace(*req.DefaultModel)
	}
	if req.ApprovalPolicy != nil {
		updated.ApprovalPolicy = strings.TrimSpace(*req.ApprovalPolicy)
	}
	if req.SandboxNetwork != nil {
		updated.SandboxNetwork = *req.SandboxNetwork
	}
	if req.Pinned != nil {
		updated.Pinned = *req.Pinned
	}
	s.cfg.Workspaces[idx] = updated
	if s.cfgPath != "" {
		if err := config.Save(s.cfgPath, s.cfg); err != nil {
			s.cfg.Workspaces[idx] = prev
			s.cfgMu.Unlock()
			if didMoveFiles {
				_ = os.Rename(newPath, moveSrcPath)
			}
			writeError(w, http.StatusInternalServerError, fmt.Sprintf("save config: %v", err))
			return
		}
	}
	s.cfgMu.Unlock()

	if s.store != nil && (updated.Name != prev.Name || updated.Path != prev.Path) {
		if err := s.store.UpdateWorkspaceSessionsMatching(wid, prev.Path, updated.Name, updated.Path); err != nil {
			writeError(w, http.StatusInternalServerError, fmt.Sprintf("update workspace sessions: %v", err))
			return
		}
	}
	if s.metrics != nil {
		s.metrics.InvalidateDirSizeCache()
		s.invalidateStorageOverviewCache()
	}

	writeJSON(w, http.StatusOK, map[string]any{"workspace": enrichWorkspace(r.Context(), updated)})
}

func (s *Server) handleAdoptWorkspace(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	var req struct {
		WorkspaceKey    string `json:"workspace_key"`
		Name            string `json:"name"`
		Path            string `json:"path"`
		CreateIfMissing bool   `json:"create_if_missing"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	key := strings.TrimSpace(req.WorkspaceKey)
	if key == "" || key == NoProjectWorkspaceID {
		writeError(w, http.StatusBadRequest, "invalid workspace_key")
		return
	}

	rawPath := strings.TrimSpace(req.Path)
	allocated := false
	if rawPath != "" {
		rawPath = expandUserPath(rawPath)
		if !filepath.IsAbs(rawPath) {
			writeError(w, http.StatusBadRequest, "workspace path must be an absolute path")
			return
		}
	} else {
		expKey := expandUserPath(key)
		if filepath.IsAbs(expKey) {
			rawPath = expKey
		} else {
			seed := strings.TrimSpace(req.Name)
			if seed == "" {
				seed = key
			}
			alloc, err := s.allocateManagedWorkspacePath(s.managedWorkspacesDir(), seed)
			if err != nil {
				writeError(w, http.StatusInternalServerError, fmt.Sprintf("allocate workspace dir: %v", err))
				return
			}
			rawPath = alloc
			allocated = true
		}
	}

	absPath, err := cleanWorkspacePath(rawPath)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	if isForbiddenWorkspaceDir(absPath, s.paths) {
		writeError(w, http.StatusBadRequest, "workspace path is protected or forbidden")
		return
	}

	adoptInto := func(target config.WorkspaceConfig) (int, error) {
		if s.store == nil {
			return 0, nil
		}
		migrated, mErr := s.store.AdoptWorkspaceSessions(key, target.ID, target.Name, target.Path)
		if mErr != nil {
			return 0, mErr
		}
		if expKey := expandUserPath(key); filepath.IsAbs(expKey) {
			if cleanKey, cErr := cleanWorkspacePath(expKey); cErr == nil && cleanKey != "" && cleanKey != key && cleanKey == absPath {
				extra, eErr := s.store.AdoptWorkspaceSessions(cleanKey, target.ID, target.Name, target.Path)
				if eErr != nil {
					return migrated, eErr
				}
				migrated += extra
			}
		}
		return migrated, nil
	}

	s.cfgMu.Lock()
	for _, existing := range s.cfg.Workspaces {
		if pathsOverlap(existing.Path, absPath) {
			s.cfgMu.Unlock()
			migrated, mErr := adoptInto(existing)
			if mErr != nil {
				writeError(w, http.StatusInternalServerError, fmt.Sprintf("adopt sessions: %v", mErr))
				return
			}
			if s.metrics != nil {
				s.metrics.InvalidateDirSizeCache()
				s.invalidateStorageOverviewCache()
			}
			writeJSON(w, http.StatusOK, map[string]any{
				"workspace":         enrichWorkspace(r.Context(), existing),
				"migrated_sessions": migrated,
			})
			return
		}
	}
	s.cfgMu.Unlock()

	fi, statErr := os.Stat(absPath)
	if statErr != nil {
		if req.CreateIfMissing || allocated {
			if err := os.MkdirAll(absPath, 0o755); err != nil {
				writeError(w, http.StatusBadRequest, fmt.Sprintf("create workspace dir: %v", err))
				return
			}
		} else {
			writeError(w, http.StatusBadRequest, "workspace path must be an existing directory")
			return
		}
	} else if !fi.IsDir() {
		writeError(w, http.StatusBadRequest, "workspace path must be an existing directory")
		return
	}

	wsName := strings.TrimSpace(req.Name)
	if wsName == "" {
		wsName = filepath.Base(absPath)
	}
	ws := config.WorkspaceConfig{
		ID:   "ws_" + uuid.NewString()[:8],
		Name: wsName,
		Path: absPath,
	}

	s.cfgMu.Lock()
	for _, existing := range s.cfg.Workspaces {
		if pathsOverlap(existing.Path, ws.Path) {
			s.cfgMu.Unlock()
			migrated, mErr := adoptInto(existing)
			if mErr != nil {
				writeError(w, http.StatusInternalServerError, fmt.Sprintf("adopt sessions: %v", mErr))
				return
			}
			if s.metrics != nil {
				s.metrics.InvalidateDirSizeCache()
				s.invalidateStorageOverviewCache()
			}
			writeJSON(w, http.StatusOK, map[string]any{
				"workspace":         enrichWorkspace(r.Context(), existing),
				"migrated_sessions": migrated,
			})
			return
		}
	}
	prevLen := len(s.cfg.Workspaces)
	s.cfg.Workspaces = append(s.cfg.Workspaces, ws)
	if s.cfgPath != "" {
		if err := config.Save(s.cfgPath, s.cfg); err != nil {
			s.cfg.Workspaces = s.cfg.Workspaces[:prevLen]
			s.cfgMu.Unlock()
			writeError(w, http.StatusInternalServerError, fmt.Sprintf("save config: %v", err))
			return
		}
	}
	s.cfgMu.Unlock()

	migrated, mErr := adoptInto(ws)
	if mErr != nil {
		writeError(w, http.StatusInternalServerError, fmt.Sprintf("adopt sessions: %v", mErr))
		return
	}
	if s.metrics != nil {
		s.metrics.InvalidateDirSizeCache()
		s.invalidateStorageOverviewCache()
	}
	writeJSON(w, http.StatusCreated, map[string]any{
		"workspace":         enrichWorkspace(r.Context(), ws),
		"migrated_sessions": migrated,
	})
}

type remoteDirEntry struct {
	Name      string `json:"name"`
	Path      string `json:"path"`
	IsGitRepo bool   `json:"is_git_repo"`
}

func (s *Server) handleListRemoteDirs(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	home, err := os.UserHomeDir()
	if err != nil || strings.TrimSpace(home) == "" {
		home = s.paths.HomeDir
	}
	home = strings.TrimSpace(home)
	if home != "" {
		if cleanedHome, cErr := cleanWorkspacePath(home); cErr == nil && cleanedHome != "" {
			home = cleanedHome
		}
	}

	raw := strings.TrimSpace(r.URL.Query().Get("path"))
	if raw == "" {
		raw = home
	} else {
		raw = expandUserPath(raw)
	}
	if raw == "" || !filepath.IsAbs(raw) {
		writeError(w, http.StatusBadRequest, "path must be an absolute directory path")
		return
	}
	abs, err := cleanWorkspacePath(raw)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	fi, err := os.Stat(abs)
	if err != nil {
		if os.IsNotExist(err) {
			writeError(w, http.StatusNotFound, "directory not found")
			return
		}
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	if !fi.IsDir() {
		writeError(w, http.StatusBadRequest, "path is not a directory")
		return
	}

	includeHidden := r.URL.Query().Get("include_hidden") == "1"
	dirEntries, err := os.ReadDir(abs)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	entries := make([]remoteDirEntry, 0, len(dirEntries))
	for _, d := range dirEntries {
		name := d.Name()
		if !includeHidden && strings.HasPrefix(name, ".") {
			continue
		}
		childPath := filepath.Join(abs, name)
		if !d.IsDir() {
			if d.Type()&os.ModeSymlink == 0 {
				continue
			}
			cfi, sErr := os.Stat(childPath)
			if sErr != nil || !cfi.IsDir() {
				continue
			}
		}
		_, gitErr := os.Stat(filepath.Join(childPath, ".git"))
		entries = append(entries, remoteDirEntry{
			Name:      name,
			Path:      childPath,
			IsGitRepo: gitErr == nil,
		})
	}
	sort.Slice(entries, func(i, j int) bool {
		li := strings.ToLower(entries[i].Name)
		lj := strings.ToLower(entries[j].Name)
		if li != lj {
			return li < lj
		}
		return entries[i].Name < entries[j].Name
	})
	if len(entries) > 200 {
		entries = entries[:200]
	}

	parent := filepath.Dir(abs)
	if parent == abs {
		parent = ""
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"current_path":   abs,
		"parent_path":    parent,
		"home_dir":       home,
		"workspaces_dir": s.managedWorkspacesDir(),
		"entries":        entries,
	})
}

func (s *Server) handleWorkspaceTree(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	rel := r.URL.Query().Get("path")
	depth, _ := strconv.Atoi(r.URL.Query().Get("depth"))
	entries, err := workspace.ListTree(ws.Path, rel, depth)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, workspace.ErrPathEscape) {
			status = http.StatusForbidden
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"entries": entries})
}

func (s *Server) handleWorkspaceFileRead(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	rel := r.URL.Query().Get("path")
	start, end := int64(0), int64(-1)
	if rng := strings.TrimSpace(r.Header.Get("Range")); strings.HasPrefix(rng, "bytes=") {
		spec := strings.TrimPrefix(rng, "bytes=")
		parts := strings.SplitN(spec, "-", 2)
		if v, err := strconv.ParseInt(parts[0], 10, 64); err == nil {
			start = v
		}
		if len(parts) == 2 && parts[1] != "" {
			if v, err := strconv.ParseInt(parts[1], 10, 64); err == nil {
				end = v
			}
		}
	}

	res, err := workspace.ReadFileRange(ws.Path, rel, start, end)
	if err != nil {
		status := http.StatusNotFound
		if errors.Is(err, workspace.ErrPathEscape) {
			status = http.StatusForbidden
		}
		writeError(w, status, err.Error())
		return
	}
	w.Header().Set("ETag", `"`+res.ETag+`"`)
	writeJSON(w, http.StatusOK, map[string]any{
		"path":      res.Path,
		"content":   string(res.Data),
		"size":      res.Size,
		"start":     res.Start,
		"end":       res.End,
		"etag":      res.ETag,
		"mime_type": res.MimeType,
		"is_binary": res.IsBinary,
		"truncated": res.Truncated,
	})
}

func (s *Server) handleWorkspaceFileDownload(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	wid := r.PathValue("wid")
	if wid == "." || (wid == "" && r.URL.Path == "/api/v1/workspaces/./download") {
		wid = NoProjectWorkspaceID
	}
	ws, err := s.resolveWorkspace(wid)
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	rel := r.URL.Query().Get("path")
	if strings.TrimSpace(rel) == "" {
		writeError(w, http.StatusBadRequest, "path is required")
		return
	}
	target, err := workspace.ResolveBeneath(ws.Path, rel)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, workspace.ErrPathEscape) {
			status = http.StatusForbidden
		}
		writeError(w, status, err.Error())
		return
	}
	displayName := filepath.Base(filepath.FromSlash(strings.ReplaceAll(rel, "\\", "/")))
	if displayName == "" || displayName == "." || displayName == string(filepath.Separator) {
		writeError(w, http.StatusBadRequest, "path is a directory")
		return
	}
	serveDownloadFile(w, r, target, displayName)
}

func serveDownloadFile(w http.ResponseWriter, r *http.Request, targetPath, displayName string) {
	fi, err := os.Lstat(targetPath)
	if err != nil {
		status := http.StatusInternalServerError
		if errors.Is(err, os.ErrNotExist) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	if fi.Mode()&os.ModeSymlink != 0 {
		writeError(w, http.StatusForbidden, "symlink download forbidden")
		return
	}
	if fi.IsDir() {
		writeError(w, http.StatusBadRequest, "path is a directory")
		return
	}

	f, err := os.Open(targetPath)
	if err != nil {
		status := http.StatusInternalServerError
		if errors.Is(err, os.ErrNotExist) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	defer f.Close()

	stat, err := f.Stat()
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if stat.IsDir() {
		writeError(w, http.StatusBadRequest, "path is a directory")
		return
	}

	ct := mime.TypeByExtension(filepath.Ext(displayName))
	if ct == "" {
		var sniff [512]byte
		n, _ := io.ReadFull(f, sniff[:])
		if n > 0 {
			ct = http.DetectContentType(sniff[:n])
		}
		_, _ = f.Seek(0, io.SeekStart)
	}
	if ct == "" {
		ct = "application/octet-stream"
	}

	asciiName := sanitizeASCIIFilename(displayName)
	w.Header().Set("Content-Type", ct)
	w.Header().Set("Content-Disposition", fmt.Sprintf(`attachment; filename="%s"; filename*=UTF-8''%s`, asciiName, escapeRFC5987(displayName)))
	w.Header().Set("X-Content-Type-Options", "nosniff")
	http.ServeContent(w, r, displayName, stat.ModTime(), f)
}

func sanitizeASCIIFilename(name string) string {
	var b strings.Builder
	b.Grow(len(name))
	for i := 0; i < len(name); i++ {
		c := name[i]
		if c >= 0x20 && c <= 0x7e && c != '"' && c != '\\' && c != ';' && c != '/' {
			b.WriteByte(c)
		} else {
			b.WriteByte('_')
		}
	}
	out := strings.TrimSpace(b.String())
	if out == "" {
		return "download"
	}
	return out
}

func escapeRFC5987(s string) string {
	escaped := url.PathEscape(s)
	// url.PathEscape leaves a few RFC 5987 non-attr-char punctuation characters unescaped.
	var b strings.Builder
	b.Grow(len(escaped))
	for i := 0; i < len(escaped); i++ {
		c := escaped[i]
		switch c {
		case '\'', '(', ')', '*', ',', ';', '=', ':', '@':
			fmt.Fprintf(&b, "%%%02X", c)
		default:
			b.WriteByte(c)
		}
	}
	return b.String()
}

func (s *Server) handleWorkspaceFileWrite(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	rel := r.URL.Query().Get("path")
	ifMatch := r.Header.Get("If-Match")
	data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 16<<20))
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	etag, err := workspace.WriteFileOptimistic(ws.Path, rel, data, ifMatch)
	if err != nil {
		switch {
		case errors.Is(err, workspace.ErrConflict):
			writeError(w, http.StatusPreconditionFailed, err.Error())
		case errors.Is(err, workspace.ErrPathEscape), errors.Is(err, workspace.ErrProtectedPath):
			writeError(w, http.StatusForbidden, err.Error())
		default:
			writeError(w, http.StatusBadRequest, err.Error())
		}
		return
	}
	w.Header().Set("ETag", `"`+etag+`"`)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "path": rel, "etag": etag})
}

func (s *Server) handleWorkspaceUpload(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	rel := r.URL.Query().Get("path")
	uploadID := r.Header.Get("X-Upload-Id")
	if uploadID == "" {
		uploadID = r.URL.Query().Get("upload_id")
	}
	offset, _ := strconv.ParseInt(r.Header.Get("X-Chunk-Offset"), 10, 64)
	final := r.Header.Get("X-Finalize") == "1" || r.URL.Query().Get("final") == "1"
	expectedSHA := r.Header.Get("X-Expected-SHA256")

	chunk, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 32<<20))
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	stagingDir := filepath.Join(s.paths.StagingDir, "uploads")
	res, err := workspace.UploadChunk(ws.Path, stagingDir, rel, uploadID, offset, chunk, final, expectedSHA)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, workspace.ErrPathEscape) || errors.Is(err, workspace.ErrProtectedPath) {
			status = http.StatusForbidden
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) resolveGitRoot(r *http.Request) (string, error) {
	wid := r.PathValue("wid")
	ws, err := s.resolveWorkspace(wid)
	if err != nil {
		return "", err
	}
	if r != nil && s.store != nil {
		if sid := strings.TrimSpace(r.URL.Query().Get("session_id")); sid != "" {
			if sess, sErr := s.store.GetSession(sid); sErr == nil && sess != nil && strings.TrimSpace(sess.WorktreePath) != "" {
				return sess.WorktreePath, nil
			}
		}
	}
	return ws.Path, nil
}

func (s *Server) handleWorkspaceGitStatus(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	root, err := s.resolveGitRoot(r)
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	st, err := workspace.GitStatus(r.Context(), root)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, st)
}

func (s *Server) handleWorkspaceGitDiff(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	root, err := s.resolveGitRoot(r)
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	st, stErr := workspace.GitStatus(r.Context(), root)
	if stErr == nil && !st.IsGitRepo {
		writeJSON(w, http.StatusOK, map[string]any{
			"is_git_repo":     false,
			"files":           []workspace.DiffFile{},
			"raw_diff":        "",
			"files_changed":   0,
			"total_additions": 0,
			"total_deletions": 0,
		})
		return
	}
	diffRes, err := workspace.GitDiff(r.Context(), root, r.URL.Query().Get("path"))
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	var changed []string
	for _, f := range diffRes.Files {
		changed = append(changed, f.Path)
	}
	br := sandbox.AnalyzeBlastRadius(diffRes.RawDiff, changed, "unknown")
	writeJSON(w, http.StatusOK, map[string]any{
		"is_git_repo":     true,
		"files":           diffRes.Files,
		"raw_diff":        diffRes.RawDiff,
		"files_changed":   diffRes.FilesChanged,
		"total_additions": diffRes.TotalAdditions,
		"total_deletions": diffRes.TotalDeletions,
		"blast_radius":    br,
	})
}

func (s *Server) handleWorkspaceGitLog(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	root, err := s.resolveGitRoot(r)
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	commits, err := workspace.GitLog(r.Context(), root, limit)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"commits": commits})
}

func (s *Server) handleWorkspaceCheckpoint(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	root, err := s.resolveGitRoot(r)
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	var req struct {
		TurnID string `json:"turn_id"`
	}
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req)
	if req.TurnID == "" {
		req.TurnID = "cp_" + uuid.NewString()[:8]
	}
	cp, err := workspace.CreateShadowCheckpoint(r.Context(), root, req.TurnID)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusCreated, cp)
}

func (s *Server) handleWorkspaceRollback(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	root, err := s.resolveGitRoot(r)
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	var req struct {
		CheckpointID string `json:"checkpoint_id"`
		TurnID       string `json:"turn_id"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	id := req.TurnID
	if id == "" {
		id = req.CheckpointID
	}
	if err := workspace.RollbackShadowCheckpoint(r.Context(), root, id); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "turn_id": id})
}

func (s *Server) handleWorkspaceRevertHunk(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	root, err := s.resolveGitRoot(r)
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	var req struct {
		Path      string `json:"path"`
		HunkIndex int    `json:"hunk_index"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	if err := workspace.RevertHunk(r.Context(), root, req.Path, req.HunkIndex); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleListPreviews(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	wid := r.PathValue("wid")
	writeJSON(w, http.StatusOK, map[string]any{"previews": s.previews.List(wid)})
}

func (s *Server) handleRegisterPreview(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	wid := r.PathValue("wid")
	if _, err := s.resolveWorkspace(wid); err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	var req struct {
		Port          int    `json:"port"`
		FrameworkHint string `json:"framework_hint"`
		SessionID     string `json:"session_id"`
		TTLSeconds    int    `json:"ttl_seconds"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	ttl := time.Duration(req.TTLSeconds) * time.Second
	entry, err := s.previews.Register(wid, req.Port, req.FrameworkHint, ttl)
	if err != nil {
		writeError(w, http.StatusForbidden, err.Error())
		return
	}
	targetSession := req.SessionID
	if targetSession == "" {
		targetSession = protocol.NodeSessionID
	}
	_, _ = s.hub.Publish(targetSession, "", "", protocol.EventPreviewPortDetected, map[string]any{
		"preview_id":     entry.ID,
		"port":           entry.Port,
		"framework_hint": entry.FrameworkHint,
		"preview_url":    entry.PreviewPath,
	})
	writeJSON(w, http.StatusCreated, entry)
}

func (s *Server) handleDeletePreview(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	pid := r.PathValue("pid")
	if !s.previews.Unregister(pid) {
		writeError(w, http.StatusNotFound, "preview not found")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "preview_id": pid})
}

// --- Notifications ---

func (s *Server) handleGetNotifyConfig(w http.ResponseWriter, _ *http.Request, _ *auth.Device) {
	hooks := s.notifier.Webhooks()
	// Mask tokens in GET responses.
	masked := make([]config.WebhookConfig, len(hooks))
	for i, h := range hooks {
		if h.Token != "" {
			h.Token = "***"
		}
		masked[i] = h
	}
	writeJSON(w, http.StatusOK, map[string]any{"webhooks": masked})
}

func (s *Server) handlePutNotifyConfig(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	var req struct {
		Webhooks []config.WebhookConfig `json:"webhooks"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	s.notifier.SetWebhooks(req.Webhooks)
	s.cfg.Webhooks = req.Webhooks
	if s.cfgPath != "" {
		_ = config.Save(s.cfgPath, s.cfg)
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "count": len(req.Webhooks)})
}

func (s *Server) handleNotifyTest(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	var req struct {
		Webhook *config.WebhookConfig `json:"webhook"`
	}
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req)

	msg := notify.Notification{
		Event: "test",
		Title: fmt.Sprintf("[%s] MewHub Notification Test", s.cfg.NodeName),
		Body:  "Remote work mode notifications are configured and working.",
	}
	if req.Webhook != nil {
		res := s.notifier.SendOne(r.Context(), *req.Webhook, msg)
		writeJSON(w, http.StatusOK, map[string]any{"ok": res.OK, "result": res})
		return
	}
	results := s.notifier.SendAll(r.Context(), msg)
	allOK := len(results) > 0
	for _, res := range results {
		if !res.OK {
			allOK = false
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": allOK, "results": results})
}

// --- Admin, WorkPack Updates, Drain, Wipe, Kill Switch ---

func (s *Server) fallbackUpdatePolicy() updater.UpdatePolicy {
	s.cfgMu.Lock()
	defer s.cfgMu.Unlock()
	return updater.UpdatePolicy{
		AutoCheckEnabled:   s.cfg.AutoUpdateCheck,
		AutoApplyEnabled:   s.cfg.AutoUpdateApply,
		CheckIntervalHours: config.ClampUpdateIntervalHours(s.cfg.AutoUpdateIntervalHours),
		Channel:            s.cfg.UpdateChannel,
		MirrorPrefix:       s.cfg.MirrorPrefix,
	}
}

func (s *Server) handlePackStatus(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	if s.updater == nil {
		policy := s.fallbackUpdatePolicy()
		writeJSON(w, http.StatusOK, s.fallbackPackStatus(policy))
		return
	}
	if r.URL.Query().Get("check") == "1" {
		mirror := r.URL.Query().Get("mirror")
		if mirror == "" {
			s.cfgMu.Lock()
			mirror = s.cfg.MirrorPrefix
			s.cfgMu.Unlock()
		}
		_, _ = s.updater.CheckUpdateWithOptions(r.Context(), mirror, false)
	}
	writeJSON(w, http.StatusOK, s.updater.Status())
}

func (s *Server) handleGetUpdatePolicy(w http.ResponseWriter, _ *http.Request, _ *auth.Device) {
	if s.updater == nil {
		policy := s.fallbackUpdatePolicy()
		writeJSON(w, http.StatusOK, map[string]any{
			"policy":      policy,
			"pack_status": s.fallbackPackStatus(policy),
		})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"policy":      s.updater.Policy(),
		"pack_status": s.updater.Status(),
	})
}

func (s *Server) handlePutUpdatePolicy(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	var req struct {
		AutoCheckEnabled   *bool   `json:"auto_check_enabled"`
		AutoApplyEnabled   *bool   `json:"auto_apply_enabled"`
		CheckIntervalHours *int    `json:"check_interval_hours"`
		Channel            *string `json:"channel"`
		MirrorPrefix       *string `json:"mirror_prefix"`
	}
	if r.Body != nil {
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil && !errors.Is(err, io.EOF) {
			writeError(w, http.StatusBadRequest, "invalid json body")
			return
		}
	}

	if req.Channel != nil {
		ch := strings.ToLower(strings.TrimSpace(*req.Channel))
		if ch == "" {
			ch = config.DefaultUpdateChannel
		}
		if ch != "stable" && ch != "beta" {
			writeError(w, http.StatusBadRequest, "channel must be stable or beta")
			return
		}
		req.Channel = &ch
	}

	s.cfgMu.Lock()
	policy := updater.UpdatePolicy{
		AutoCheckEnabled:   s.cfg.AutoUpdateCheck,
		AutoApplyEnabled:   s.cfg.AutoUpdateApply,
		CheckIntervalHours: config.ClampUpdateIntervalHours(s.cfg.AutoUpdateIntervalHours),
		Channel:            s.cfg.UpdateChannel,
		MirrorPrefix:       s.cfg.MirrorPrefix,
	}
	if req.AutoCheckEnabled != nil {
		policy.AutoCheckEnabled = *req.AutoCheckEnabled
	}
	if req.AutoApplyEnabled != nil {
		policy.AutoApplyEnabled = *req.AutoApplyEnabled
	}
	if req.CheckIntervalHours != nil {
		policy.CheckIntervalHours = config.ClampUpdateIntervalHours(*req.CheckIntervalHours)
	}
	if req.Channel != nil {
		policy.Channel = *req.Channel
	}
	if req.MirrorPrefix != nil {
		policy.MirrorPrefix = strings.TrimSpace(*req.MirrorPrefix)
	}

	s.cfg.AutoUpdateCheck = policy.AutoCheckEnabled
	s.cfg.AutoUpdateApply = policy.AutoApplyEnabled
	s.cfg.AutoUpdateIntervalHours = policy.CheckIntervalHours
	s.cfg.UpdateChannel = policy.Channel
	s.cfg.MirrorPrefix = policy.MirrorPrefix
	if s.cfgPath != "" {
		if err := config.Save(s.cfgPath, s.cfg); err != nil {
			s.cfgMu.Unlock()
			writeError(w, http.StatusInternalServerError, fmt.Sprintf("save config: %v", err))
			return
		}
	}
	s.cfgMu.Unlock()

	var packStatus updater.PackStatus
	if s.updater != nil {
		policy = s.updater.SetPolicy(policy)
		packStatus = s.updater.Status()
	} else {
		packStatus = s.fallbackPackStatus(policy)
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":          true,
		"policy":      policy,
		"pack_status": packStatus,
	})
}

func (s *Server) handleAdminUpgradeCheck(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	if s.updater == nil {
		writeError(w, http.StatusServiceUnavailable, "updater not initialized")
		return
	}
	var req struct {
		Force  bool   `json:"force"`
		Mirror string `json:"mirror"`
	}
	if r.Body != nil {
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil && !errors.Is(err, io.EOF) {
			writeError(w, http.StatusBadRequest, "invalid json body")
			return
		}
	}
	mirror := strings.TrimSpace(req.Mirror)
	if mirror == "" {
		s.cfgMu.Lock()
		mirror = s.cfg.MirrorPrefix
		s.cfgMu.Unlock()
	}

	_, err := s.updater.CheckUpdateWithOptions(r.Context(), mirror, req.Force)
	st := s.updater.Status()
	if err != nil {
		if errors.Is(err, updater.ErrRateLimited) ||
			st.LastCheckStatus == "rate_limited" ||
			st.LastCheckStatus == "cached" ||
			st.LastCheckStatus == "not_modified" {
			writeJSON(w, http.StatusOK, st)
			return
		}
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"error":       err.Error(),
			"pack_status": st,
		})
		return
	}
	writeJSON(w, http.StatusOK, st)
}

func (s *Server) handleAdminUpgrade(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	if s.updater == nil {
		writeError(w, http.StatusServiceUnavailable, "updater not initialized")
		return
	}
	if s.updater.IsUpgrading() {
		writeJSON(w, http.StatusConflict, map[string]any{
			"error":       updater.ErrUpgradeInProgress.Error(),
			"pack_status": s.updater.Status(),
		})
		return
	}
	var req struct {
		Channel       string `json:"channel"`
		Mirror        string `json:"mirror"`
		Force         bool   `json:"force"`
		TargetVersion string `json:"target_version"`
	}
	if r.Body != nil {
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil && !errors.Is(err, io.EOF) {
			writeError(w, http.StatusBadRequest, "invalid json body")
			return
		}
	}
	mirror := strings.TrimSpace(req.Mirror)
	if mirror == "" {
		s.cfgMu.Lock()
		mirror = s.cfg.MirrorPrefix
		s.cfgMu.Unlock()
	}

	applyCtx, applyCancel := context.WithTimeout(context.Background(), 10*time.Minute)
	defer applyCancel()

	var manifest *updater.PackManifest
	var err error
	targetVersion := strings.TrimSpace(req.TargetVersion)
	if targetVersion != "" {
		manifest, err = s.updater.CheckUpdateForVersion(applyCtx, targetVersion, mirror)
		if errors.Is(err, updater.ErrInvalidTargetVersion) {
			writeError(w, http.StatusBadRequest, err.Error())
			return
		}
	} else {
		manifest, err = s.updater.CheckUpdateWithOptions(applyCtx, mirror, true)
	}
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{
			"error":       err.Error(),
			"pack_status": s.updater.Status(),
		})
		return
	}
	if !req.Force && targetVersion == "" && manifest != nil {
		st := s.updater.Status()
		curVer := strings.TrimSpace(st.CurrentVersion)
		if curVer != "" && updater.CompareSemver(manifest.PackVersion, curVer) <= 0 {
			writeJSON(w, http.StatusOK, map[string]any{
				"ok":                 true,
				"already_up_to_date": true,
				"restarting":         false,
				"pack_status":        st,
			})
			return
		}
	}
	if err := s.updater.ApplyFromManifest(applyCtx, *manifest, "", mirror); err != nil {
		status := http.StatusInternalServerError
		if errors.Is(err, updater.ErrUpgradeInProgress) {
			status = http.StatusConflict
		}
		writeJSON(w, status, map[string]any{
			"error":       err.Error(),
			"pack_status": s.updater.Status(),
		})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":          true,
		"restarting":  true,
		"pack_status": s.updater.Status(),
	})
	if flusher, ok := w.(http.Flusher); ok {
		flusher.Flush()
	}
	s.updater.RequestRestart("admin_upgrade")
}

func (s *Server) handleAdminUpgradeUpload(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	if s.updater == nil {
		writeError(w, http.StatusServiceUnavailable, "updater not initialized")
		return
	}
	s.updater.HandleChunkUpload(w, r)
}

func (s *Server) handleAdminRollback(w http.ResponseWriter, _ *http.Request, _ *auth.Device) {
	if s.updater == nil {
		writeError(w, http.StatusServiceUnavailable, "updater not initialized")
		return
	}
	restored, err := s.updater.Rollback()
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	_, _ = s.hub.Publish(protocol.NodeSessionID, "", "", protocol.EventPackRolledBack, map[string]any{
		"restored_version": restored,
	})
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":               true,
		"restarting":       true,
		"restored_version": restored,
		"pack_status":      s.updater.Status(),
	})
	if flusher, ok := w.(http.Flusher); ok {
		flusher.Flush()
	}
	s.updater.RequestRestart("admin_rollback")
}

func (s *Server) handleAdminDrain(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ctx, cancel := context.WithTimeout(r.Context(), 60*time.Second)
	defer cancel()
	if err := s.Drain(ctx); err != nil {
		writeError(w, http.StatusGatewayTimeout, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "draining": true})
}

func (s *Server) handleAdminWipe(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	var req struct {
		Scope string `json:"scope"` // secrets_only | all_work_data
	}
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req)
	if req.Scope == "" {
		req.Scope = "secrets_only"
	}

	// Panic kill all running sessions & revoke all ephemeral tokens first.
	_ = s.killSwitch.Trigger(r.Context(), sandbox.KillPanic, "")

	var receipt vault.WipeReceipt
	if s.vault != nil {
		signer, err := s.cfg.Ed25519PrivateKey()
		if err != nil {
			writeError(w, http.StatusInternalServerError, err.Error())
			return
		}
		rec, err := s.vault.Wipe(signer)
		if err != nil {
			writeError(w, http.StatusInternalServerError, err.Error())
			return
		}
		receipt = rec
	}

	if req.Scope == "all_work_data" {
		if s.paths.RuntimesDir != "" {
			_ = os.RemoveAll(s.paths.RuntimesDir)
			_ = os.MkdirAll(s.paths.RuntimesDir, 0o755)
		}
		if s.paths.BlobsDir != "" {
			_ = os.RemoveAll(s.paths.BlobsDir)
			_ = os.MkdirAll(s.paths.BlobsDir, 0o755)
		}
	}
	s.syncGitRuntime()

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"scope":   req.Scope,
		"receipt": receipt,
	})
}

func (s *Server) handleAdminKillSwitch(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	var req struct {
		Level     string `json:"level"`
		SessionID string `json:"session_id"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	lvl := sandbox.KillLevel(strings.ToLower(strings.TrimSpace(req.Level)))
	if lvl == "" {
		lvl = sandbox.KillPanic
	}
	if err := s.killSwitch.Trigger(r.Context(), lvl, req.SessionID); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "level": lvl})
}

// --- Codex 0.180.0 Full Parity Handlers ---

const (
	maxSessionAttachmentBytes = 20 << 20 // 20 MiB decoded limit
	maxSessionShellOutput     = 256 * 1024
	defaultShellTimeoutMs     = 60000
	maxShellTimeoutMs         = 300000
)

func mergeUniqueStrings(groups ...[]string) []string {
	var out []string
	seen := make(map[string]struct{})
	for _, g := range groups {
		for _, raw := range g {
			s := strings.TrimSpace(raw)
			if s == "" {
				continue
			}
			if _, ok := seen[s]; ok {
				continue
			}
			seen[s] = struct{}{}
			out = append(out, s)
		}
	}
	return out
}

func sanitizeAttachmentFilename(raw string) string {
	base := filepath.Base(strings.ReplaceAll(strings.TrimSpace(raw), "\\", "/"))
	if base == "" || base == "." || base == ".." || base == "/" {
		return "attachment.bin"
	}
	var b strings.Builder
	for _, r := range base {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '.' || r == '_' || r == '-' {
			b.WriteRune(r)
		} else {
			b.WriteByte('_')
		}
	}
	clean := strings.TrimLeft(b.String(), ".-")
	if clean == "" {
		return "attachment.bin"
	}
	if len(clean) > 120 {
		ext := filepath.Ext(clean)
		if len(ext) > 16 {
			ext = ""
		}
		clean = clean[:120-len(ext)] + ext
	}
	return clean
}

func (s *Server) handleUploadSessionAttachment(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := strings.TrimSpace(r.PathValue("sid"))
	if sid == "" || filepath.Base(sid) != sid || strings.ContainsAny(sid, `/\`) {
		writeError(w, http.StatusBadRequest, "invalid session_id")
		return
	}
	if _, err := s.store.GetSession(sid); err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}

	var (
		rawName  string
		mimeType string
		data     []byte
	)
	ct := strings.ToLower(strings.TrimSpace(r.Header.Get("Content-Type")))
	if strings.Contains(ct, "application/json") {
		var req struct {
			Filename   string `json:"filename"`
			MimeType   string `json:"mime_type"`
			DataBase64 string `json:"data_base64"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 28<<20)).Decode(&req); err != nil {
			writeError(w, http.StatusBadRequest, "invalid json body")
			return
		}
		rawName = req.Filename
		mimeType = strings.TrimSpace(req.MimeType)
		b64 := strings.TrimSpace(req.DataBase64)
		if strings.HasPrefix(strings.ToLower(b64), "data:") {
			if meta, payload, ok := strings.Cut(b64, ","); ok {
				b64 = strings.TrimSpace(payload)
				if mimeType == "" {
					header := strings.TrimPrefix(meta, "data:")
					header = strings.TrimSuffix(header, ";base64")
					if header != "" {
						mimeType = header
					}
				}
			}
		}
		if b64 == "" {
			writeError(w, http.StatusBadRequest, "data_base64 is required")
			return
		}
		decoded, err := base64.StdEncoding.DecodeString(b64)
		if err != nil {
			decoded, err = base64.RawStdEncoding.DecodeString(b64)
		}
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid data_base64")
			return
		}
		if len(decoded) > maxSessionAttachmentBytes {
			writeError(w, http.StatusRequestEntityTooLarge, "attachment exceeds 20 MiB limit")
			return
		}
		data = decoded
	} else {
		rawName = r.URL.Query().Get("filename")
		if mediaType, _, err := mime.ParseMediaType(r.Header.Get("Content-Type")); err == nil && mediaType != "" {
			mimeType = mediaType
		}
		body, err := io.ReadAll(io.LimitReader(r.Body, maxSessionAttachmentBytes+1))
		if err != nil {
			writeError(w, http.StatusBadRequest, fmt.Sprintf("read attachment body: %v", err))
			return
		}
		if len(body) > maxSessionAttachmentBytes {
			writeError(w, http.StatusRequestEntityTooLarge, "attachment exceeds 20 MiB limit")
			return
		}
		data = body
	}

	safeName := sanitizeAttachmentFilename(rawName)
	if mimeType == "" {
		if ext := filepath.Ext(safeName); ext != "" {
			mimeType = mime.TypeByExtension(ext)
		}
	}
	if mimeType == "" {
		mimeType = "application/octet-stream"
	}

	dir := filepath.Join(s.paths.RuntimesDir, sid, "attachments")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		writeError(w, http.StatusInternalServerError, fmt.Sprintf("create attachments dir: %v", err))
		return
	}
	dstPath := filepath.Join(dir, uuid.NewString()+"_"+safeName)
	if err := os.WriteFile(dstPath, data, 0o600); err != nil {
		writeError(w, http.StatusInternalServerError, fmt.Sprintf("write attachment: %v", err))
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{
		"path":      dstPath,
		"filename":  safeName,
		"mime_type": mimeType,
		"size":      len(data),
	})
}

func (s *Server) handleRevertSession(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		BeforeTurnID string `json:"before_turn_id"`
		RevertFiles  bool   `json:"revert_files"`
	}
	if r.Body != nil {
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil && !errors.Is(err, io.EOF) {
			writeError(w, http.StatusBadRequest, "invalid json body")
			return
		}
	}
	res, err := s.revertSession(r.Context(), sid, req.BeforeTurnID, req.RevertFiles)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) revertSession(ctx context.Context, sessionID, beforeTurnID string, revertFiles bool) (map[string]any, error) {
	sess, err := s.store.GetSession(sessionID)
	if err != nil {
		return nil, err
	}
	beforeTurnID = strings.TrimSpace(beforeTurnID)

	meta := parseSessionMeta(sess.MetaJSON)
	engineTurnID := beforeTurnID
	checkpointID := ""

	if beforeTurnID != "" {
		if mappedCP := strings.TrimSpace(meta.TurnCheckpoints[beforeTurnID]); mappedCP != "" {
			// Caller passed an engine turn ID (or self-mapped checkpoint ID).
			checkpointID = mappedCP
		} else {
			// Reverse lookup: caller passed a synthetic shadow checkpoint ID (trn_*).
			for engID, cpID := range meta.TurnCheckpoints {
				if cpID == beforeTurnID {
					checkpointID = beforeTurnID
					if engID != beforeTurnID {
						engineTurnID = engID
					}
					break
				}
			}
		}
		if checkpointID == "" {
			checkpointID = beforeTurnID
		}
	}

	var workPath string
	if revertFiles {
		ws, err := s.resolveWorkspace(sess.WorkspaceID)
		if err != nil {
			return nil, err
		}
		workPath = ws.Path
		if sess.WorktreePath != "" {
			workPath = sess.WorktreePath
		}
		if checkpointID == "" {
			if evs, evErr := s.store.ListEventsByTypePrefixes(sessionID, []string{protocol.EventCheckpointCreated}); evErr == nil && len(evs) > 0 {
				last := evs[len(evs)-1]
				var cpPayload struct {
					CheckpointID string `json:"checkpoint_id"`
					TurnID       string `json:"turn_id"`
				}
				_ = json.Unmarshal(last.Payload, &cpPayload)
				checkpointID = firstNonEmpty(cpPayload.CheckpointID, cpPayload.TurnID, last.TurnID)
			}
		}
		cps, _ := workspace.ListShadowCheckpoints(ctx, workPath)
		if checkpointID == "" && len(cps) > 0 {
			checkpointID = cps[len(cps)-1].TurnID
		}
		if checkpointID == "" {
			return nil, errors.New("no shadow checkpoint available to revert files")
		}
		// Validate the target shadow checkpoint exists BEFORE mutating the live Codex thread.
		foundCP := false
		for _, cp := range cps {
			if cp.TurnID == checkpointID {
				foundCP = true
				break
			}
		}
		if !foundCP {
			return nil, fmt.Errorf("shadow checkpoint %s not found", checkpointID)
		}
		if engineTurnID == "" && checkpointID != "" {
			for engID, cpID := range meta.TurnCheckpoints {
				if cpID == checkpointID && engID != checkpointID {
					engineTurnID = engID
					break
				}
			}
		}
	}

	s.workMu.Lock()
	w := s.workers[sessionID]
	s.workMu.Unlock()

	nativeReverted := false
	if rw, ok := w.(engine.RevertibleWorker); ok {
		targetTurn := engineTurnID
		if targetTurn == "" {
			targetTurn = beforeTurnID
		}
		if err := rw.RevertThread(ctx, targetTurn); err != nil {
			return nil, err
		}
		nativeReverted = true
	}

	filesReverted := false
	if revertFiles {
		if err := workspace.RollbackShadowCheckpoint(ctx, workPath, checkpointID); err != nil {
			return nil, err
		}
		filesReverted = true
		s.refreshAndEmitWorkspaceDiff(sessionID, "")
	}

	if !nativeReverted && filesReverted {
		_, _ = s.hub.Publish(sessionID, checkpointID, "", protocol.EventSystemNotice, map[string]any{
			"severity":       "info",
			"code":           "thread_reverted",
			"before_turn_id": checkpointID,
			"message":        fmt.Sprintf("Restored workspace files to checkpoint %s (native conversation revert is unsupported on this engine).", checkpointID),
		})
	}
	res := map[string]any{
		"ok":              true,
		"session_id":      sessionID,
		"before_turn_id":  beforeTurnID,
		"engine_turn_id":  engineTurnID,
		"native_reverted": nativeReverted,
		"files_reverted":  filesReverted,
		"checkpoint_id":   checkpointID,
	}
	if !nativeReverted && !filesReverted {
		res["warning"] = "Native conversation revert is not supported on this engine. Pass revert_files: true to restore workspace files from a shadow checkpoint."
	} else if !nativeReverted && filesReverted {
		res["warning"] = "Workspace files were restored, but native conversation history was not reverted because this engine does not support thread revert."
	}
	return res, nil
}

func exitCodeFromShellErr(err error) (int, bool) {
	if err == nil {
		return 0, false
	}
	var ee *exec.ExitError
	if errors.As(err, &ee) {
		return ee.ExitCode(), true
	}
	const prefix = "exit status "
	msg := strings.TrimSpace(err.Error())
	if idx := strings.LastIndex(msg, prefix); idx >= 0 {
		numStr := strings.TrimSpace(msg[idx+len(prefix):])
		if fields := strings.Fields(numStr); len(fields) > 0 {
			if code, pErr := strconv.Atoi(fields[0]); pErr == nil {
				return code, true
			}
		}
	}
	return 0, false
}

func (s *Server) handleSessionShell(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	var req struct {
		Command   string `json:"command"`
		TimeoutMs int64  `json:"timeout_ms"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	res, err := s.runSessionShell(r.Context(), sid, req.Command, req.TimeoutMs)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) runSessionShell(ctx context.Context, sessionID, command string, timeoutMs int64) (map[string]any, error) {
	sess, err := s.store.GetSession(sessionID)
	if err != nil {
		return nil, err
	}
	command = strings.TrimSpace(command)
	if command == "" {
		return nil, errors.New("command is required")
	}

	s.workMu.Lock()
	w := s.workers[sessionID]
	turnID := s.activeTurns[sessionID]
	s.workMu.Unlock()

	if dsw, ok := w.(engine.DetailedShellWorker); ok {
		res, err := dsw.RunShellCommandDetailed(ctx, command, timeoutMs)
		if err == nil {
			status := "completed"
			if res.ExitCode != 0 {
				status = "failed"
			}
			return map[string]any{
				"ok":        res.ExitCode == 0,
				"mode":      "native",
				"command":   command,
				"status":    status,
				"exit_code": res.ExitCode,
				"stdout":    res.Stdout,
				"stderr":    res.Stderr,
				"output":    res.Output,
			}, nil
		}
		if !strings.Contains(err.Error(), "-32601") {
			if code, isExit := exitCodeFromShellErr(err); isExit {
				stderrStr := res.Stderr
				if stderrStr == "" {
					var ee *exec.ExitError
					if errors.As(err, &ee) && len(ee.Stderr) > 0 {
						stderrStr = string(ee.Stderr)
					}
				}
				outStr := res.Output
				if outStr == "" {
					if stderrStr != "" {
						outStr = stderrStr
					} else {
						outStr = err.Error()
					}
				}
				return map[string]any{
					"ok":        false,
					"mode":      "native",
					"command":   command,
					"status":    "failed",
					"exit_code": code,
					"stdout":    res.Stdout,
					"stderr":    stderrStr,
					"output":    outStr,
				}, nil
			}
			return nil, err
		}
	} else if sw, ok := w.(engine.ShellWorker); ok {
		err := sw.RunShellCommand(ctx, command, timeoutMs)
		if err == nil {
			return map[string]any{
				"ok":        true,
				"mode":      "native",
				"command":   command,
				"status":    "completed",
				"exit_code": 0,
			}, nil
		}
		if code, isExit := exitCodeFromShellErr(err); isExit {
			stderrStr := ""
			var ee *exec.ExitError
			if errors.As(err, &ee) && len(ee.Stderr) > 0 {
				stderrStr = string(ee.Stderr)
			}
			outStr := stderrStr
			if outStr == "" {
				outStr = err.Error()
			}
			return map[string]any{
				"ok":        false,
				"mode":      "native",
				"command":   command,
				"status":    "failed",
				"exit_code": code,
				"stderr":    stderrStr,
				"output":    outStr,
			}, nil
		}
		if !strings.Contains(err.Error(), "-32601") {
			return nil, err
		}
	}

	ws, err := s.resolveWorkspace(sess.WorkspaceID)
	if err != nil {
		return nil, err
	}
	workPath := ws.Path
	if sess.WorktreePath != "" {
		workPath = sess.WorktreePath
	}

	if timeoutMs <= 0 {
		timeoutMs = defaultShellTimeoutMs
	} else if timeoutMs > maxShellTimeoutMs {
		timeoutMs = maxShellTimeoutMs
	}
	runCtx, cancel := context.WithTimeout(ctx, time.Duration(timeoutMs)*time.Millisecond)
	defer cancel()

	var cmd *exec.Cmd
	if runtime.GOOS == "windows" {
		cmd = exec.CommandContext(runCtx, "cmd", "/C", command)
	} else {
		cmd = exec.CommandContext(runCtx, "sh", "-lc", command)
	}
	if workPath != "" {
		cmd.Dir = workPath
	}
	s.cfgMu.Lock()
	cfgSandboxNet := s.cfg.EffectiveSandboxNetwork()
	s.cfgMu.Unlock()
	// Sanitized environment without upstream API keys or session tokens.
	cmd.Env = engine.BuildSubprocessEnv(engine.LaunchConfig{
		WorkspacePath:  workPath,
		ApprovalPolicy: sess.ApprovalPolicy,
		SandboxNetwork: cfgSandboxNet,
		GitEnv:         s.currentGitSubprocessEnv(),
	})
	sandbox.ConfigureProcessGroup(cmd)

	var stdoutBuf, stderrBuf cappedBuffer
	stdoutBuf.limit = maxSessionShellOutput
	stderrBuf.limit = maxSessionShellOutput
	cmd.Stdout = &stdoutBuf
	cmd.Stderr = &stderrBuf

	itemID := "sh_" + uuid.NewString()
	_, _ = s.hub.Publish(sessionID, turnID, itemID, protocol.EventToolStarted, map[string]any{
		"call_id":      itemID,
		"kind":         "shell",
		"title":        command,
		"args_preview": command,
	})

	runErr := cmd.Run()
	if errors.Is(runCtx.Err(), context.DeadlineExceeded) && cmd.Process != nil {
		_ = sandbox.KillProcessGroup(cmd.Process.Pid, 500*time.Millisecond)
	}

	exitCode := 0
	status := "completed"
	if runErr != nil {
		status = "failed"
		var ee *exec.ExitError
		if errors.As(runErr, &ee) {
			exitCode = ee.ExitCode()
		} else {
			exitCode = 1
		}
	}

	stdoutStr := stdoutBuf.String()
	stderrStr := stderrBuf.String()
	if stdoutStr != "" {
		_, _ = s.hub.Publish(sessionID, turnID, itemID, protocol.EventTerminalChunk, map[string]any{
			"stream": "stdout",
			"data":   stdoutStr,
		})
	}
	if stderrStr != "" {
		_, _ = s.hub.Publish(sessionID, turnID, itemID, protocol.EventTerminalChunk, map[string]any{
			"stream": "stderr",
			"data":   stderrStr,
		})
	}

	var combined strings.Builder
	combined.WriteString(stdoutStr)
	if stderrStr != "" {
		if combined.Len() > 0 && !strings.HasSuffix(stdoutStr, "\n") {
			combined.WriteByte('\n')
		}
		combined.WriteString(stderrStr)
	}
	outText := combined.String()
	if len(outText) > maxSessionShellOutput {
		outText = outText[:maxSessionShellOutput]
	}

	_, _ = s.hub.Publish(sessionID, turnID, itemID, protocol.EventToolCompleted, map[string]any{
		"call_id":   itemID,
		"kind":      "shell",
		"status":    status,
		"exit_code": exitCode,
		"output":    outText,
	})

	return map[string]any{
		"ok":        exitCode == 0,
		"mode":      "workspace_shell",
		"command":   command,
		"status":    status,
		"exit_code": exitCode,
		"stdout":    stdoutStr,
		"stderr":    stderrStr,
		"output":    outText,
	}, nil
}

type cappedBuffer struct {
	buf   bytes.Buffer
	limit int
}

func (b *cappedBuffer) Write(p []byte) (int, error) {
	origLen := len(p)
	if b.limit <= 0 {
		return origLen, nil
	}
	rem := b.limit - b.buf.Len()
	if rem > 0 {
		if len(p) > rem {
			p = p[:rem]
		}
		_, _ = b.buf.Write(p)
	}
	return origLen, nil
}

func (b *cappedBuffer) String() string { return b.buf.String() }

var builtinMewHubWebTools = []string{"web_search", "web_fetch", "academic_search"}

func (s *Server) handleSessionMCPStatus(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	res, err := s.collectSessionMCPStatus(r.Context(), sid, false)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleSessionMCPReload(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	res, err := s.collectSessionMCPStatus(r.Context(), sid, true)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) collectSessionMCPStatus(ctx context.Context, sessionID string, reload bool) (map[string]any, error) {
	if _, err := s.store.GetSession(sessionID); err != nil {
		return nil, err
	}

	s.workMu.Lock()
	w := s.workers[sessionID]
	s.workMu.Unlock()

	var (
		live      []map[string]any
		liveErr   error
		reloaded  bool
		reloadErr error
	)
	if mw, ok := w.(engine.MCPInspectableWorker); ok {
		if reload {
			if err := mw.ReloadMCPServers(ctx); err != nil {
				reloadErr = err
			} else {
				reloaded = true
			}
		}
		live, liveErr = mw.ListMCPStatus(ctx)
	}

	liveByKey := make(map[string]map[string]any, len(live))
	matchedLive := make(map[int]bool, len(live))
	liveIdxByKey := make(map[string]int, len(live))
	for i, entry := range live {
		for _, k := range []string{
			strings.ToLower(strings.TrimSpace(strFromAny(entry["name"]))),
			strings.ToLower(strings.TrimSpace(strFromAny(entry["id"]))),
		} {
			if k != "" {
				liveByKey[k] = entry
				liveIdxByKey[k] = i
			}
		}
	}

	merged := make([]map[string]any, 0)
	sawWeb := false
	webExplicitlyDisabled := false
	if s.vault != nil {
		for _, m := range s.vault.ListMCPs() {
			if m.ID == "mewhub_web" {
				sawWeb = true
				if !m.Enabled {
					webExplicitlyDisabled = true
				}
			}
			status := "configured"
			if !m.Enabled {
				status = "disabled"
			}
			itemURL := m.URL
			if itemURL == "" && s.proxyAddr != "" && m.ID == "mewhub_web" {
				itemURL = fmt.Sprintf("http://%s/mcp/mewhub_web", s.proxyAddr)
			}
			var initTools []string = []string{}
			if m.ID == "mewhub_web" {
				initTools = append([]string(nil), builtinMewHubWebTools...)
			}
			item := map[string]any{
				"id":          m.ID,
				"name":        m.Name,
				"url":         itemURL,
				"enabled":     m.Enabled,
				"status":      status,
				"auth_status": "",
				"tools":       initTools,
				"tools_error": "",
			}
			var match map[string]any
			for _, candidate := range []string{
				strings.ToLower(engine.SanitizeTOMLKey(m.ID)),
				strings.ToLower(strings.TrimSpace(m.ID)),
				strings.ToLower(strings.TrimSpace(m.Name)),
			} {
				if candidate == "" {
					continue
				}
				if found, ok := liveByKey[candidate]; ok {
					match = found
					matchedLive[liveIdxByKey[candidate]] = true
					break
				}
			}
			if match != nil {
				mergeLiveMCPFields(item, match)
			}
			merged = append(merged, item)
		}
	}
	for i, entry := range live {
		if matchedLive[i] {
			continue
		}
		name := firstNonEmpty(strFromAny(entry["name"]), strFromAny(entry["id"]))
		id := firstNonEmpty(strFromAny(entry["id"]), name)
		isWeb := strings.EqualFold(id, "mewhub_web") || strings.EqualFold(name, "mewhub_web")
		if isWeb {
			sawWeb = true
		}
		itemURL := strFromAny(entry["url"])
		if itemURL == "" && isWeb && s.proxyAddr != "" {
			itemURL = fmt.Sprintf("http://%s/mcp/mewhub_web", s.proxyAddr)
		}
		item := map[string]any{
			"id":          id,
			"name":        name,
			"url":         itemURL,
			"enabled":     true,
			"status":      "connected",
			"auth_status": "",
			"tools":       []string{},
			"tools_error": "",
		}
		mergeLiveMCPFields(item, entry)
		if isWeb {
			if tools, _ := item["tools"].([]string); len(tools) == 0 {
				item["tools"] = append([]string(nil), builtinMewHubWebTools...)
			}
		}
		merged = append(merged, item)
	}
	if !sawWeb && !webExplicitlyDisabled && s.proxyAddr != "" {
		merged = append(merged, map[string]any{
			"id":          "mewhub_web",
			"name":        "MewHub Web & Research",
			"url":         fmt.Sprintf("http://%s/mcp/mewhub_web", s.proxyAddr),
			"enabled":     true,
			"status":      "configured",
			"auth_status": "",
			"tools":       append([]string(nil), builtinMewHubWebTools...),
			"tools_error": "",
		})
	}

	out := map[string]any{
		"servers": merged,
	}
	if reload {
		out["reloaded"] = reloaded
	}
	if reloadErr != nil {
		out["reload_error"] = reloadErr.Error()
	}
	if liveErr != nil {
		out["live_error"] = liveErr.Error()
	}
	return out, nil
}

func mergeLiveMCPFields(dst, live map[string]any) {
	if strFromAny(dst["url"]) == "" {
		if u := strFromAny(live["url"]); u != "" {
			dst["url"] = u
		}
	}
	if authSt := firstNonEmpty(strFromAny(live["authStatus"]), strFromAny(live["auth_status"])); authSt != "" {
		dst["auth_status"] = authSt
	}
	if st := strFromAny(live["status"]); st != "" {
		dst["status"] = st
	} else if strFromAny(live["toolsError"]) != "" || strFromAny(live["tools_error"]) != "" {
		dst["status"] = "error"
	} else {
		dst["status"] = "connected"
	}
	if te := firstNonEmpty(strFromAny(live["toolsError"]), strFromAny(live["tools_error"]), strFromAny(live["error"])); te != "" {
		dst["tools_error"] = te
	}
	tools := extractMCPToolNames(live["tools"])
	if len(tools) > 0 || !strings.EqualFold(strFromAny(dst["id"]), "mewhub_web") {
		dst["tools"] = tools
	}
}

func extractMCPToolNames(v any) []string {
	var names []string
	switch t := v.(type) {
	case map[string]any:
		for k := range t {
			if k != "" {
				names = append(names, k)
			}
		}
		sort.Strings(names)
	case []any:
		for _, el := range t {
			switch item := el.(type) {
			case string:
				if item != "" {
					names = append(names, item)
				}
			case map[string]any:
				if n := firstNonEmpty(strFromAny(item["name"]), strFromAny(item["id"])); n != "" {
					names = append(names, n)
				}
			}
		}
	case []string:
		names = append(names, t...)
	}
	if names == nil {
		return []string{}
	}
	return names
}

func strFromAny(v any) string {
	s, _ := v.(string)
	return s
}

func (s *Server) handleListBackgroundTerminals(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	sess, err := s.store.GetSession(sid)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	s.workMu.Lock()
	worker := s.workers[sid]
	s.workMu.Unlock()

	bw, ok := worker.(engine.BackgroundTerminalWorker)
	if !ok {
		if sess.EngineID != engine.EngineCodexAppServer && sess.EngineID != engine.EngineCodexExec {
			writeError(w, http.StatusNotImplemented, fmt.Sprintf("background terminals (/ps) are not supported on %s sessions (supported on Codex CLI only)", sess.EngineID))
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"terminals": []map[string]any{}})
		return
	}
	list, err := bw.ListBackgroundTerminals(r.Context())
	if err != nil {
		writeError(w, http.StatusBadGateway, err.Error())
		return
	}
	if list == nil {
		list = []map[string]any{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"terminals": list})
}

func (s *Server) handleTerminateBackgroundTerminal(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	pid := strings.TrimSpace(r.PathValue("pid"))
	if pid == "" {
		writeError(w, http.StatusBadRequest, "process_id is required")
		return
	}
	sess, err := s.store.GetSession(sid)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	s.workMu.Lock()
	worker := s.workers[sid]
	s.workMu.Unlock()

	bw, ok := worker.(engine.BackgroundTerminalWorker)
	if !ok {
		if sess.EngineID != engine.EngineCodexAppServer && sess.EngineID != engine.EngineCodexExec {
			writeError(w, http.StatusNotImplemented, fmt.Sprintf("background terminals (/ps) are not supported on %s sessions (supported on Codex CLI only)", sess.EngineID))
			return
		}
		writeError(w, http.StatusNotFound, "no active worker supporting background terminals")
		return
	}
	if err := bw.TerminateBackgroundTerminal(r.Context(), pid); err != nil {
		writeError(w, http.StatusBadGateway, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "process_id": pid})
}

func (s *Server) handleCleanBackgroundTerminals(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	sid := r.PathValue("sid")
	sess, err := s.store.GetSession(sid)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, protocol.ErrSessionNotFound) {
			status = http.StatusNotFound
		}
		writeError(w, status, err.Error())
		return
	}
	s.workMu.Lock()
	worker := s.workers[sid]
	s.workMu.Unlock()

	if bw, ok := worker.(engine.BackgroundTerminalWorker); ok {
		if err := bw.CleanBackgroundTerminals(r.Context()); err != nil {
			writeError(w, http.StatusBadGateway, err.Error())
			return
		}
	} else if sess.EngineID != engine.EngineCodexAppServer && sess.EngineID != engine.EngineCodexExec {
		writeError(w, http.StatusNotImplemented, fmt.Sprintf("background terminals (/ps) are not supported on %s sessions (supported on Codex CLI only)", sess.EngineID))
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}
