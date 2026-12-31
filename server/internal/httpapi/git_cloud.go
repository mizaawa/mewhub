package httpapi

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"time"

	"github.com/mizaawa/mewhub/server/internal/auth"
	"github.com/mizaawa/mewhub/server/internal/vault"
	"github.com/mizaawa/mewhub/server/internal/workspace"
)

const (
	defaultGitHubAPIBase    = "https://api.github.com"
	defaultGitHubHost       = "github.com"
	gitCheckHTTPTimeout     = 10 * time.Second
	gitRemoteCheckTimeout   = 12 * time.Second
	gitBinaryInstallTimeout = 120 * time.Second
	maxGitInstallOutputLen  = 16 * 1024
)

var gitVersionExtractRE = regexp.MustCompile(`(?i)\b(\d+\.\d+(?:\.\d+)*)`)

type nodeGitCheckItem struct {
	ID     string `json:"id"`
	Label  string `json:"label"`
	Status string `json:"status"` // ok | warning | error | skipped
	Detail string `json:"detail"`
	Hint   string `json:"hint,omitempty"`
}

type githubVerifyResult struct {
	Login          string
	ID             int64
	Name           string
	Email          string
	AvatarURL      string
	Scopes         []string
	ExpiresAt      string
	StatusCode     int
	RateLimited    bool
	AuthRejected   bool
	NetworkOrError string
}

func (s *Server) syncGitRuntime() {
	if s.gitRuntime == nil {
		return
	}
	var entry *vault.GitHubAuthEntry
	if s.vault != nil {
		if cfg, ok := s.vault.GetGitHubAuthConfig(); ok {
			cp := cfg
			entry = &cp
		}
	}
	_ = s.gitRuntime.Sync(entry, s.cfg.UpstreamProxy)
}

func (s *Server) currentGitSubprocessEnv() []string {
	var entry *vault.GitHubAuthEntry
	if s.vault != nil {
		if cfg, ok := s.vault.GetGitHubAuthConfig(); ok {
			cp := cfg
			entry = &cp
		}
	}
	if s.gitRuntime == nil {
		if entry == nil {
			return []string{"GIT_TERMINAL_PROMPT=0"}
		}
		return []string{"GIT_TERMINAL_PROMPT=0"}
	}
	return s.gitRuntime.SubprocessEnv(entry)
}

func (s *Server) buildNodeGitConfigPayload(ctx context.Context) map[string]any {
	var entry vault.GitHubAuthEntry
	if s.vault != nil {
		if cfg, ok := s.vault.GetGitHubAuthConfig(); ok {
			entry = cfg
		}
	}
	tok := strings.TrimSpace(entry.Token)
	hasToken := tok != ""
	tokenKind := strings.TrimSpace(entry.TokenKind)
	if hasToken && tokenKind == "" {
		tokenKind = vault.ClassifyGitHubTokenKind(tok)
	}
	scopes := entry.VerifiedScopes
	if scopes == nil {
		scopes = []string{}
	}
	apiBase := strings.TrimRight(strings.TrimSpace(entry.APIBase), "/")
	if apiBase == "" {
		apiBase = defaultGitHubAPIBase
	}
	gitHost := workspace.SanitizeGitHost(entry.GitHost)
	gitInstalled, gitVersion, gitPath := detectGitBinary(ctx)
	ghInstalled, ghVersion := detectGHBinary(ctx)
	isolationDir := ""
	if s.gitRuntime != nil {
		isolationDir = s.gitRuntime.Dir()
	}

	return map[string]any{
		"has_token":            hasToken,
		"masked_token":         vault.MaskGitHubToken(tok),
		"token_fingerprint":    vault.KeyFingerprint(tok),
		"token_kind":           tokenKind,
		"author_name":          strings.TrimSpace(entry.AuthorName),
		"email":                strings.TrimSpace(entry.Email),
		"username":             strings.TrimSpace(entry.Username),
		"git_host":             gitHost,
		"api_base":             apiBase,
		"prefer_https":         entry.EffectivePreferHTTPS(),
		"configure_gh_cli":     entry.EffectiveConfigureGHCLI(),
		"cloud_managed":        entry.CloudManaged,
		"verified_login":       strings.TrimSpace(entry.VerifiedLogin),
		"verified_name":        strings.TrimSpace(entry.VerifiedName),
		"verified_avatar_url":  strings.TrimSpace(entry.VerifiedAvatarURL),
		"verified_scopes":      scopes,
		"token_valid":          entry.TokenValid,
		"token_expires_at":     strings.TrimSpace(entry.TokenExpiresAt),
		"last_checked_at":      entry.LastCheckedAt,
		"last_check_error":     strings.TrimSpace(entry.LastCheckError),
		"updated_at":           entry.UpdatedAt,
		"updated_by_device":    strings.TrimSpace(entry.UpdatedByDevice),
		"git_installed":        gitInstalled,
		"git_version":          gitVersion,
		"git_path":             gitPath,
		"gh_installed":         ghInstalled,
		"gh_version":           ghVersion,
		"isolation_dir":        isolationDir,
		"can_auto_install_git": canAutoInstallGit(),
	}
}

