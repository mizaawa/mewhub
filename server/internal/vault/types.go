package vault

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"sort"
	"strings"
	"time"
)

// EnvelopeV1 is the end-to-end encrypted sync envelope exchanged between the
// MewHub Flutter client and mewhubd.
type EnvelopeV1 struct {
	V            int    `json:"v"`
	EphemeralPub string `json:"ephemeral_pub"`
	Nonce        string `json:"nonce"`
	Ciphertext   string `json:"ciphertext"`
	AAD          string `json:"aad"`
	DeviceID     string `json:"device_id"`
	Sig          string `json:"sig"`
}

// ModelEntry describes an individual model under a synced provider.
type ModelEntry struct {
	ID              string            `json:"id"`
	LocalID         string            `json:"local_id,omitempty"`
	AliasLocalIDs   []string          `json:"alias_local_ids,omitempty"`
	DisplayName     string            `json:"display_name,omitempty"`
	ContextLength   int               `json:"context_length,omitempty"`
	Reasoning       bool              `json:"reasoning"`
	Vision          bool              `json:"vision"`
	Tools           bool              `json:"tools"`
	ReasoningLevels []string          `json:"reasoning_levels,omitempty"`
	Headers         map[string]string `json:"headers,omitempty"`
	CustomBodies    map[string]any    `json:"custom_bodies,omitempty"`
}

// VaultModelSummary exposes non-secret model metadata and normalized reasoning
// levels for sync-diffing without leaking headers or custom bodies.
type VaultModelSummary struct {
	ID              string   `json:"id"`
	LocalID         string   `json:"local_id,omitempty"`
	DisplayName     string   `json:"display_name,omitempty"`
	ContextLength   int      `json:"context_length,omitempty"`
	Reasoning       bool     `json:"reasoning"`
	Vision          bool     `json:"vision"`
	Tools           bool     `json:"tools"`
	ReasoningLevels []string `json:"reasoning_levels,omitempty"`
}

// ProviderEntry describes a synced upstream LLM provider configuration and its
// secrets. It never leaves the daemon / vault process.
type ProviderEntry struct {
	ID                      string            `json:"id"`
	Kind                    string            `json:"kind"`
	Name                    string            `json:"name"`
	BaseURL                 string            `json:"base_url"`
	ChatPath                string            `json:"chat_path,omitempty"`
	ResponsesPath           string            `json:"responses_path,omitempty"`
	UseResponsesAPI         bool              `json:"use_responses_api,omitempty"`
	IncludeHistoryReasoning bool              `json:"include_history_reasoning,omitempty"`
	PromptCaching           bool              `json:"prompt_caching,omitempty"`
	Vertex                  bool              `json:"vertex,omitempty"`
	Headers                 map[string]string `json:"headers,omitempty"`
	SecretHeaders           map[string]string `json:"secret_headers,omitempty"`
	Keys                    []string          `json:"keys,omitempty"`
	Models                  []ModelEntry      `json:"models,omitempty"`
	CustomBodies            map[string]any    `json:"custom_bodies,omitempty"`
	UpstreamProxy           string            `json:"upstream_proxy,omitempty"`
}

// MCPEntry describes a synced remote MCP server and its per-tool policy.
type MCPEntry struct {
	ID            string            `json:"id"`
	Name          string            `json:"name"`
	URL           string            `json:"url"`
	Transport     string            `json:"transport,omitempty"`
	Enabled       bool              `json:"enabled"`
	DisabledTools []string          `json:"disabled_tools,omitempty"`
	Headers       map[string]string `json:"headers,omitempty"`
}

// SearchEntry describes a synced search engine configuration.
type SearchEntry struct {
	ID         string `json:"id"`
	Type       string `json:"type"`
	URL        string `json:"url,omitempty"`
	APIKey     string `json:"api_key,omitempty"`
	MaxResults int    `json:"max_results,omitempty"`
}

// SkillEntry describes a synced prompt/skill template available to agents.
type SkillEntry struct {
	ID      string `json:"id"`
	Slug    string `json:"slug"`
	Title   string `json:"title"`
	Content string `json:"content"`
}

