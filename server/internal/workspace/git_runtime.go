package workspace

import (
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"

	"github.com/mizaawa/mewhub/server/internal/vault"
)

// GitRuntimeManager manages an instance-isolated Git and GitHub CLI runtime directory
// (<RuntimesDir>/_git) so multiple mewhubd agents on the same server never collide or
// touch ~/.gitconfig. Credentials live in credentials.env (0600) and are read dynamically
// at execution time without source/eval so live token updates/deletions take effect
// immediately on already-running subprocesses.
type GitRuntimeManager struct {
	mu  sync.Mutex
	dir string
}

// NewGitRuntimeManager returns a GitRuntimeManager rooted at dir.
func NewGitRuntimeManager(dir string) *GitRuntimeManager {
	cleaned := strings.TrimSpace(dir)
	if cleaned != "" {
		if abs, err := filepath.Abs(cleaned); err == nil {
			cleaned = abs
		} else {
			cleaned = filepath.Clean(cleaned)
		}
	}
	return &GitRuntimeManager{dir: cleaned}
}

// Dir returns the absolute _git runtime directory path.
func (m *GitRuntimeManager) Dir() string {
	if m == nil {
		return ""
	}
	return m.dir
}

// Sync atomically updates askpass.sh, cred-helper.sh, credentials.env, gitconfig, and
// gh/hosts.yml inside the isolated _git directory.
func (m *GitRuntimeManager) Sync(entry *vault.GitHubAuthEntry, upstreamProxy string) error {
	if m == nil || m.dir == "" {
		return nil
	}
	m.mu.Lock()
	defer m.mu.Unlock()

	if err := os.MkdirAll(m.dir, 0o700); err != nil {
		return fmt.Errorf("git runtime mkdir %q: %w", m.dir, err)
	}
	_ = os.Chmod(m.dir, 0o700)

	credsPath := filepath.Join(m.dir, "credentials.env")
	askpassPath := filepath.Join(m.dir, "askpass.sh")
	credHelperPath := filepath.Join(m.dir, "cred-helper.sh")
	gitConfigPath := filepath.Join(m.dir, "gitconfig")
	ghDir := filepath.Join(m.dir, "gh")
	ghHostsPath := filepath.Join(ghDir, "hosts.yml")

	var token, user, authorName, email, host string
	preferHTTPS := true
	configureGH := true
	if entry != nil {
		token = stripLineControls(strings.TrimSpace(entry.Token))
		user = stripLineControls(firstNonEmptyString(entry.VerifiedLogin, entry.Username, "x-access-token"))
		authorName = stripLineControls(strings.TrimSpace(entry.AuthorName))
		email = stripLineControls(strings.TrimSpace(entry.Email))
		host = SanitizeGitHost(entry.GitHost)
		preferHTTPS = entry.EffectivePreferHTTPS()
		configureGH = entry.EffectiveConfigureGHCLI()
	} else {
		host = "github.com"
	}

	if err := writeAtomicFile(askpassPath, []byte(buildAskPassScript(credsPath)), 0o700); err != nil {
		return fmt.Errorf("write askpass.sh: %w", err)
	}
	if err := writeAtomicFile(credHelperPath, []byte(buildCredHelperScript(credsPath)), 0o700); err != nil {
		return fmt.Errorf("write cred-helper.sh: %w", err)
	}

	if token != "" {
		var cb strings.Builder
		cb.WriteString("user=")
		cb.WriteString(user)
		cb.WriteByte('\n')
		cb.WriteString("token=")
		cb.WriteString(token)
		cb.WriteByte('\n')
		cb.WriteString("host=")
		cb.WriteString(host)
		cb.WriteByte('\n')
		if err := writeAtomicFile(credsPath, []byte(cb.String()), 0o600); err != nil {
			return fmt.Errorf("write credentials.env: %w", err)
		}
	} else {
		if err := os.Remove(credsPath); err != nil && !os.IsNotExist(err) {
			return fmt.Errorf("remove credentials.env: %w", err)
		}
	}

	var gc strings.Builder
	gc.WriteString("[include]\n\tpath = ~/.gitconfig\n")
	if authorName != "" || email != "" {
		gc.WriteString("\n[user]\n")
		if authorName != "" {
			fmt.Fprintf(&gc, "\tname = %s\n", gitConfigQuote(authorName))
		}
		if email != "" {
			fmt.Fprintf(&gc, "\temail = %s\n", gitConfigQuote(email))
		}
	}
	gc.WriteString("\n[credential]\n\thelper =\n")
	fmt.Fprintf(&gc, "\thelper = %s\n", gitConfigQuote("!"+shSingleQuote(credHelperPath)))
	if token != "" && preferHTTPS {
		fmt.Fprintf(&gc, "\n[url \"https://%s/\"]\n", host)
		fmt.Fprintf(&gc, "\tinsteadOf = git@%s:\n", host)
		fmt.Fprintf(&gc, "\tinsteadOf = ssh://git@%s/\n", host)
	}
	if proxy := sanitizeGitProxyURL(upstreamProxy); proxy != "" {
		fmt.Fprintf(&gc, "\n[http \"https://%s/\"]\n", host)
		fmt.Fprintf(&gc, "\tproxy = %s\n", gitConfigQuote(proxy))
	}
	if err := writeAtomicFile(gitConfigPath, []byte(gc.String()), 0o600); err != nil {
		return fmt.Errorf("write gitconfig: %w", err)
	}

	if token != "" && configureGH {
		if err := os.MkdirAll(ghDir, 0o700); err != nil {
			return fmt.Errorf("mkdir gh dir: %w", err)
		}
		_ = os.Chmod(ghDir, 0o700)
		var yh strings.Builder
		fmt.Fprintf(&yh, "%s:\n", strconv.Quote(host))
		fmt.Fprintf(&yh, "  oauth_token: %s\n", strconv.Quote(token))
		fmt.Fprintf(&yh, "  user: %s\n", strconv.Quote(user))
		yh.WriteString("  git_protocol: https\n")
		if err := writeAtomicFile(ghHostsPath, []byte(yh.String()), 0o600); err != nil {
			return fmt.Errorf("write gh/hosts.yml: %w", err)
		}
	} else {
		if err := os.Remove(ghHostsPath); err != nil && !os.IsNotExist(err) {
			return fmt.Errorf("remove gh/hosts.yml: %w", err)
		}
	}

	return nil
}