func (s *Server) handleGetNodeGitConfig(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	writeJSON(w, http.StatusOK, s.buildNodeGitConfigPayload(r.Context()))
}

func (s *Server) handlePutNodeGitConfig(w http.ResponseWriter, r *http.Request, dev *auth.Device) {
	if s.vault == nil {
		writeError(w, http.StatusServiceUnavailable, "vault not initialized")
		return
	}
	var req struct {
		Token             string `json:"token"`
		KeepExistingToken bool   `json:"keep_existing_token"`
		AuthorName        string `json:"author_name"`
		Email             string `json:"email"`
		GitHost           string `json:"git_host"`
		APIBase           string `json:"api_base"`
		PreferHTTPS       *bool  `json:"prefer_https"`
		ConfigureGHCLI    *bool  `json:"configure_gh_cli"`
		Verify            *bool  `json:"verify"`
		AllowUnverified   bool   `json:"allow_unverified"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json body")
		return
	}

	verify := true
	if req.Verify != nil {
		verify = *req.Verify
	}

	existing, _ := s.vault.GetGitHubAuthConfig()
	existingAPIBase := strings.TrimRight(strings.TrimSpace(existing.APIBase), "/")
	if existingAPIBase == "" {
		existingAPIBase = defaultGitHubAPIBase
	}

	reqAPIBase := strings.TrimRight(strings.TrimSpace(req.APIBase), "/")
	if reqAPIBase != "" {
		if err := validateGitHubAPIBase(reqAPIBase); err != nil {
			writeError(w, http.StatusBadRequest, err.Error())
			return
		}
	}

	rawToken := strings.TrimSpace(req.Token)
	keepingExisting := false
	if rawToken == "" && req.KeepExistingToken && strings.TrimSpace(existing.Token) != "" {
		keepingExisting = true
		rawToken = strings.TrimSpace(existing.Token)
		if reqAPIBase != "" && !sameAPIOrigin(reqAPIBase, existingAPIBase) {
			writeError(w, http.StatusForbidden, "cannot override api_base when keeping an existing vaulted token from a different host")
			return
		}
	}

	apiBase := firstNonEmpty(reqAPIBase, existingAPIBase, defaultGitHubAPIBase)
	gitHost := workspace.SanitizeGitHost(firstNonEmpty(strings.TrimSpace(req.GitHost), strings.TrimSpace(existing.GitHost), defaultGitHubHost))

	preferHTTPS := boolPtr(true)
	if req.PreferHTTPS != nil {
		preferHTTPS = boolPtr(*req.PreferHTTPS)
	} else if existing.PreferHTTPS != nil {
		preferHTTPS = boolPtr(*existing.PreferHTTPS)
	}

	configureGH := boolPtr(true)
	if req.ConfigureGHCLI != nil {
		configureGH = boolPtr(*req.ConfigureGHCLI)
	} else if existing.ConfigureGHCLI != nil {
		configureGH = boolPtr(*existing.ConfigureGHCLI)
	}

	entry := vault.GitHubAuthEntry{
		Token:          rawToken,
		AuthorName:     strings.TrimSpace(req.AuthorName),
		Email:          strings.TrimSpace(req.Email),
		GitHost:        gitHost,
		APIBase:        apiBase,
		PreferHTTPS:    preferHTTPS,
		ConfigureGHCLI: configureGH,
	}
	if keepingExisting {
		entry.Username = strings.TrimSpace(existing.Username)
		entry.VerifiedLogin = strings.TrimSpace(existing.VerifiedLogin)
		entry.VerifiedName = strings.TrimSpace(existing.VerifiedName)
		entry.VerifiedAvatarURL = strings.TrimSpace(existing.VerifiedAvatarURL)
		if len(existing.VerifiedScopes) > 0 {
			entry.VerifiedScopes = append([]string(nil), existing.VerifiedScopes...)
		}
		entry.TokenKind = strings.TrimSpace(existing.TokenKind)
		if existing.TokenValid != nil {
			entry.TokenValid = boolPtr(*existing.TokenValid)
		}
		entry.TokenExpiresAt = strings.TrimSpace(existing.TokenExpiresAt)
		entry.LastCheckedAt = existing.LastCheckedAt
		entry.LastCheckError = strings.TrimSpace(existing.LastCheckError)
	}
	if rawToken != "" {
		entry.TokenKind = vault.ClassifyGitHubTokenKind(rawToken)
	}

	if rawToken != "" && verify {
		nowMs := time.Now().UnixMilli()
		vr := s.verifyGitHubToken(r.Context(), apiBase, rawToken)
		switch {
		case vr.StatusCode == http.StatusOK:
			entry.VerifiedLogin = vr.Login
			entry.VerifiedName = vr.Name
			entry.VerifiedAvatarURL = vr.AvatarURL
			entry.VerifiedScopes = vr.Scopes
			entry.TokenExpiresAt = vr.ExpiresAt
			entry.TokenValid = boolPtr(true)
			entry.LastCheckedAt = nowMs
			entry.LastCheckError = ""
			if entry.Username == "" {
				entry.Username = vr.Login
			}
			if entry.AuthorName == "" {
				entry.AuthorName = firstNonEmpty(vr.Name, vr.Login)
			}
			if entry.Email == "" {
				entry.Email = firstNonEmpty(vr.Email, githubNoReplyEmail(vr.ID, vr.Login))
			}
		case vr.AuthRejected:
			msg := "GitHub Token 无效或已过期 (HTTP 401 Bad credentials)"
			if !req.AllowUnverified {
				writeError(w, http.StatusBadRequest, msg)
				return
			}
			entry.TokenValid = boolPtr(false)
			entry.LastCheckedAt = nowMs
			entry.LastCheckError = msg
		default:
			errMsg := s.scrubErrorText(vr.NetworkOrError, rawToken)
			if errMsg == "" {
				errMsg = fmt.Sprintf("GitHub Token 校验失败 (HTTP %d)", vr.StatusCode)
			}
			if !req.AllowUnverified {
				status := http.StatusBadGateway
				if vr.StatusCode >= 400 && vr.StatusCode < 500 && !vr.RateLimited {
					status = http.StatusBadRequest
				}
				writeError(w, status, errMsg)
				return
			}
			if vr.StatusCode == http.StatusForbidden {
				entry.TokenValid = boolPtr(false)
			}
			entry.LastCheckedAt = nowMs
			entry.LastCheckError = errMsg
		}
	}

	writerID := ""
	if dev != nil {
		writerID = dev.DeviceID
	}
	if _, err := s.vault.SetCloudGitHubAuth(entry, writerID); err != nil {
		writeError(w, http.StatusInternalServerError, s.scrubErrorText(err.Error(), rawToken))
		return
	}
	s.syncGitRuntime()
	writeJSON(w, http.StatusOK, s.buildNodeGitConfigPayload(r.Context()))
}

func (s *Server) handleDeleteNodeGitConfig(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	if s.vault == nil {
		writeError(w, http.StatusServiceUnavailable, "vault not initialized")
		return
	}
	if _, err := s.vault.ClearCloudGitHubAuth(); err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.syncGitRuntime()
	writeJSON(w, http.StatusOK, s.buildNodeGitConfigPayload(r.Context()))
}

func (s *Server) handleCheckNodeGitConfig(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	var req struct {
		Token string `json:"token"`
	}
	if r.Body != nil {
		err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req)
		if err != nil && err != io.EOF {
			writeError(w, http.StatusBadRequest, "invalid json body")
			return
		}
	}

	var stored vault.GitHubAuthEntry
	var hasStored bool
	if s.vault != nil {
		stored, hasStored = s.vault.GetGitHubAuthConfig()
	}

	candidateToken := strings.TrimSpace(req.Token)
	usingStored := candidateToken == ""
	effectiveToken := candidateToken
	if usingStored {
		effectiveToken = strings.TrimSpace(stored.Token)
	}
	apiBase := strings.TrimRight(strings.TrimSpace(stored.APIBase), "/")
	if apiBase == "" {
		apiBase = defaultGitHubAPIBase
	}
	gitHost := workspace.SanitizeGitHost(stored.GitHost)
	effectiveUser := firstNonEmpty(strings.TrimSpace(stored.VerifiedLogin), strings.TrimSpace(stored.Username))

	checks := make([]nodeGitCheckItem, 0, 4)

	// 1. git_binary
	gitInstalled, gitVersion, gitPath := detectGitBinary(r.Context())
	if !gitInstalled {
		checks = append(checks, nodeGitCheckItem{
			ID:     "git_binary",
			Label:  "Git 运行环境",
			Status: "error",
			Detail: "未检测到可用的 git 命令",
			Hint:   "点击「在云电脑自动安装 Git」或在服务器手动安装 git",
		})
	} else if err := sanityCheckGitInit(r.Context()); err != nil {
		checks = append(checks, nodeGitCheckItem{
			ID:     "git_binary",
			Label:  "Git 运行环境",
			Status: "error",
			Detail: fmt.Sprintf("检测到 %s (%s)，但 git init 自检失败：%s", gitVersion, gitPath, s.scrubErrorText(err.Error(), effectiveToken)),
			Hint:   "请检查服务器 git 安装是否完整或文件系统权限是否正常",
		})
	} else {
		detail := fmt.Sprintf("Git %s (%s)", gitVersion, gitPath)
		if ghOK, ghVer := detectGHBinary(r.Context()); ghOK {
			detail += fmt.Sprintf(" · gh %s", ghVer)
		}
		checks = append(checks, nodeGitCheckItem{
			ID:     "git_binary",
			Label:  "Git 运行环境",
			Status: "ok",
			Detail: detail,
		})
	}

	// 2. git_identity
	effAuthor := strings.TrimSpace(stored.AuthorName)
	effEmail := strings.TrimSpace(stored.Email)
	if gitInstalled {
		if effAuthor == "" {
			effAuthor = readGlobalGitConfigValue(r.Context(), "user.name")
		}
		if effEmail == "" {
			effEmail = readGlobalGitConfigValue(r.Context(), "user.email")
		}
	}
	switch {
	case effAuthor != "" && effEmail != "":
		checks = append(checks, nodeGitCheckItem{
			ID:     "git_identity",
			Label:  "提交身份 (user.name / email)",
			Status: "ok",
			Detail: fmt.Sprintf("%s <%s>", effAuthor, effEmail),
		})
	case effAuthor == "" && effEmail == "":
		checks = append(checks, nodeGitCheckItem{
			ID:     "git_identity",
			Label:  "提交身份 (user.name / email)",
			Status: "warning",
			Detail: "未配置 Git 提交名称与邮箱",
			Hint:   "建议填写提交名称与邮箱（保存有效 Token 时也可自动从 GitHub 资料补全）",
		})
	default:
		missing := "user.email"
		if effAuthor == "" {
			missing = "user.name"
		}
		checks = append(checks, nodeGitCheckItem{
			ID:     "git_identity",
			Label:  "提交身份 (user.name / email)",
			Status: "warning",
			Detail: fmt.Sprintf("缺少 %s（当前：%s <%s>）", missing, effAuthor, effEmail),
			Hint:   "补全 user.name 与 user.email 以确保提交记录归属正确",
		})
	}

	// 3. github_token
	tokenVerified := false
	if effectiveToken == "" {
		checks = append(checks, nodeGitCheckItem{
			ID:     "github_token",
			Label:  "GitHub Token 校验",
			Status: "skipped",
			Detail: "未配置 GitHub Token",
			Hint:   "如需推送/拉取私有仓库或创建 PR，请配置 Personal Access Token",
		})
	} else {
		nowMs := time.Now().UnixMilli()
		vr := s.verifyGitHubToken(r.Context(), apiBase, effectiveToken)
		tokenKind := vault.ClassifyGitHubTokenKind(effectiveToken)
		switch {
		case vr.StatusCode == http.StatusOK:
			tokenVerified = true
			if vr.Login != "" {
				effectiveUser = vr.Login
			}
			var warnReasons []string
			var hints []string
			if tokenKind == "classic" && !hasRepoScope(vr.Scopes) {
				warnReasons = append(warnReasons, "Classic Token 缺少 repo 权限范围")
				hints = append(hints, "如需访问私有仓库或 push，请重新签发并勾选 repo 权限")
			}
			if expSoon, expLabel := tokenExpiresSoon(vr.ExpiresAt, 14*24*time.Hour); expSoon {
				warnReasons = append(warnReasons, fmt.Sprintf("Token 将于 %s 过期", expLabel))
				hints = append(hints, "建议尽快轮换新的 Token 以免任务中断")
			}
			detail := fmt.Sprintf("已验证账号 @%s", vr.Login)
			if len(vr.Scopes) > 0 {
				detail += fmt.Sprintf(" · scopes: %s", strings.Join(vr.Scopes, ", "))
			}
			if vr.ExpiresAt != "" && len(warnReasons) == 0 {
				detail += fmt.Sprintf(" · 过期时间: %s", vr.ExpiresAt)
			}
			if len(warnReasons) > 0 {
				checks = append(checks, nodeGitCheckItem{
					ID:     "github_token",
					Label:  "GitHub Token 校验",
					Status: "warning",
					Detail: detail + " · " + strings.Join(warnReasons, "；"),
					Hint:   strings.Join(hints, "；"),
				})
			} else {
				checks = append(checks, nodeGitCheckItem{
					ID:     "github_token",
					Label:  "GitHub Token 校验",
					Status: "ok",
					Detail: detail,
				})
			}
			if usingStored && hasStored && s.vault != nil {
				_ = s.vault.UpdateGitHubAuthVerification(func(e *vault.GitHubAuthEntry) {
					e.VerifiedLogin = vr.Login
					e.VerifiedName = vr.Name
					e.VerifiedAvatarURL = vr.AvatarURL
					e.VerifiedScopes = vr.Scopes
					e.TokenKind = tokenKind
					e.TokenValid = boolPtr(true)
					e.TokenExpiresAt = vr.ExpiresAt
					e.LastCheckedAt = nowMs
					e.LastCheckError = ""
					if e.Username == "" {
						e.Username = vr.Login
					}
				})
				s.syncGitRuntime()
			}
		default:
			errMsg := s.scrubErrorText(vr.NetworkOrError, effectiveToken)
			if vr.AuthRejected {
				errMsg = "GitHub Token 无效或已过期 (HTTP 401 Bad credentials)"
			} else if errMsg == "" {
				errMsg = fmt.Sprintf("GitHub API 校验失败 (HTTP %d)", vr.StatusCode)
			}
			hint := "请检查 Token 是否有效、未过期且具备访问权限"
			if vr.RateLimited {
				hint = "已触发 GitHub API 速率限制，请稍后重试"
			} else if vr.StatusCode == 0 {
				hint = "请检查云电脑出站网络或上游代理配置"
			}
			checks = append(checks, nodeGitCheckItem{
				ID:     "github_token",
				Label:  "GitHub Token 校验",
				Status: "error",
				Detail: errMsg,
				Hint:   hint,
			})
			if usingStored && hasStored && s.vault != nil {
				_ = s.vault.UpdateGitHubAuthVerification(func(e *vault.GitHubAuthEntry) {
					e.TokenKind = tokenKind
					if vr.AuthRejected || vr.StatusCode == http.StatusForbidden {
						e.TokenValid = boolPtr(false)
					}
					e.LastCheckedAt = nowMs
					e.LastCheckError = errMsg
				})
			}
		}
	}

	// 4. git_remote
	if !gitInstalled {
		checks = append(checks, nodeGitCheckItem{
			ID:     "git_remote",
			Label:  "远程 Git 连通性",
			Status: "skipped",
			Detail: "Git 未安装，已跳过远程连通性测试",
		})
	} else {
		checks = append(checks, s.runGitRemoteCheck(r.Context(), apiBase, gitHost, effectiveToken, effectiveUser, stored.PreferHTTPS, tokenVerified))
	}

	okCount, warnCount, errCount, skipCount := 0, 0, 0, 0
	for _, c := range checks {
		switch c.Status {
		case "ok":
			okCount++
		case "warning":
			warnCount++
		case "error":
			errCount++
		case "skipped":
			skipCount++
		}
	}
	overallOK := errCount == 0
	summary := fmt.Sprintf("检测完成：%d 项通过", okCount)
	if warnCount > 0 {
		summary += fmt.Sprintf("，%d 项警告", warnCount)
	}
	if errCount > 0 {
		summary += fmt.Sprintf("，%d 项错误", errCount)
	}
	if skipCount > 0 {
		summary += fmt.Sprintf("，%d 项跳过", skipCount)
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      overallOK,
		"summary": summary,
		"checks":  checks,
		"config":  s.buildNodeGitConfigPayload(r.Context()),
	})
}

func (s *Server) handleInstallNodeGit(w http.ResponseWriter, r *http.Request, _ *auth.Device) {
	if installed, ver, path := detectGitBinary(r.Context()); installed {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":                true,
			"already_installed": true,
			"git_version":       ver,
			"git_path":          path,
			"config":            s.buildNodeGitConfigPayload(r.Context()),
		})
		return
	}

	mgr, manualCmd, installArgs := detectGitInstallCommand()
	if mgr == "none" {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":                false,
			"already_installed": false,
			"git_version":       "",
			"git_path":          "",
			"output":            "No supported package manager detected on this host.",
			"manual_command":    manualCmd,
			"config":            s.buildNodeGitConfigPayload(r.Context()),
		})
		return
	}

	if !canInstallWithManager(mgr) {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":                false,
			"already_installed": false,
			"git_version":       "",
			"git_path":          "",
			"output":            "Current daemon user lacks root or passwordless sudo privileges for automatic installation.",
			"manual_command":    manualCmd,
			"config":            s.buildNodeGitConfigPayload(r.Context()),
		})
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), gitBinaryInstallTimeout)
	defer cancel()

	var combined bytes.Buffer
	if mgr == "apt" {
		cmdUpdate := wrapPrivCmd(ctx, mgr, []string{"env", "DEBIAN_FRONTEND=noninteractive", "apt-get", "-o", "DPkg::Lock::Timeout=60", "update", "-qq"})
		cmdUpdate.Stdout = &combined
		cmdUpdate.Stderr = &combined
		_ = cmdUpdate.Run()
	}
	cmd := wrapPrivCmd(ctx, mgr, installArgs)
	cmd.Stdout = &combined
	cmd.Stderr = &combined
	runErr := cmd.Run()

	outStr := truncateOutput(combined.String(), maxGitInstallOutputLen)
	if runErr != nil && outStr == "" {
		outStr = runErr.Error()
	}

	installed, ver, path := detectGitBinary(r.Context())
	s.syncGitRuntime()
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":                installed,
		"already_installed": false,
		"git_version":       ver,
		"git_path":          path,
		"output":            strings.TrimSpace(outStr),
		"manual_command":    manualCmd,
		"config":            s.buildNodeGitConfigPayload(r.Context()),
	})
}

func (s *Server) runGitRemoteCheck(ctx context.Context, apiBase, gitHost, token, username string, preferHTTPS *bool, tokenVerified bool) nodeGitCheckItem {
	targetURL := "https://github.com/octocat/Hello-World.git"
	if gitHost != "" && gitHost != defaultGitHubHost && !strings.EqualFold(apiBase, defaultGitHubAPIBase) {
		targetURL = fmt.Sprintf("https://%s/octocat/Hello-World.git", gitHost)
	}
	authedTarget := false
	if tokenVerified && token != "" {
		if repoURL, ok := s.lookupFirstUserRepoCloneURL(ctx, apiBase, token); ok {
			targetURL = repoURL
			authedTarget = true
		}
	}

	rctx, cancel := context.WithTimeout(ctx, gitRemoteCheckTimeout)
	defer cancel()

	// Test using an ephemeral isolated GitRuntimeManager so candidate tokens never touch
	// the live daemon's _git credentials or ~/.gitconfig.
	tmpDir, err := os.MkdirTemp("", "mewhub-git-check-*")
	if err != nil {
		return nodeGitCheckItem{
			ID:     "git_remote",
			Label:  "远程 Git 连通性",
			Status: "error",
			Detail: s.scrubErrorText(err.Error(), token),
		}
	}
	defer os.RemoveAll(tmpDir)

	mgr := workspace.NewGitRuntimeManager(tmpDir)
	checkEntry := &vault.GitHubAuthEntry{
		Token:       token,
		Username:    username,
		GitHost:     gitHost,
		PreferHTTPS: preferHTTPS,
	}
	if err := mgr.Sync(checkEntry, s.cfg.UpstreamProxy); err != nil {
		return nodeGitCheckItem{
			ID:     "git_remote",
			Label:  "远程 Git 连通性",
			Status: "error",
			Detail: s.scrubErrorText(err.Error(), token),
		}
	}

	cmd := exec.CommandContext(rctx, "git", "ls-remote", targetURL, "HEAD")
	cmd.Env = append(os.Environ(), mgr.SubprocessEnv(checkEntry)...)
	if p := strings.TrimSpace(s.cfg.UpstreamProxy); p != "" {
		cmd.Env = append(cmd.Env, "HTTPS_PROXY="+p, "HTTP_PROXY="+p, "ALL_PROXY="+p)
	}
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	runErr := cmd.Run()
	if runErr != nil {
		errText := strings.TrimSpace(stderr.String())
		if errText == "" {
			errText = runErr.Error()
		}
		errText = s.scrubErrorText(errText, token)
		hint := "请检查云电脑到 Git 远程主机的网络/代理连接及 Token 权限"
		if authedTarget {
			hint = "请确认 Token 拥有目标仓库的读取权限（Contents: Read 或 classic repo scope）"
		}
		return nodeGitCheckItem{
			ID:     "git_remote",
			Label:  "远程 Git 连通性",
			Status: "error",
			Detail: fmt.Sprintf("ls-remote %s 失败：%s", targetURL, errText),
			Hint:   hint,
		}
	}

	modeLabel := "匿名公共仓库连通正常"
	if authedTarget {
		modeLabel = "已验证仓库鉴权连通正常"
	}
	return nodeGitCheckItem{
		ID:     "git_remote",
		Label:  "远程 Git 连通性",
		Status: "ok",
		Detail: fmt.Sprintf("%s（%s）", modeLabel, targetURL),
	}
}

func (s *Server) lookupFirstUserRepoCloneURL(ctx context.Context, apiBase, token string) (string, bool) {
	client, err := newOutboundHTTPClient(s.cfg.UpstreamProxy)
	if err != nil {
		return "", false
	}
	client.Timeout = 5 * time.Second
	endpoint := strings.TrimRight(apiBase, "/") + "/user/repos?per_page=1&sort=updated"
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return "", false
	}
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("X-GitHub-Api-Version", "2022-11-28")
	req.Header.Set("User-Agent", "mewhubd/"+s.packVersion)

	resp, err := client.Do(req)
	if err != nil {
		return "", false
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", false
	}
	var repos []struct {
		CloneURL string `json:"clone_url"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 512*1024)).Decode(&repos); err != nil || len(repos) == 0 {
		return "", false
	}
	cloneURL := strings.TrimSpace(repos[0].CloneURL)
	if cloneURL == "" {
		return "", false
	}
	u, err := url.Parse(cloneURL)
	if err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Host == "" {
		return "", false
	}
	return cloneURL, true
}

