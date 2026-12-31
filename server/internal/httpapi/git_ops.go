package httpapi

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/mizaawa/mewhub/server/internal/auth"
	"github.com/mizaawa/mewhub/server/internal/config"
	"github.com/mizaawa/mewhub/server/internal/protocol"
	"github.com/mizaawa/mewhub/server/internal/vault"
	"github.com/mizaawa/mewhub/server/internal/workspace"
)

func (s *Server) resolveGitAuth(ephemeralToken string) workspace.GitAuth {
	ga := workspace.GitAuth{
		UpstreamProxy: s.cfg.UpstreamProxy,
	}
	if s.vault != nil {
		if entry, ok := s.vault.GetGitHubAuthConfig(); ok {
			ga.Token = strings.TrimSpace(entry.Token)
			ga.AuthorName = strings.TrimSpace(entry.AuthorName)
			ga.Username = firstNonEmpty(strings.TrimSpace(entry.VerifiedLogin), strings.TrimSpace(entry.Username))
			ga.Email = strings.TrimSpace(entry.Email)
			ga.GitHost = strings.TrimSpace(entry.GitHost)
			if entry.PreferHTTPS != nil {
				v := *entry.PreferHTTPS
				ga.PreferHTTPS = &v
			}
		}
	}
	if tok := strings.TrimSpace(ephemeralToken); tok != "" {
		ga.Token = tok
	}
	return ga
}

func (s *Server) scrubErrorText(msg string, extraSecret string) string {
	var secrets []string
	if s.vault != nil {
		secrets = append(secrets, s.vault.AllActiveSecrets()...)
	}
	if tok := strings.TrimSpace(extraSecret); tok != "" {
		secrets = append(secrets, tok)
	}
	if rawProxy := strings.TrimSpace(s.cfg.UpstreamProxy); rawProxy != "" {
		if u, err := url.Parse(rawProxy); err == nil && u.User != nil {
			if pw, ok := u.User.Password(); ok && len(pw) >= 4 {
				secrets = append(secrets, pw)
			}
			secrets = append(secrets, u.User.String())
		}
	}
	if len(secrets) == 0 {
		return msg
	}
	return string(vault.NewScrubber(secrets).ScrubBytes([]byte(msg)))
}

func expandUserPath(p string) string {
	p = strings.TrimSpace(p)
	if p == "~" || strings.HasPrefix(p, "~/") {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			if p == "~" {
				return home
			}
			return filepath.Join(home, p[2:])
		}
	}
	return p
}

