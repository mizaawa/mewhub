package httpapi

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/cgi"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/mizaawa/mewhub/server/internal/vault"
	"github.com/mizaawa/mewhub/server/internal/workspace"
)

func readJSONBody(t *testing.T, resp *http.Response) map[string]any {
	t.Helper()
	defer resp.Body.Close()
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatalf("read response body: %v", err)
	}
	var out map[string]any
	if err := json.Unmarshal(raw, &out); err != nil {
		t.Fatalf("decode JSON (status=%d, body=%q): %v", resp.StatusCode, string(raw), err)
	}
	return out
}

func runCredHelper(t *testing.T, scriptPath, proto, host string) string {
	t.Helper()
	cmd := exec.Command("/bin/sh", scriptPath, "get")
	cmd.Stdin = strings.NewReader(fmt.Sprintf("protocol=%s\nhost=%s\n\n", proto, host))
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("cred-helper.sh failed: %v (output=%q)", err, string(out))
	}
	return string(out)
}

func runAskPass(t *testing.T, scriptPath, prompt string) string {
	t.Helper()
	cmd := exec.Command("/bin/sh", scriptPath, prompt)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("askpass.sh failed: %v (output=%q)", err, string(out))
	}
	return strings.TrimSuffix(string(out), "\n")
}

func TestGitCloudMultiInstanceIsolationRotationAndInjectionSafety(t *testing.T) {
	fakeHome := t.TempDir()
	t.Setenv("HOME", fakeHome)
	// Prepend a harmless gh stub so host wrapper scripts (e.g. plugin gh) do not mutate $HOME/.gitconfig during detectGHBinary.
	stubBin := t.TempDir()
	if err := os.WriteFile(filepath.Join(stubBin, "gh"), []byte("#!/bin/sh\necho 'gh version 2.60.0 (test-stub)'\n"), 0o755); err != nil {
		t.Fatalf("write gh stub: %v", err)
	}
	t.Setenv("PATH", stubBin+string(os.PathListSeparator)+os.Getenv("PATH"))
	origHomeGitConfig := "[user]\n\tname = Original OS Home\n\temail = home@example.com\n"
	homeGitConfigPath := filepath.Join(fakeHome, ".gitconfig")
	if err := os.WriteFile(homeGitConfigPath, []byte(origHomeGitConfig), 0o600); err != nil {
		t.Fatalf("write fake ~/.gitconfig: %v", err)
	}

	env1 := newQueueTestEnv(t)
	defer env1.cleanup()
	env2 := newQueueTestEnv(t)
	defer env2.cleanup()

	if env1.srv.gitRuntime.Dir() == env2.srv.gitRuntime.Dir() {
		t.Fatalf("expected isolated _git dirs, both got %q", env1.srv.gitRuntime.Dir())
	}

	// Configure instance 1 (prefer_https=true) and instance 2 (prefer_https=false) without external network.
	body1, _ := json.Marshal(map[string]any{
		"token":        "ghp_inst1_alpha_secret",
		"author_name":  "Agent One",
		"email":        "agent1@example.com",
		"git_host":     "github.com",
		"prefer_https": true,
		"verify":       false,
	})
	resp1 := env1.doAuthed(http.MethodPut, "/api/v1/node/git", body1)
	if resp1.StatusCode != http.StatusOK {
		t.Fatalf("env1 PUT /api/v1/node/git status=%d body=%v", resp1.StatusCode, readJSONBody(t, resp1))
	}
	resp1.Body.Close()

	body2, _ := json.Marshal(map[string]any{
		"token":            "ghp_inst2_beta_secret",
		"author_name":      "Agent Two",
		"email":            "agent2@example.com",
		"git_host":         "github.com",
		"prefer_https":     false,
		"configure_gh_cli": false,
		"verify":           false,
	})
	resp2 := env2.doAuthed(http.MethodPut, "/api/v1/node/git", body2)
	if resp2.StatusCode != http.StatusOK {
		t.Fatalf("env2 PUT /api/v1/node/git status=%d body=%v", resp2.StatusCode, readJSONBody(t, resp2))
	}
	resp2.Body.Close()

	// ~/.gitconfig must remain byte-for-byte untouched.
	afterHomeGitConfig, err := os.ReadFile(homeGitConfigPath)
	if err != nil {
		t.Fatalf("read fake ~/.gitconfig: %v", err)
	}
	if string(afterHomeGitConfig) != origHomeGitConfig {
		t.Fatalf("~/.gitconfig was mutated! got=%q want=%q", string(afterHomeGitConfig), origHomeGitConfig)
	}

	dir1 := env1.srv.gitRuntime.Dir()
	dir2 := env2.srv.gitRuntime.Dir()
	cred1 := filepath.Join(dir1, "cred-helper.sh")
	ask1 := filepath.Join(dir1, "askpass.sh")
	cred2 := filepath.Join(dir2, "cred-helper.sh")

	// Verify per-instance credentials and host-scoped refusal.
	out1 := runCredHelper(t, cred1, "https", "github.com")
	if !strings.Contains(out1, "password=ghp_inst1_alpha_secret\n") {
		t.Fatalf("env1 cred-helper unexpected output: %q", out1)
	}
	if refused := runCredHelper(t, cred1, "https", "evil.example.com"); refused != "" {
		t.Fatalf("env1 cred-helper leaked credentials to evil.example.com: %q", refused)
	}
	if refused := runCredHelper(t, cred1, "https", "github.com.evil.com"); refused != "" {
		t.Fatalf("env1 cred-helper leaked credentials to github.com.evil.com: %q", refused)
	}
	if refused := runAskPass(t, ask1, "Password for 'https://evil.example.com': "); refused != "" {
		t.Fatalf("env1 askpass leaked credentials to evil.example.com: %q", refused)
	}
	if got := runAskPass(t, ask1, "Password for 'https://github.com': "); got != "ghp_inst1_alpha_secret" {
		t.Fatalf("env1 askpass github.com = %q", got)
	}

	out2 := runCredHelper(t, cred2, "https", "github.com")
	if !strings.Contains(out2, "password=ghp_inst2_beta_secret\n") {
		t.Fatalf("env2 cred-helper unexpected output: %q", out2)
	}
	if _, err := os.Stat(filepath.Join(dir2, "gh", "hosts.yml")); !os.IsNotExist(err) {
		t.Fatalf("expected env2 gh/hosts.yml absent when configure_gh_cli=false, err=%v", err)
	}
	if _, err := os.Stat(filepath.Join(dir1, "gh", "hosts.yml")); err != nil {
		t.Fatalf("expected env1 gh/hosts.yml present, err=%v", err)
	}

	// Verify PreferHTTPS URL rewrite on env1 and absence on env2.
	gc1, err := exec.Command("git", "config", "--file", filepath.Join(dir1, "gitconfig"), "--get-all", "url.https://github.com/.insteadof").Output()
	if err != nil {
		t.Fatalf("expected prefer_https insteadOf rules in env1 gitconfig: %v", err)
	}
	if !strings.Contains(string(gc1), "git@github.com:") || !strings.Contains(string(gc1), "ssh://git@github.com/") {
		t.Fatalf("unexpected env1 insteadOf rules: %q", string(gc1))
	}
	if gc2, err := exec.Command("git", "config", "--file", filepath.Join(dir2, "gitconfig"), "--get-all", "url.https://github.com/.insteadof").Output(); err == nil && strings.TrimSpace(string(gc2)) != "" {
		t.Fatalf("expected no insteadOf rules on env2 when prefer_https=false, got %q", string(gc2))
	}

	// Live rotation takes effect immediately on already-generated helper scripts without restart.
	rotateBody, _ := json.Marshal(map[string]any{
		"token":  "ghp_inst1_rotated_live",
		"verify": false,
	})
	respRot := env1.doAuthed(http.MethodPut, "/api/v1/node/git", rotateBody)
	if respRot.StatusCode != http.StatusOK {
		t.Fatalf("env1 rotate PUT status=%d", respRot.StatusCode)
	}
	respRot.Body.Close()

	if got := runCredHelper(t, cred1, "https", "github.com"); !strings.Contains(got, "password=ghp_inst1_rotated_live\n") {
		t.Fatalf("expected live rotation in cred-helper.sh, got %q", got)
	}
	if got := runAskPass(t, ask1, "Password for 'https://github.com': "); got != "ghp_inst1_rotated_live" {
		t.Fatalf("expected live rotation in askpass.sh, got %q", got)
	}
	// Instance 2 stays untouched.
	if got := runCredHelper(t, cred2, "https", "github.com"); !strings.Contains(got, "password=ghp_inst2_beta_secret\n") {
		t.Fatalf("env2 unexpectedly changed after env1 rotation: %q", got)
	}

	// Shell-injection safety with spaces & quotes in runtime path and dangerous token/author chars.
	pwnMarker := filepath.Join(t.TempDir(), "pwned")
	evilDir := filepath.Join(t.TempDir(), "git runtime 'with spaces'")
	evilMgr := workspace.NewGitRuntimeManager(evilDir)
	evilToken := fmt.Sprintf(`ghp_$(touch %s)_"dq"_'sq'_\back`, pwnMarker)
	evilAuthor := `O'Brien "Admin" \ $(touch ` + pwnMarker + `)`
	prefer := true
	if err := evilMgr.Sync(&vault.GitHubAuthEntry{
		Token:       evilToken,
		Username:    "x-access-token",
		AuthorName:  evilAuthor,
		Email:       "safe@example.com",
		GitHost:     "github.com",
		PreferHTTPS: &prefer,
	}, ""); err != nil {
		t.Fatalf("evilMgr.Sync: %v", err)
	}
	evilCredOut := runCredHelper(t, filepath.Join(evilDir, "cred-helper.sh"), "https", "github.com")
	if !strings.Contains(evilCredOut, "password="+evilToken+"\n") {
		t.Fatalf("injection test cred-helper altered token: got=%q want token=%q", evilCredOut, evilToken)
	}
	evilAskOut := runAskPass(t, filepath.Join(evilDir, "askpass.sh"), "Password for 'https://github.com': ")
	if evilAskOut != evilToken {
		t.Fatalf("injection test askpass altered token: got=%q want=%q", evilAskOut, evilToken)
	}
	if _, err := os.Stat(pwnMarker); !os.IsNotExist(err) {
		t.Fatalf("SHELL INJECTION OCCURRED: marker file %s was created!", pwnMarker)
	}
	parsedAuthor, err := exec.Command("git", "config", "--file", filepath.Join(evilDir, "gitconfig"), "--get", "user.name").Output()
	if err != nil {
		t.Fatalf("git config failed to parse quoted author name: %v", err)
	}
	if strings.TrimSuffix(string(parsedAuthor), "\n") != evilAuthor {
		t.Fatalf("git config user.name = %q, want %q", string(parsedAuthor), evilAuthor)
	}

	// DELETE clears credentials immediately.
	respDel := env1.doAuthed(http.MethodDelete, "/api/v1/node/git", nil)
	if respDel.StatusCode != http.StatusOK {
		t.Fatalf("env1 DELETE status=%d", respDel.StatusCode)
	}
	delPayload := readJSONBody(t, respDel)
	if hasTok, _ := delPayload["has_token"].(bool); hasTok {
		t.Fatalf("expected has_token=false after DELETE, got %+v", delPayload)
	}
	if afterDel := runCredHelper(t, cred1, "https", "github.com"); afterDel != "" {
		t.Fatalf("expected empty cred-helper after DELETE, got %q", afterDel)
	}
}