func (s *Server) verifyGitHubToken(ctx context.Context, apiBase, token string) githubVerifyResult {
	client, err := newOutboundHTTPClient(s.cfg.UpstreamProxy)
	if err != nil {
		return githubVerifyResult{NetworkOrError: err.Error()}
	}
	client.Timeout = gitCheckHTTPTimeout

	endpoint := strings.TrimRight(apiBase, "/") + "/user"
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return githubVerifyResult{NetworkOrError: err.Error()}
	}
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("X-GitHub-Api-Version", "2022-11-28")
	req.Header.Set("User-Agent", "mewhubd/"+s.packVersion)

	resp, err := client.Do(req)
	if err != nil {
		return githubVerifyResult{NetworkOrError: fmt.Sprintf("连接 GitHub API 失败：%v", err)}
	}
	defer resp.Body.Close()

	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	res := githubVerifyResult{
		StatusCode: resp.StatusCode,
		ExpiresAt:  strings.TrimSpace(resp.Header.Get("GitHub-Authentication-Token-Expiration")),
	}
	if rawScopes := strings.TrimSpace(resp.Header.Get("X-OAuth-Scopes")); rawScopes != "" {
		for _, part := range strings.Split(rawScopes, ",") {
			if sc := strings.TrimSpace(part); sc != "" {
				res.Scopes = append(res.Scopes, sc)
			}
		}
	}

	switch resp.StatusCode {
	case http.StatusOK:
		var user struct {
			Login     string `json:"login"`
			ID        int64  `json:"id"`
			Name      string `json:"name"`
			Email     string `json:"email"`
			AvatarURL string `json:"avatar_url"`
		}
		if err := json.Unmarshal(body, &user); err != nil {
			res.NetworkOrError = "GitHub API 返回了无效的 JSON 响应"
			res.StatusCode = http.StatusBadGateway
			return res
		}
		res.Login = strings.TrimSpace(user.Login)
		res.ID = user.ID
		res.Name = strings.TrimSpace(user.Name)
		res.Email = strings.TrimSpace(user.Email)
		res.AvatarURL = strings.TrimSpace(user.AvatarURL)
		return res
	case http.StatusUnauthorized:
		res.AuthRejected = true
		res.NetworkOrError = "GitHub Token 无效或已过期 (HTTP 401 Bad credentials)"
		return res
	case http.StatusForbidden:
		if strings.TrimSpace(resp.Header.Get("X-RateLimit-Remaining")) == "0" || strings.Contains(strings.ToLower(string(body)), "rate limit") {
			res.RateLimited = true
			res.NetworkOrError = "GitHub API 速率限制 (HTTP 403)"
		} else {
			res.NetworkOrError = fmt.Sprintf("GitHub API 拒绝访问 (HTTP 403): %s", truncateOutput(strings.TrimSpace(string(body)), 240))
		}
		return res
	default:
		res.NetworkOrError = fmt.Sprintf("GitHub API 返回 HTTP %d: %s", resp.StatusCode, truncateOutput(strings.TrimSpace(string(body)), 240))
		return res
	}
}