// SubprocessEnv returns isolated Git / GitHub CLI environment variables for engine
// workers and PTY shell invocations.
func (m *GitRuntimeManager) SubprocessEnv(entry *vault.GitHubAuthEntry) []string {
	env := []string{"GIT_TERMINAL_PROMPT=0"}
	if m == nil || m.dir == "" || entry == nil {
		return env
	}

	tok := stripLineControls(strings.TrimSpace(entry.Token))
	hasAuthor := strings.TrimSpace(entry.AuthorName) != ""
	hasEmail := strings.TrimSpace(entry.Email) != ""
	rawHost := strings.TrimSpace(entry.GitHost)
	hasCustomHost := rawHost != "" && SanitizeGitHost(rawHost) != "github.com"

	if tok != "" || hasAuthor || hasEmail || hasCustomHost {
		env = append(env, "GIT_CONFIG_GLOBAL="+filepath.Join(m.dir, "gitconfig"))
	}
	if tok != "" {
		env = append(env, "GIT_ASKPASS="+filepath.Join(m.dir, "askpass.sh"))
		if entry.EffectiveConfigureGHCLI() {
			env = append(env,
				"GH_CONFIG_DIR="+filepath.Join(m.dir, "gh"),
				"GH_TOKEN="+tok,
				"GITHUB_TOKEN="+tok,
			)
		}
	}
	return env
}

// SanitizeGitHost strips URL schemes, userinfo, and paths from raw and returns a
// validated lowercase hostname (optionally with port), defaulting to "github.com".
func SanitizeGitHost(raw string) string {
	s := stripLineControls(strings.TrimSpace(raw))
	if s == "" {
		return "github.com"
	}
	for _, prefix := range []string{"https://", "http://", "ssh://", "git://"} {
		if len(s) >= len(prefix) && strings.EqualFold(s[:len(prefix)], prefix) {
			s = s[len(prefix):]
			break
		}
	}
	if at := strings.LastIndexByte(s, '@'); at >= 0 {
		s = s[at+1:]
	}
	for _, sep := range []byte{'/', '?', '#'} {
		if idx := strings.IndexByte(s, sep); idx >= 0 {
			s = s[:idx]
		}
	}
	s = strings.TrimSuffix(strings.TrimSpace(s), ":")
	s = strings.TrimSuffix(s, ".git")
	s = strings.ToLower(s)
	if s == "" || len(s) > 255 {
		return "github.com"
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' || c == '-' || c == ':' || c == '[' || c == ']') {
			return "github.com"
		}
	}
	return s
}