// GitHubAuthEntry describes a synced or cloud-managed GitHub Personal Access Token
// and Git commit/runtime configuration stored sealed inside the vault.
// It is never persisted into ~/.gitconfig or logs.
type GitHubAuthEntry struct {
	Token             string   `json:"token"`
	Username          string   `json:"username,omitempty"`
	Email             string   `json:"email,omitempty"`
	APIBase           string   `json:"api_base,omitempty"`
	AuthorName        string   `json:"author_name,omitempty"`
	GitHost           string   `json:"git_host,omitempty"`
	PreferHTTPS       *bool    `json:"prefer_https,omitempty"`
	ConfigureGHCLI    *bool    `json:"configure_gh_cli,omitempty"`
	CloudManaged      bool     `json:"cloud_managed,omitempty"`
	VerifiedLogin     string   `json:"verified_login,omitempty"`
	VerifiedName      string   `json:"verified_name,omitempty"`
	VerifiedAvatarURL string   `json:"verified_avatar_url,omitempty"`
	VerifiedScopes    []string `json:"verified_scopes,omitempty"`
	TokenKind         string   `json:"token_kind,omitempty"`
	TokenValid        *bool    `json:"token_valid,omitempty"`
	TokenExpiresAt    string   `json:"token_expires_at,omitempty"`
	LastCheckedAt     int64    `json:"last_checked_at,omitempty"`
	LastCheckError    string   `json:"last_check_error,omitempty"`
	UpdatedAt         int64    `json:"updated_at,omitempty"`
	UpdatedByDevice   string   `json:"updated_by_device,omitempty"`
}

// EffectivePreferHTTPS reports whether SSH remotes should be rewritten to HTTPS
// when a GitHub token is configured (defaults to true).
func (e GitHubAuthEntry) EffectivePreferHTTPS() bool {
	if e.PreferHTTPS == nil {
		return true
	}
	return *e.PreferHTTPS
}

// EffectiveConfigureGHCLI reports whether the isolated GitHub CLI runtime should
// be configured with the active token (defaults to true).
func (e GitHubAuthEntry) EffectiveConfigureGHCLI() bool {
	if e.ConfigureGHCLI == nil {
		return true
	}
	return *e.ConfigureGHCLI
}

// MaskGitHubToken returns a redacted display representation of a GitHub token
// (e.g. "ghp_••••8f2a" or "github_pat_••••9c1d"). Raw short tokens (<= 10 chars)
// are never exposed.
func MaskGitHubToken(token string) string {
	t := strings.TrimSpace(token)
	if t == "" {
		return ""
	}
	if len(t) <= 10 {
		return "••••"
	}
	for _, prefix := range []string{"github_pat_", "ghp_", "gho_", "ghu_", "ghs_", "ghr_"} {
		if strings.HasPrefix(t, prefix) {
			if len(t) <= len(prefix)+4 {
				return prefix + "••••"
			}
			return prefix + "••••" + t[len(t)-4:]
		}
	}
	return t[:4] + "••••" + t[len(t)-4:]
}

// ClassifyGitHubTokenKind categorizes a GitHub token prefix into fine_grained,
// classic, oauth, server, or custom.
func ClassifyGitHubTokenKind(token string) string {
	t := strings.TrimSpace(token)
	if t == "" {
		return ""
	}
	switch {
	case strings.HasPrefix(t, "github_pat_"):
		return "fine_grained"
	case strings.HasPrefix(t, "ghp_"):
		return "classic"
	case strings.HasPrefix(t, "gho_"), strings.HasPrefix(t, "ghu_"):
		return "oauth"
	case strings.HasPrefix(t, "ghs_"):
		return "server"
	default:
		return "custom"
	}
}

// SyncEntity is an atomic unit in snapshot and delta sync payloads.
type SyncEntity struct {
	EntityID     string          `json:"entity_id"`
	Kind         string          `json:"kind"`
	HLC          string          `json:"hlc,omitempty"`
	BaseHash     string          `json:"base_hash,omitempty"`
	ContentHash  string          `json:"content_hash,omitempty"`
	WriterDevice string          `json:"writer_device,omitempty"`
	Deleted      bool            `json:"deleted,omitempty"`
	Payload      json.RawMessage `json:"payload,omitempty"`
}