func validateGitHubAPIBase(raw string) error {
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" {
		return fmt.Errorf("invalid api_base url")
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme == "https" {
		return nil
	}
	if scheme == "http" && isLoopbackHostname(u.Hostname()) {
		return nil
	}
	return fmt.Errorf("api_base must use https:// (plain http:// is only allowed for loopback hosts)")
}

func isLoopbackHostname(host string) bool {
	h := strings.ToLower(strings.TrimSpace(host))
	return h == "127.0.0.1" || h == "localhost" || h == "::1"
}

func sameAPIOrigin(a, b string) bool {
	ua, ea := url.Parse(a)
	ub, eb := url.Parse(b)
	if ea != nil || eb != nil {
		return strings.EqualFold(strings.TrimRight(a, "/"), strings.TrimRight(b, "/"))
	}
	return strings.EqualFold(ua.Scheme, ub.Scheme) && strings.EqualFold(ua.Host, ub.Host)
}

func githubNoReplyEmail(id int64, login string) string {
	login = strings.TrimSpace(login)
	if login == "" {
		return ""
	}
	if id > 0 {
		return fmt.Sprintf("%d+%s@users.noreply.github.com", id, login)
	}
	return fmt.Sprintf("%s@users.noreply.github.com", login)
}

func hasRepoScope(scopes []string) bool {
	for _, sc := range scopes {
		if strings.EqualFold(strings.TrimSpace(sc), "repo") {
			return true
		}
	}
	return false
}