func startLocalGitHTTPServer(t *testing.T) (*httptest.Server, *[]string, *sync.Mutex) {
	t.Helper()
	execPathOut, err := exec.Command("git", "--exec-path").Output()
	if err != nil {
		t.Fatalf("git --exec-path: %v", err)
	}
	httpBackend := filepath.Join(strings.TrimSpace(string(execPathOut)), "git-http-backend")
	if _, err := os.Stat(httpBackend); err != nil {
		t.Skipf("git-http-backend not available at %s: %v", httpBackend, err)
	}

	root := t.TempDir()
	bareDir := filepath.Join(root, "repo.git")
	workDir := filepath.Join(root, "work")

	runGit := func(dir string, args ...string) {
		cmd := exec.Command("git", args...)
		cmd.Dir = dir
		cmd.Env = append(os.Environ(),
			"GIT_AUTHOR_NAME=Seed",
			"GIT_AUTHOR_EMAIL=seed@example.com",
			"GIT_COMMITTER_NAME=Seed",
			"GIT_COMMITTER_EMAIL=seed@example.com",
		)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %v failed: %v\n%s", args, err, string(out))
		}
	}
	runGit(root, "init", "--bare", bareDir)
	runGit(root, "init", workDir)
	if err := os.WriteFile(filepath.Join(workDir, "README.md"), []byte("v2.9.3\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runGit(workDir, "add", "README.md")
	runGit(workDir, "commit", "-m", "initial commit")
	runGit(workDir, "push", bareDir, "HEAD:refs/heads/main")
	runGit(bareDir, "symbolic-ref", "HEAD", "refs/heads/main")

	var mu sync.Mutex
	var authHeaders []string
	handler := &cgi.Handler{
		Path: httpBackend,
		Env: []string{
			"GIT_PROJECT_ROOT=" + root,
			"GIT_HTTP_EXPORT_ALL=1",
		},
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if ah := r.Header.Get("Authorization"); ah != "" {
			mu.Lock()
			authHeaders = append(authHeaders, ah)
			mu.Unlock()
		}
		handler.ServeHTTP(w, r)
	}))
	t.Cleanup(srv.Close)
	return srv, &authHeaders, &mu
}