// SyncConflict captures a multi-device write conflict with masked values so
// secrets are never echoed back in clear text.
type SyncConflict struct {
	EntityID         string `json:"entity_id"`
	Kind             string `json:"kind"`
	ExistingMask     string `json:"existing_mask"`
	IncomingMask     string `json:"incoming_mask"`
	ExistingDevice   string `json:"existing_device"`
	IncomingDevice   string `json:"incoming_device"`
	DetectedAt       int64  `json:"detected_at"`
	SharedKeyCount   int    `json:"shared_key_count,omitempty"`
	ExistingKeyCount int    `json:"existing_key_count,omitempty"`
	IncomingKeyCount int    `json:"incoming_key_count,omitempty"`
	NewKeyCount      int    `json:"new_key_count,omitempty"`
}

// VaultSummary exposes non-sensitive metadata about the current vault state.
type VaultSummary struct {
	Mode          string `json:"mode"`
	Locked        bool   `json:"locked"`
	Revision      int64  `json:"revision"`
	ProviderCount int    `json:"provider_count"`
	TotalKeyCount int    `json:"total_key_count"`
	DeviceCount   int    `json:"device_count"`
	MCPCount      int    `json:"mcp_count"`
	SearchCount   int    `json:"search_count"`
	SkillCount    int    `json:"skill_count"`
	HasGitHubAuth bool   `json:"has_github_auth"`
	ConflictCount int    `json:"conflict_count"`
	UpdatedAt     int64  `json:"updated_at"`
}

// VaultProviderInventory exposes non-secret provider metadata, masked keys,
// deterministic key fingerprints, aliases, and contributing device IDs.
type VaultProviderInventory struct {
	ID                string              `json:"id"`
	AliasIDs          []string            `json:"alias_ids,omitempty"`
	Name              string              `json:"name"`
	Kind              string              `json:"kind"`
	BaseURL           string              `json:"base_url"`
	KeyCount          int                 `json:"key_count"`
	MaskedKeys        []string            `json:"masked_keys,omitempty"`
	KeyFingerprints   []string            `json:"key_fingerprints,omitempty"`
	SourceDevices     []string            `json:"source_devices,omitempty"`
	ModelCount        int                 `json:"model_count"`
	Models            []string            `json:"models,omitempty"`
	ModelsFingerprint string              `json:"models_fingerprint,omitempty"`
	ModelEntries      []VaultModelSummary `json:"model_entries,omitempty"`
}

// MergedProviderReport summarizes how a canonical provider changed during a
// multi-device sync merge operation.
type MergedProviderReport struct {
	CanonicalID      string   `json:"canonical_id"`
	AliasIDs         []string `json:"alias_ids,omitempty"`
	Name             string   `json:"name"`
	Kind             string   `json:"kind"`
	BaseURL          string   `json:"base_url"`
	KeysAdded        int      `json:"keys_added"`
	KeysDeduplicated int      `json:"keys_deduplicated"`
	KeysTotal        int      `json:"keys_total"`
	SourceDevices    []string `json:"source_devices,omitempty"`
	MaskedKeys       []string `json:"masked_keys,omitempty"`
}

// MergeReport summarizes cross-device provider and API key merge/deduplication
// counts produced by a sync snapshot or delta operation.
type MergeReport struct {
	ProvidersAdded                 int                    `json:"providers_added"`
	ProvidersMerged                int                    `json:"providers_merged"`
	ProvidersUnchanged             int                    `json:"providers_unchanged"`
	ProvidersPreservedOtherDevices int                    `json:"providers_preserved_other_devices"`
	KeysAdded                      int                    `json:"keys_added"`
	KeysDeduplicated               int                    `json:"keys_deduplicated"`
	KeysTotal                      int                    `json:"keys_total"`
	MergedProviders                []MergedProviderReport `json:"merged_providers,omitempty"`
}

// KeyFingerprint returns the first 16 lowercase hex characters of
// SHA-256("mewhub-key-fp-v1:" + strings.TrimSpace(key)), or "" if empty.
func KeyFingerprint(key string) string {
	trimmed := strings.TrimSpace(key)
	if trimmed == "" {
		return ""
	}
	sum := sha256.Sum256([]byte("mewhub-key-fp-v1:" + trimmed))
	return hex.EncodeToString(sum[:])[:16]
}

func isGPTModel(id, display string) bool {
	return strings.Contains(strings.ToLower(id), "gpt") || strings.Contains(strings.ToLower(display), "gpt")
}