func tokenExpiresSoon(expiresAt string, within time.Duration) (bool, string) {
	raw := strings.TrimSpace(expiresAt)
	if raw == "" {
		return false, ""
	}
	for _, layout := range []string{time.RFC3339, "2006-01-02 15:04:05 MST", "2006-01-02 15:04:05 -0700", "2006-01-02"} {
		if t, err := time.Parse(layout, raw); err == nil {
			rem := time.Until(t)
			if rem <= within {
				return true, t.Format("2006-01-02")
			}
			return false, ""
		}
	}
	return false, ""
}

func detectGitBinary(ctx context.Context) (installed bool, version string, path string) {
	p, err := exec.LookPath("git")
	if err != nil || strings.TrimSpace(p) == "" {
		return false, "", ""
	}
	rctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	out, err := exec.CommandContext(rctx, p, "--version").Output()
	if err != nil {
		return false, "", p
	}
	ver := strings.TrimSpace(string(out))
	if m := gitVersionExtractRE.FindStringSubmatch(ver); len(m) == 2 {
		ver = m[1]
	}
	return true, ver, p
}

func detectGHBinary(ctx context.Context) (installed bool, version string) {
	p, err := exec.LookPath("gh")
	if err != nil || strings.TrimSpace(p) == "" {
		return false, ""
	}
	rctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	out, err := exec.CommandContext(rctx, p, "--version").Output()
	if err != nil {
		return false, ""
	}
	firstLine, _, _ := strings.Cut(strings.TrimSpace(string(out)), "\n")
	if m := gitVersionExtractRE.FindStringSubmatch(firstLine); len(m) == 2 {
		return true, m[1]
	}
	return true, strings.TrimSpace(firstLine)
}