func TestGitCloudPutFourStageCheckAndInstall(t *testing.T) {
	gitHTTP, authHeaders, authMu := startLocalGitHTTPServer(t)
	expSoon := time.Now().UTC().Add(3 * 24 * time.Hour).Format("2006-01-02 15:04:05 UTC")

	mockGH := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		auth := r.Header.Get("Authorization")
		switch r.URL.Path {
		case "/user":
			switch auth {
			case "Bearer ghp_valid_token":
				w.Header().Set("Content-Type", "application/json")
				w.Header().Set("X-OAuth-Scopes", "repo, read:org")
				w.Header().Set("GitHub-Authentication-Token-Expiration", "2027-06-01 00:00:00 UTC")
				_ = json.NewEncoder(w).Encode(map[string]any{
					"login":      "octo-v293",
					"id":         4242,
					"name":       "Octo Test",
					"email":      "",
					"avatar_url": "https://avatars.example/42",
				})
			case "Bearer ghp_no_repo_scope":
				w.Header().Set("Content-Type", "application/json")
				w.Header().Set("X-OAuth-Scopes", "read:org")
				_ = json.NewEncoder(w).Encode(map[string]any{
					"login": "limited-user",
					"id":    7,
					"name":  "Limited User",
					"email": "limited@example.com",
				})
			case "Bearer ghp_expiring_soon":
				w.Header().Set("Content-Type", "application/json")
				w.Header().Set("X-OAuth-Scopes", "repo")
				w.Header().Set("GitHub-Authentication-Token-Expiration", expSoon)
				_ = json.NewEncoder(w).Encode(map[string]any{
					"login": "soon-user",
					"id":    9,
				})
			case "Bearer ghp_expired_token":
				w.WriteHeader(http.StatusUnauthorized)
				_ = json.NewEncoder(w).Encode(map[string]any{"message": "Bad credentials"})
			default:
				w.WriteHeader(http.StatusUnauthorized)
				_ = json.NewEncoder(w).Encode(map[string]any{"message": "Unexpected token"})
			}
		case "/user/repos":
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode([]map[string]any{
				{"clone_url": gitHTTP.URL + "/repo.git"},
			})
		default:
			http.NotFound(w, r)
		}
	}))
	defer mockGH.Close()

	env := newQueueTestEnv(t)
	defer env.cleanup()

	// 1. Valid PUT auto-fills author_name, noreply email, expiry header, and scopes without leaking raw token.
	putValid, _ := json.Marshal(map[string]any{
		"token":    "ghp_valid_token",
		"api_base": mockGH.URL,
		"git_host": "127.0.0.1",
		"verify":   true,
	})
	resp := env.doAuthed(http.MethodPut, "/api/v1/node/git", putValid)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("valid PUT status=%d body=%v", resp.StatusCode, readJSONBody(t, resp))
	}
	rawValid, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if bytes.Contains(rawValid, []byte("ghp_valid_token")) {
		t.Fatalf("PUT response leaked raw token: %s", string(rawValid))
	}
	var validCfg map[string]any
	if err := json.Unmarshal(rawValid, &validCfg); err != nil {
		t.Fatal(err)
	}
	if validCfg["author_name"] != "Octo Test" {
		t.Fatalf("expected auto-filled author_name='Octo Test', got %v", validCfg["author_name"])
	}
	if validCfg["email"] != "4242+octo-v293@users.noreply.github.com" {
		t.Fatalf("expected noreply email, got %v", validCfg["email"])
	}
	if validCfg["token_valid"] != true {
		t.Fatalf("expected token_valid=true, got %v", validCfg["token_valid"])
	}
	if validCfg["token_expires_at"] != "2027-06-01 00:00:00 UTC" {
		t.Fatalf("expected expiry header persisted, got %v", validCfg["token_expires_at"])
	}

	// 2. Cross-origin api_base override with keep_existing_token=true returns 403 Forbidden.
	ssrfBody, _ := json.Marshal(map[string]any{
		"keep_existing_token": true,
		"api_base":            "https://attacker.example.com/api",
		"verify":              false,
	})
	ssrfResp := env.doAuthed(http.MethodPut, "/api/v1/node/git", ssrfBody)
	if ssrfResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 Forbidden for cross-origin api_base override, got %d (%v)", ssrfResp.StatusCode, readJSONBody(t, ssrfResp))
	}
	ssrfResp.Body.Close()

	// 3. Invalid/expired token returns HTTP 400 when allow_unverified=false and leaves valid token intact.
	badBody, _ := json.Marshal(map[string]any{
		"token":    "ghp_expired_token",
		"api_base": mockGH.URL,
		"verify":   true,
	})
	badResp := env.doAuthed(http.MethodPut, "/api/v1/node/git", badBody)
	if badResp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 Bad Request for invalid token, got %d (%v)", badResp.StatusCode, readJSONBody(t, badResp))
	}
	badResp.Body.Close()
	if cur, ok := env.srv.vault.GetGitHubAuth(); !ok || cur.Token != "ghp_valid_token" {
		t.Fatalf("rejected PUT mutated stored token: ok=%v token=%q", ok, cur.Token)
	}

	// 4. 4-stage check with stored valid token runs real `git ls-remote` against local git-http-backend.
	checkResp := env.doAuthed(http.MethodPost, "/api/v1/node/git/check", []byte(`{}`))
	if checkResp.StatusCode != http.StatusOK {
		t.Fatalf("check status=%d", checkResp.StatusCode)
	}
	checkData := readJSONBody(t, checkResp)
	if checkData["ok"] != true {
		t.Fatalf("expected check ok=true, got %+v", checkData)
	}
	checksRaw, _ := checkData["checks"].([]any)
	if len(checksRaw) != 4 {
		t.Fatalf("expected 4 check stages, got %d (%+v)", len(checksRaw), checksRaw)
	}
	statusByID := make(map[string]string, 4)
	detailByID := make(map[string]string, 4)
	for _, item := range checksRaw {
		m := item.(map[string]any)
		id := m["id"].(string)
		statusByID[id] = m["status"].(string)
		detailByID[id] = m["detail"].(string)
	}
	for _, id := range []string{"git_binary", "git_identity", "github_token", "git_remote"} {
		if statusByID[id] != "ok" {
			t.Fatalf("expected stage %s=ok, got %q (detail=%q)", id, statusByID[id], detailByID[id])
		}
	}
	authMu.Lock()
	sawGitAuth := len(*authHeaders) > 0
	authMu.Unlock()
	if !sawGitAuth {
		t.Log("note: git-http-backend allowed anonymous ls-remote (no auth challenge), remote check still executed real git ls-remote")
	}
	if !strings.Contains(detailByID["git_remote"], gitHTTP.URL+"/repo.git") {
		t.Fatalf("expected git_remote detail to reference local repo URL, got %q", detailByID["git_remote"])
	}

	// 5. Missing repo scope warning (candidate token check does not overwrite stored config).
	warnResp := env.doAuthed(http.MethodPost, "/api/v1/node/git/check", []byte(`{"token":"ghp_no_repo_scope"}`))
	warnData := readJSONBody(t, warnResp)
	if warnData["ok"] != true {
		t.Fatalf("expected warning check ok=true, got %+v", warnData)
	}
	foundRepoWarn := false
	for _, item := range warnData["checks"].([]any) {
		m := item.(map[string]any)
		if m["id"] == "github_token" && m["status"] == "warning" && strings.Contains(m["detail"].(string), "repo") {
			foundRepoWarn = true
		}
	}
	if !foundRepoWarn {
		t.Fatalf("expected github_token warning for missing repo scope, got %+v", warnData["checks"])
	}

	// 6. Expiring-soon warning check.
	soonResp := env.doAuthed(http.MethodPost, "/api/v1/node/git/check", []byte(`{"token":"ghp_expiring_soon"}`))
	soonData := readJSONBody(t, soonResp)
	foundSoonWarn := false
	for _, item := range soonData["checks"].([]any) {
		m := item.(map[string]any)
		if m["id"] == "github_token" && m["status"] == "warning" && strings.Contains(m["detail"].(string), "过期") {
			foundSoonWarn = true
		}
	}
	if !foundSoonWarn {
		t.Fatalf("expected github_token expiring-soon warning, got %+v", soonData["checks"])
	}

	// 7. Expired candidate token returns ok=false and github_token=error without clobbering stored token.
	errResp := env.doAuthed(http.MethodPost, "/api/v1/node/git/check", []byte(`{"token":"ghp_expired_token"}`))
	errData := readJSONBody(t, errResp)
	if errData["ok"] != false {
		t.Fatalf("expected ok=false for expired candidate token, got %+v", errData)
	}
	if cur, ok := env.srv.vault.GetGitHubAuth(); !ok || cur.Token != "ghp_valid_token" {
		t.Fatalf("candidate check clobbered stored token: ok=%v token=%q", ok, cur.Token)
	}

	// 8. POST /api/v1/node/git/install returns already_installed=true when git exists on PATH.
	instResp := env.doAuthed(http.MethodPost, "/api/v1/node/git/install", nil)
	if instResp.StatusCode != http.StatusOK {
		t.Fatalf("install status=%d", instResp.StatusCode)
	}
	instData := readJSONBody(t, instResp)
	if instData["ok"] != true || instData["already_installed"] != true {
		t.Fatalf("expected ok=true, already_installed=true, got %+v", instData)
	}
}