func normalizeModelReasoningLevels(raw []string, id, display string) []string {
	allowPersistent := isGPTModel(id, display)
	seen := make(map[string]struct{}, len(raw))
	out := make([]string, 0, len(raw))
	for _, lv := range raw {
		norm := strings.ToLower(strings.TrimSpace(lv))
		switch norm {
		case "low", "medium", "high", "xhigh", "max":
		case "persistent":
			if !allowPersistent {
				continue
			}
		default:
			continue
		}
		if _, dup := seen[norm]; dup {
			continue
		}
		seen[norm] = struct{}{}
		out = append(out, norm)
	}
	if len(out) == 0 {
		out = []string{"low", "medium", "high", "xhigh"}
	}
	sort.Strings(out)
	return out
}

// ModelsFingerprint computes a deterministic 16-hex-char SHA-256 digest over a
// provider's normalized model metadata, matching the Dart client byte-for-byte.
func ModelsFingerprint(models []ModelEntry) string {
	seen := make(map[string]struct{}, len(models))
	dedup := make([]ModelEntry, 0, len(models))
	for _, m := range models {
		id := strings.TrimSpace(m.ID)
		if id == "" {
			continue
		}
		if _, dup := seen[id]; dup {
			continue
		}
		seen[id] = struct{}{}
		cp := m
		cp.ID = id
		dedup = append(dedup, cp)
	}
	if len(dedup) == 0 {
		return ""
	}
	sort.Slice(dedup, func(i, j int) bool {
		return dedup[i].ID < dedup[j].ID
	})
	records := make([]string, 0, len(dedup))
	for _, m := range dedup {
		id := m.ID
		display := strings.TrimSpace(m.DisplayName)
		if display == "" {
			display = id
		}
		ctx := m.ContextLength
		if ctx <= 0 {
			ctx = 128000
		}
		rStr, vStr, tStr := "0", "0", "0"
		if m.Reasoning {
			rStr = "1"
		}
		if m.Vision {
			vStr = "1"
		}
		if m.Tools {
			tStr = "1"
		}
		levels := normalizeModelReasoningLevels(m.ReasoningLevels, id, display)
		records = append(records, fmt.Sprintf("%s\t%s\t%d\t%s\t%s\t%s\t%s", id, display, ctx, rStr, vStr, tStr, strings.Join(levels, ",")))
	}
	payload := "mewhub-models-fp-v1\n" + strings.Join(records, "\n")
	sum := sha256.Sum256([]byte(payload))
	return hex.EncodeToString(sum[:])[:16]
}

// WipeReceipt is a signed confirmation returned by Store.Wipe.
type WipeReceipt struct {
	WipedAt         int64  `json:"wiped_at"`
	EntitiesCleared int    `json:"entities_cleared"`
	Mode            string `json:"mode"`
	Sig             string `json:"sig,omitempty"`
}

// BudgetPolicy defines per-turn and daily spending/loop ceilings enforced by
// TokenManager and the bridge proxy.
type BudgetPolicy struct {
	MaxTurnTokens   int64   `json:"max_turn_tokens"`
	MaxTurnUSD      float64 `json:"max_turn_usd"`
	MaxDailyUSD     float64 `json:"max_daily_usd"`
	MaxLoopFailures int     `json:"max_loop_failures"`
}

// TokenScope constrains what a minted short-lived capability token can access.
type TokenScope struct {
	SessionID        string       `json:"session_id"`
	WorkspaceID      string       `json:"workspace_id"`
	AllowedProviders []string     `json:"allowed_providers,omitempty"`
	Budget           BudgetPolicy `json:"budget"`
	ExpiresAt        time.Time    `json:"expires_at"`
}

// UsageSnapshot summarizes recorded token and cost usage for a session.
type UsageSnapshot struct {
	SessionID    string  `json:"session_id"`
	InputTokens  int64   `json:"input_tokens"`
	CachedTokens int64   `json:"cached_tokens"`
	OutputTokens int64   `json:"output_tokens"`
	TotalTokens  int64   `json:"total_tokens"`
	TurnUSD      float64 `json:"turn_usd"`
	DailyUSD     float64 `json:"daily_usd"`
	ExtraTurnUSD float64 `json:"extra_turn_usd"`
	LoopFailures int     `json:"loop_failures"`
	UpdatedAt    int64   `json:"updated_at"`
}