func sanityCheckGitInit(ctx context.Context) error {
	dir, err := os.MkdirTemp("", "mewhub-git-sanity-*")
	if err != nil {
		return err
	}
	defer os.RemoveAll(dir)
	rctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	cmd := exec.CommandContext(rctx, "git", "init", filepath.Clean(dir))
	out, err := cmd.CombinedOutput()
	if err != nil {
		msg := strings.TrimSpace(string(out))
		if msg == "" {
			msg = err.Error()
		}
		return fmt.Errorf("%s", msg)
	}
	return nil
}

func readGlobalGitConfigValue(ctx context.Context, key string) string {
	rctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	out, err := exec.CommandContext(rctx, "git", "config", "--get", key).Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

func detectGitInstallCommand() (mgr string, manualCmd string, installArgs []string) {
	switch {
	case hasExecutable("apt-get"):
		return "apt", "sudo apt-get -o DPkg::Lock::Timeout=60 update && sudo apt-get -o DPkg::Lock::Timeout=60 install -y git", []string{"env", "DEBIAN_FRONTEND=noninteractive", "apt-get", "-o", "DPkg::Lock::Timeout=60", "install", "-y", "-qq", "git"}
	case hasExecutable("dnf"):
		return "dnf", "sudo dnf install -y git", []string{"dnf", "install", "-y", "-q", "git"}
	case hasExecutable("microdnf"):
		return "microdnf", "sudo microdnf install -y git", []string{"microdnf", "install", "-y", "git"}
	case hasExecutable("yum"):
		return "yum", "sudo yum install -y git", []string{"yum", "install", "-y", "-q", "git"}
	case hasExecutable("zypper"):
		return "zypper", "sudo zypper --non-interactive install -y git", []string{"zypper", "--non-interactive", "install", "-y", "git"}
	case hasExecutable("apk"):
		return "apk", "sudo apk add --no-cache git", []string{"apk", "add", "--no-cache", "git"}
	case hasExecutable("pacman"):
		return "pacman", "sudo pacman -Sy --noconfirm --needed git", []string{"pacman", "-Sy", "--noconfirm", "--needed", "git"}
	case hasExecutable("brew"):
		return "brew", "brew install git", []string{"brew", "install", "git"}
	default:
		if runtime.GOOS == "darwin" {
			return "none", "xcode-select --install", nil
		}
		return "none", "Install the 'git' package using your system package manager", nil
	}
}

func hasExecutable(name string) bool {
	_, err := exec.LookPath(name)
	return err == nil
}

func canAutoInstallGit() bool {
	mgr, _, _ := detectGitInstallCommand()
	if mgr == "none" {
		return false
	}
	return canInstallWithManager(mgr)
}

func canInstallWithManager(mgr string) bool {
	if mgr == "brew" {
		return hasExecutable("brew")
	}
	if os.Geteuid() == 0 {
		return true
	}
	if !hasExecutable("sudo") {
		return false
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	return exec.CommandContext(ctx, "sudo", "-n", "true").Run() == nil
}

func wrapPrivCmd(ctx context.Context, mgr string, args []string) *exec.Cmd {
	if mgr == "brew" || os.Geteuid() == 0 {
		return exec.CommandContext(ctx, args[0], args[1:]...)
	}
	sudoArgs := append([]string{"-n"}, args...)
	return exec.CommandContext(ctx, "sudo", sudoArgs...)
}

func truncateOutput(s string, maxLen int) string {
	if len(s) <= maxLen {
		return s
	}
	return s[:maxLen] + "...(truncated)"
}

func boolPtr(v bool) *bool {
	return &v
}