func (s *Server) handleDeleteWorkspace(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	wid := r.PathValue("wid")
	if wid == NoProjectWorkspaceID {
		writeError(w, http.StatusBadRequest, "cannot delete reserved scratch workspace")
		return
	}
	deleteFiles := r.URL.Query().Get("delete_files") == "1"
	deleteSessions := r.URL.Query().Get("delete_sessions") == "1"

	s.cfgMu.Lock()
	idx := -1
	var targetPath string
	for i, ws := range s.cfg.Workspaces {
		if ws.ID == wid {
			idx = i
			targetPath = ws.Path
			break
		}
	}
	if idx < 0 {
		s.cfgMu.Unlock()
		writeError(w, http.StatusNotFound, "workspace not found")
		return
	}
	if deleteFiles && !isSafeToDeleteWorkspaceDir(targetPath, s.paths) {
		s.cfgMu.Unlock()
		writeError(w, http.StatusBadRequest, "refusing to delete unsafe or protected workspace path")
		return
	}
	s.cfg.Workspaces = append(s.cfg.Workspaces[:idx], s.cfg.Workspaces[idx+1:]...)
	if s.cfgPath != "" {
		_ = config.Save(s.cfgPath, s.cfg)
	}
	s.cfgMu.Unlock()

	deletedSessions := 0
	var freedEvents int64
	if deleteSessions && s.store != nil {
		sids, err := s.store.ListSessionIDsByWorkspace(wid, targetPath)
		if err != nil {
			writeError(w, http.StatusInternalServerError, fmt.Sprintf("failed to list workspace sessions: %v", err))
			return
		}
		if len(sids) > 0 {
			for _, sid := range sids {
				s.stopSessionWorkerQuiet(sid)
			}
			deleted, freed, delErr := s.store.HardDeleteSessions(sids)
			if delErr != nil {
				writeError(w, http.StatusInternalServerError, fmt.Sprintf("failed to delete workspace sessions: %v", delErr))
				return
			}
			deletedSessions = deleted
			freedEvents = freed
			for _, sid := range sids {
				if s.hub != nil {
					_, _ = s.hub.Publish(protocol.NodeSessionID, "", "", protocol.EventSessionArchived, map[string]any{
						"session_id":   sid,
						"hard_deleted": true,
					})
				}
			}
		}
	}

	filesDeleted := false
	if deleteFiles {
		lstatPath := strings.TrimRight(targetPath, `/\`)
		if lstatPath == "" {
			lstatPath = targetPath
		}
		if fi, err := os.Lstat(lstatPath); err == nil && fi.Mode()&os.ModeSymlink == 0 && fi.IsDir() {
			if rmErr := os.RemoveAll(lstatPath); rmErr != nil {
				writeError(w, http.StatusInternalServerError, fmt.Sprintf("failed to delete workspace directory: %v", rmErr))
				return
			}
			filesDeleted = true
		}
	}

	if (filesDeleted || deletedSessions > 0) && s.metrics != nil {
		s.metrics.InvalidateDirSizeCache()
	}
	if filesDeleted || deletedSessions > 0 {
		s.invalidateStorageOverviewCache()
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"deleted":          true,
		"workspace_id":     wid,
		"files_deleted":    filesDeleted,
		"deleted_sessions": deletedSessions,
		"freed_events":     freedEvents,
	})
}

func (s *Server) handleWorkspaceGitInit(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	if err := workspace.GitInit(r.Context(), ws.Path); err != nil {
		writeError(w, http.StatusBadRequest, s.scrubErrorText(err.Error(), ""))
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":        true,
		"workspace": enrichWorkspace(r.Context(), ws),
	})
}

func (s *Server) handleWorkspaceGitStage(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	var req struct {
		Paths []string `json:"paths"`
		All   bool     `json:"all"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	if err := workspace.GitStage(r.Context(), ws.Path, req.Paths, req.All); err != nil {
		writeError(w, http.StatusBadRequest, s.scrubErrorText(err.Error(), ""))
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleWorkspaceGitCommit(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	var req struct {
		Message string `json:"message"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	ga := s.resolveGitAuth("")
	res, err := workspace.GitCommit(r.Context(), ws.Path, req.Message, firstNonEmpty(ga.AuthorName, ga.Username), ga.Email)
	if err != nil {
		writeError(w, http.StatusBadRequest, s.scrubErrorText(err.Error(), ""))
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleWorkspaceGitPush(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	var req struct {
		Remote      string `json:"remote"`
		Branch      string `json:"branch"`
		SetUpstream bool   `json:"set_upstream"`
		GitHubToken string `json:"github_token"`
	}
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req)
	ga := s.resolveGitAuth(req.GitHubToken)
	if err := workspace.GitPush(r.Context(), ws.Path, req.Remote, req.Branch, req.SetUpstream, ga); err != nil {
		writeError(w, http.StatusBadGateway, s.scrubErrorText(err.Error(), req.GitHubToken))
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "pushed": true})
}

func (s *Server) handleWorkspaceGitPull(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	var req struct {
		Remote      string `json:"remote"`
		Branch      string `json:"branch"`
		GitHubToken string `json:"github_token"`
	}
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req)
	ga := s.resolveGitAuth(req.GitHubToken)
	out, err := workspace.GitPull(r.Context(), ws.Path, req.Remote, req.Branch, ga)
	if err != nil {
		writeError(w, http.StatusBadGateway, s.scrubErrorText(err.Error(), req.GitHubToken))
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "output": strings.TrimSpace(out)})
}

func (s *Server) handleWorkspaceGitBranches(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	st, err := workspace.GitStatus(r.Context(), ws.Path)
	if err != nil {
		writeError(w, http.StatusBadRequest, s.scrubErrorText(err.Error(), ""))
		return
	}
	if !st.IsGitRepo {
		writeJSON(w, http.StatusOK, map[string]any{
			"is_git_repo": false,
			"branches":    []workspace.GitBranchInfo{},
		})
		return
	}
	branches, err := workspace.GitBranches(r.Context(), ws.Path)
	if err != nil {
		if st.HeadSHA == "" {
			writeJSON(w, http.StatusOK, map[string]any{
				"is_git_repo": true,
				"branches":    []workspace.GitBranchInfo{},
			})
			return
		}
		writeError(w, http.StatusBadRequest, s.scrubErrorText(err.Error(), ""))
		return
	}
	if branches == nil {
		branches = []workspace.GitBranchInfo{}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"is_git_repo": true,
		"branches":    branches,
	})
}

func (s *Server) handleWorkspaceGitCheckout(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	var req struct {
		Branch string `json:"branch"`
		Create bool   `json:"create"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	if err := workspace.GitCheckout(r.Context(), ws.Path, req.Branch, req.Create); err != nil {
		writeError(w, http.StatusBadRequest, s.scrubErrorText(err.Error(), ""))
		return
	}
	actualBranch := strings.TrimSpace(req.Branch)
	if st, stErr := workspace.GitStatus(r.Context(), ws.Path); stErr == nil && st != nil && strings.TrimSpace(st.Branch) != "" {
		actualBranch = strings.TrimSpace(st.Branch)
	}
	if s.store != nil {
		if updatedIDs, uErr := s.store.UpdateWorkspaceSessionsGitBranch(ws.ID, ws.Path, actualBranch); uErr == nil {
			for _, sid := range updatedIDs {
				s.publishSessionUpdated(sid)
			}
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":        true,
		"branch":    actualBranch,
		"workspace": enrichWorkspace(r.Context(), ws),
	})
}

func (s *Server) handleWorkspaceGitSync(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	var req struct {
		Message     string `json:"message"`
		Remote      string `json:"remote"`
		Branch      string `json:"branch"`
		GitHubToken string `json:"github_token"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	ga := s.resolveGitAuth(req.GitHubToken)

	st, err := workspace.GitStatus(r.Context(), ws.Path)
	if err != nil {
		writeError(w, http.StatusBadRequest, s.scrubErrorText(err.Error(), req.GitHubToken))
		return
	}
	if !st.IsGitRepo {
		writeError(w, http.StatusBadRequest, "workspace is not a git repository")
		return
	}

	var commitRes *workspace.GitCommitResult
	if !st.Clean {
		msg := strings.TrimSpace(req.Message)
		if msg == "" {
			msg = "chore: sync changes via MewHub"
		}
		if err := workspace.GitStage(r.Context(), ws.Path, nil, true); err != nil {
			writeError(w, http.StatusBadRequest, s.scrubErrorText(err.Error(), req.GitHubToken))
			return
		}
		commitRes, err = workspace.GitCommit(r.Context(), ws.Path, msg, firstNonEmpty(ga.AuthorName, ga.Username), ga.Email)
		if err != nil {
			writeError(w, http.StatusBadRequest, s.scrubErrorText(err.Error(), req.GitHubToken))
			return
		}
	}

	branch := strings.TrimSpace(req.Branch)
	if branch == "" {
		branch = st.Branch
		if commitRes != nil && commitRes.Branch != "" {
			branch = commitRes.Branch
		}
	}
	if err := workspace.GitPush(r.Context(), ws.Path, req.Remote, branch, true, ga); err != nil {
		writeError(w, http.StatusBadGateway, s.scrubErrorText(err.Error(), req.GitHubToken))
		return
	}
	if commitRes == nil {
		commitRes = &workspace.GitCommitResult{
			SHA:     st.HeadSHA,
			Message: "up to date (pushed)",
			Branch:  branch,
			Pushed:  true,
		}
	} else {
		commitRes.Pushed = true
	}
	writeJSON(w, http.StatusOK, commitRes)
}

func (s *Server) handleWorkspaceGitHubPR(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	ws, err := s.resolveWorkspace(r.PathValue("wid"))
	if err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	var req struct {
		Title       string `json:"title"`
		Body        string `json:"body"`
		Head        string `json:"head"`
		Base        string `json:"base"`
		Remote      string `json:"remote"`
		SkipPush    bool   `json:"skip_push"`
		GitHubToken string `json:"github_token"`
		APIBase     string `json:"api_base"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	title := strings.TrimSpace(req.Title)
	if title == "" {
		writeError(w, http.StatusBadRequest, "title is required")
		return
	}

	usingVaultToken := strings.TrimSpace(req.GitHubToken) == ""
	ga := s.resolveGitAuth(req.GitHubToken)
	if ga.Token == "" {
		writeError(w, http.StatusUnauthorized, "github token is required (configure in vault or pass github_token)")
		return
	}

	vaultAPIBase := "https://api.github.com"
	if s.vault != nil {
		if entry, ok := s.vault.GetGitHubAuth(); ok && strings.TrimSpace(entry.APIBase) != "" {
			vaultAPIBase = strings.TrimRight(strings.TrimSpace(entry.APIBase), "/")
		}
	}
	apiBase := vaultAPIBase
	if reqBase := strings.TrimRight(strings.TrimSpace(req.APIBase), "/"); reqBase != "" {
		if usingVaultToken {
			if !strings.EqualFold(reqBase, vaultAPIBase) {
				writeError(w, http.StatusForbidden, "cannot override api_base when using vaulted github token")
				return
			}
		} else {
			parsed, pErr := url.Parse(reqBase)
			if pErr != nil || (parsed.Scheme != "https" && parsed.Scheme != "http") || parsed.Host == "" {
				writeError(w, http.StatusBadRequest, "invalid api_base url")
				return
			}
			apiBase = reqBase
		}
	}

	st, err := workspace.GitStatus(r.Context(), ws.Path)
	if err != nil || !st.IsGitRepo {
		writeError(w, http.StatusBadRequest, "workspace is not a git repository")
		return
	}
	head := strings.TrimSpace(req.Head)
	if head == "" {
		head = st.Branch
	}
	base := strings.TrimSpace(req.Base)
	if base == "" {
		base = "main"
	}
	remote := strings.TrimSpace(req.Remote)
	if remote == "" {
		remote = "origin"
	}

	if !req.SkipPush && head != "" {
		if err := workspace.GitPush(r.Context(), ws.Path, remote, head, true, ga); err != nil {
			writeError(w, http.StatusBadGateway, s.scrubErrorText(err.Error(), ga.Token))
			return
		}
	}

	owner, repo, err := workspace.GitRemoteRepoSlug(r.Context(), ws.Path, remote)
	if err != nil {
		writeError(w, http.StatusBadRequest, s.scrubErrorText(err.Error(), ga.Token))
		return
	}

	client, err := newOutboundHTTPClient(s.cfg.UpstreamProxy)
	if err != nil {
		writeError(w, http.StatusBadRequest, s.scrubErrorText(err.Error(), ga.Token))
		return
	}

	payload, _ := json.Marshal(map[string]any{
		"title": title,
		"body":  req.Body,
		"head":  head,
		"base":  base,
	})
	endpoint := fmt.Sprintf("%s/repos/%s/%s/pulls", apiBase, url.PathEscape(owner), url.PathEscape(repo))
	httpReq, err := http.NewRequestWithContext(r.Context(), http.MethodPost, endpoint, bytes.NewReader(payload))
	if err != nil {
		writeError(w, http.StatusBadRequest, s.scrubErrorText(err.Error(), ga.Token))
		return
	}
	httpReq.Header.Set("Authorization", "Bearer "+ga.Token)
	httpReq.Header.Set("Accept", "application/vnd.github+json")
	httpReq.Header.Set("X-GitHub-Api-Version", "2022-11-28")
	httpReq.Header.Set("Content-Type", "application/json")
	httpReq.Header.Set("User-Agent", "mewhubd/"+s.packVersion)

	resp, err := client.Do(httpReq)
	if err != nil {
		writeError(w, http.StatusBadGateway, s.scrubErrorText(err.Error(), ga.Token))
		return
	}
	defer resp.Body.Close()

	respBody, _ := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		msg := s.scrubErrorText(strings.TrimSpace(string(respBody)), ga.Token)
		if msg == "" {
			msg = fmt.Sprintf("github api returned HTTP %d", resp.StatusCode)
		}
		writeError(w, resp.StatusCode, msg)
		return
	}

	var ghResp struct {
		Number  int    `json:"number"`
		Title   string `json:"title"`
		HTMLURL string `json:"html_url"`
		State   string `json:"state"`
	}
	if err := json.Unmarshal(respBody, &ghResp); err != nil {
		writeError(w, http.StatusBadGateway, "invalid github api response")
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{
		"number": ghResp.Number,
		"title":  ghResp.Title,
		"url":    ghResp.HTMLURL,
		"state":  ghResp.State,
		"head":   head,
		"base":   base,
	})
}

func newOutboundHTTPClient(proxyRaw string) (*http.Client, error) {
	tr := &http.Transport{
		Proxy: http.ProxyFromEnvironment,
	}
	raw := strings.TrimSpace(proxyRaw)
	if raw != "" {
		u, err := url.Parse(raw)
		if err != nil {
			return nil, fmt.Errorf("invalid upstream proxy url: %w", err)
		}
		switch strings.ToLower(u.Scheme) {
		case "http", "https", "socks5":
			tr.Proxy = http.ProxyURL(u)
		case "socks5h":
			// Go's internal SOCKS5 client sends FQDN directly when given a hostname, matching socks5h.
			cloned := *u
			cloned.Scheme = "socks5"
			tr.Proxy = http.ProxyURL(&cloned)
		default:
			return nil, errors.New("unsupported upstream proxy scheme")
		}
	}
	return &http.Client{
		Transport: tr,
		Timeout:   30 * time.Second,
	}, nil
}