func buildCredHelperScript(credsPath string) string {
	// Parse credentials.env strictly via IFS= read -r and prefix stripping (never source/eval).
	return fmt.Sprintf(`#!/bin/sh
if [ "$1" != "get" ]; then
  exit 0
fi
CREDS_FILE=%s
cr=$(printf '\r')
req_proto=''
req_host=''
while IFS= read -r qline || [ -n "$qline" ]; do
  qline="${qline%%"$cr"}"
  [ -z "$qline" ] && break
  case "$qline" in
    protocol=*) req_proto="${qline#protocol=}" ;;
    host=*) req_host="${qline#host=}" ;;
  esac
done
case "$req_proto" in
  http|https) ;;
  *) exit 0 ;;
esac
user=''
token=''
cred_host=''
if [ -r "$CREDS_FILE" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%"$cr"}"
    case "$line" in
      user=*) user="${line#user=}" ;;
      token=*) token="${line#token=}" ;;
      host=*) cred_host="${line#host=}" ;;
    esac
  done < "$CREDS_FILE"
fi
[ -n "$token" ] || exit 0
if [ -n "$cred_host" ] && [ -n "$req_host" ]; then
  req_lc=$(printf '%%s' "$req_host" | tr '[:upper:]' '[:lower:]')
  cred_lc=$(printf '%%s' "$cred_host" | tr '[:upper:]' '[:lower:]')
  case "$req_lc" in
    "$cred_lc"|"$cred_lc":*) ;;
    *) exit 0 ;;
  esac
fi
[ -n "$user" ] || user='x-access-token'
printf 'username=%%s\npassword=%%s\n' "$user" "$token"
`, shSingleQuote(credsPath))
}

func buildAskPassScript(credsPath string) string {
	// Parse credentials.env strictly via IFS= read -r and prefix stripping (never source/eval).
	return fmt.Sprintf(`#!/bin/sh
CREDS_FILE=%s
cr=$(printf '\r')
sq="'"
dq='"'
user=''
token=''
cred_host=''
if [ -r "$CREDS_FILE" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%"$cr"}"
    case "$line" in
      user=*) user="${line#user=}" ;;
      token=*) token="${line#token=}" ;;
      host=*) cred_host="${line#host=}" ;;
    esac
  done < "$CREDS_FILE"
fi
[ -n "$token" ] || exit 0
prompt="${1:-}"
if [ -n "$cred_host" ]; then
  case "$prompt" in
    *://*)
      rest="${prompt#*://}"
      rest="${rest%%%%/*}"
      rest="${rest%%%%\?*}"
      rest="${rest%%%%"$sq"*}"
      rest="${rest%%%%"$dq"*}"
      rest="${rest%%%%: }"
      case "$rest" in
        *@*) rest="${rest##*@}" ;;
      esac
      rest="${rest%%%%:}"
      rest_lc=$(printf '%%s' "$rest" | tr '[:upper:]' '[:lower:]')
      cred_lc=$(printf '%%s' "$cred_host" | tr '[:upper:]' '[:lower:]')
      case "$rest_lc" in
        "$cred_lc"|"$cred_lc":*) ;;
        *) exit 0 ;;
      esac
      ;;
  esac
fi
[ -n "$user" ] || user='x-access-token'
case "$prompt" in
  *Username*|*username*|*User*) printf '%%s\n' "$user" ;;
  *) printf '%%s\n' "$token" ;;
esac
`, shSingleQuote(credsPath))
}

func writeAtomicFile(target string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(target)
	tmp, err := os.CreateTemp(dir, ".mewhub-git-*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Chmod(perm); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, target); err != nil {
		return err
	}
	cleanup = false
	return nil
}

func shSingleQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

func gitConfigQuote(s string) string {
	cleaned := stripLineControls(s)
	cleaned = strings.ReplaceAll(cleaned, `\`, `\\`)
	cleaned = strings.ReplaceAll(cleaned, `"`, `\"`)
	return `"` + cleaned + `"`
}

func stripLineControls(s string) string {
	return strings.NewReplacer("\r", "", "\n", "", "\x00", "").Replace(s)
}

func sanitizeGitProxyURL(raw string) string {
	p := stripLineControls(strings.TrimSpace(raw))
	if p == "" {
		return ""
	}
	u, err := url.Parse(p)
	if err != nil || u.Host == "" {
		return ""
	}
	switch strings.ToLower(u.Scheme) {
	case "http", "https", "socks5", "socks5h":
		return p
	default:
		return ""
	}
}

func firstNonEmptyString(values ...string) string {
	for _, v := range values {
		if t := strings.TrimSpace(v); t != "" {
			return t
		}
	}
	return ""
}
