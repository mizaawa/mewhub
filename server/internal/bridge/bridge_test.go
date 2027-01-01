package bridge

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/mizaawa/mewhub/server/internal/vault"
)

func seedVault(t *testing.T, providers []vault.ProviderEntry, mcps []vault.MCPEntry) *vault.Store {
	t.Helper()
	store, err := vault.NewStore("", vault.ModeRAMOnly)
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	var entities []vault.SyncEntity
	for _, p := range providers {
		raw, _ := json.Marshal(p)
		entities = append(entities, vault.SyncEntity{EntityID: "provider:" + p.ID, Kind: "provider", Payload: raw})
	}
	for _, m := range mcps {
		raw, _ := json.Marshal(m)
		entities = append(entities, vault.SyncEntity{EntityID: "mcp:" + m.ID, Kind: "mcp", Payload: raw})
	}
	if _, err := store.ApplySnapshot(entities); err != nil {
		t.Fatalf("ApplySnapshot: %v", err)
	}
	return store
}

func TestOpenAIResponsesPassthroughStickyKeyFailoverAndScrub(t *testing.T) {
	const (
		badKey  = "sk-failover-bad-key-111111"
		goodKey = "sk-failover-good-key-222222"
	)

	var seenAuths []string
	var capturedBody map[string]any
	var mu sync.Mutex

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seenAuths = append(seenAuths, r.Header.Get("Authorization"))
		mu.Unlock()

		if r.Header.Get("Authorization") == "Bearer "+badKey {
			w.WriteHeader(http.StatusTooManyRequests)
			_, _ = fmt.Fprintf(w, `{"error":{"message":"rate limit on %s"}}`, badKey)
			return
		}
		raw, _ := io.ReadAll(r.Body)
		mu.Lock()
		_ = json.Unmarshal(raw, &capturedBody)
		mu.Unlock()

		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		_, _ = fmt.Fprintf(w, "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"leak=%s ok\"}\n\n", goodKey)
		_, _ = fmt.Fprint(w, "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_up_1\",\"status\":\"completed\",\"output\":[],\"usage\":{\"input_tokens\":100,\"input_tokens_details\":{\"cached_tokens\":20},\"output_tokens\":50}}}\n\n")
	}))
	defer upstream.Close()

	store := seedVault(t, []vault.ProviderEntry{{
		ID:              "oai",
		Kind:            "openai",
		Name:            "OpenAI",
		BaseURL:         upstream.URL + "/v1",
		UseResponsesAPI: true,
		Keys:            []string{badKey, goodKey},
		Headers:         map[string]string{"X-Org": "mewhub-test"},
		CustomBodies:    map[string]any{"metadata": map[string]any{"src": "mewhub"}, "drop_me": nil},
	}}, nil)

	tokens := vault.NewTokenManager()
	tok, err := tokens.Mint(vault.TokenScope{
		SessionID:        "s1",
		WorkspaceID:      "w1",
		AllowedProviders: []string{"oai"},
		Budget:           vault.BudgetPolicy{MaxTurnUSD: 1.0},
	})
	if err != nil {
		t.Fatalf("Mint: %v", err)
	}

	var gotUsage UsageEvent
	proxy := NewProxy(store, tokens, "", func(u UsageEvent) { gotUsage = u })

	// First request should fail over from badKey -> goodKey and force store:false.
	reqBody := `{"model":"gpt-5-codex","stream":true,"store":true,"drop_me":"yes","input":"hi"}`
	req := httptest.NewRequest(http.MethodPost, "/p/oai/v1/responses", strings.NewReader(reqBody))
	req.Header.Set("Authorization", "Bearer "+tok)
	rec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
	if strings.Contains(rec.Body.String(), goodKey) || strings.Contains(rec.Body.String(), badKey) {
		t.Fatalf("API key leaked in scrubbed SSE body: %s", rec.Body.String())
	}
	if !strings.Contains(rec.Body.String(), "leak=[REDACTED] ok") {
		t.Fatalf("expected redacted token in SSE body: %s", rec.Body.String())
	}

	mu.Lock()
	if capturedBody["model"] != "gpt-5-codex" {
		t.Fatalf("model name mutated: %v", capturedBody["model"])
	}
	if capturedBody["store"] != false {
		t.Fatalf("expected store=false, got %v", capturedBody["store"])
	}
	if _, exists := capturedBody["drop_me"]; exists {
		t.Fatal("expected custom body null key drop_me to be deleted")
	}
	mu.Unlock()

	if gotUsage.InputTokens != 100 || gotUsage.CachedTokens != 20 || gotUsage.OutputTokens != 50 {
		t.Fatalf("unexpected usage event: %+v", gotUsage)
	}

	// Second request on same session should stay sticky on goodKey directly!
	req2 := httptest.NewRequest(http.MethodPost, "/p/oai/v1/responses", strings.NewReader(reqBody))
	req2.Header.Set("Authorization", "Bearer "+tok)
	rec2 := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(rec2, req2)
	if rec2.Code != http.StatusOK {
		t.Fatalf("second request failed: %d", rec2.Code)
	}
	mu.Lock()
	if len(seenAuths) != 3 || seenAuths[2] != "Bearer "+goodKey {
		t.Fatalf("expected sticky key on 2nd request, auth history=%v", seenAuths)
	}
	mu.Unlock()
}

func TestBudgetExceeded402(t *testing.T) {
	store := seedVault(t, []vault.ProviderEntry{{ID: "oai", Kind: "openai", BaseURL: "http://127.0.0.1:1"}}, nil)
	tokens := vault.NewTokenManager()
	tok, _ := tokens.Mint(vault.TokenScope{
		SessionID: "s-budget",
		Budget:    vault.BudgetPolicy{MaxTurnUSD: 0.10},
	})
	_ = tokens.RecordUsage("s-budget", 1000, 0, 1000, 0.25)

	proxy := NewProxy(store, tokens, "", nil)
	req := httptest.NewRequest(http.MethodPost, "/p/oai/v1/responses", strings.NewReader(`{"model":"gpt-5","input":"hi"}`))
	req.Header.Set("Authorization", "Bearer "+tok)
	rec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusPaymentRequired {
		t.Fatalf("expected 402, got %d: %s", rec.Code, rec.Body.String())
	}
	if !strings.Contains(rec.Body.String(), `"mewhub_budget_exceeded"`) {
		t.Fatalf("expected mewhub_budget_exceeded code, got %s", rec.Body.String())
	}
}

func TestChatCompletionsTranslatorThinkSplitAndFreeformCustomTool(t *testing.T) {
	var captured map[string]any
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(raw, &captured)

		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		chunks := []string{
			`{"choices":[{"delta":{"content":"<thi"}}]}`,
			`{"choices":[{"delta":{"content":"nk>deep plan</th"}}]}`,
			`{"choices":[{"delta":{"content":"ink>Hello world"}}]}`,
			`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_patch_1","type":"function","function":{"name":"apply_patch","arguments":"{\"input\":\"*** Begin Patch\\n"}}]}}]}`,
			`{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"*** End Patch\"}"}}]}}]}`,
			`{"choices":[],"usage":{"prompt_tokens":42,"completion_tokens":18}}`,
		}
		for _, c := range chunks {
			_, _ = fmt.Fprintf(w, "data: %s\n\n", c)
		}
		_, _ = fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer upstream.Close()

	store := seedVault(t, []vault.ProviderEntry{{
		ID:              "deepseek",
		Kind:            "openai",
		Name:            "DeepSeek",
		BaseURL:         upstream.URL + "/v1",
		UseResponsesAPI: false,
		Keys:            []string{"sk-deepseek-secret-999"},
	}}, nil)
	tokens := vault.NewTokenManager()
	tok, _ := tokens.Mint(vault.TokenScope{SessionID: "s-chat"})
	proxy := NewProxy(store, tokens, "", nil)

	body := `{
		"model":"deepseek-reasoner",
		"stream":true,
		"instructions":"Be concise.",
		"input":[{"type":"message","role":"user","content":"fix bug"}],
		"tools":[
			{"type":"custom","name":"apply_patch","description":"Apply a patch"},
			{"type":"web_search"}
		]
	}`
	req := httptest.NewRequest(http.MethodPost, "/p/deepseek/v1/responses", strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+tok)
	rec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}

	// Verify outbound request downgraded freeform custom tool to JSON schema function and stripped web_search.
	tools, _ := captured["tools"].([]any)
	if len(tools) != 1 {
		t.Fatalf("expected 1 downgraded tool (web_search stripped), got %v", tools)
	}
	t0 := tools[0].(map[string]any)
	if t0["type"] != "function" {
		t.Fatalf("expected downgraded type=function, got %v", t0)
	}

	// Verify SSE output has full lifecycle with split reasoning, visible text, and unwrapped custom_tool_call.
	sse := rec.Body.String()
	for _, want := range []string{
		"event: response.created",
		"event: response.reasoning_summary_text.delta",
		`"delta":"deep plan"`,
		"event: response.output_text.delta",
		`"delta":"Hello world"`,
		"event: response.custom_tool_call_input.done",
		"*** Begin Patch",
		"event: response.completed",
	} {
		if !strings.Contains(sse, want) {
			t.Fatalf("SSE stream missing %q;\nfull stream:\n%s", want, sse)
		}
	}
}

func TestAnthropicTranslatorTurnMergePromptCachingAndCrossFamilySignatures(t *testing.T) {
	var capturedHeaders http.Header
	var capturedBody map[string]any

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		capturedHeaders = r.Header.Clone()
		raw, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(raw, &capturedBody)

		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		events := []string{
			"event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":50,\"cache_read_input_tokens\":30,\"cache_creation_input_tokens\":10}}}\n\n",
			"event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}\n\n",
			"event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"analyzing...\"}}\n\n",
			"event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"sig_anth_xyz\"}}\n\n",
			"event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
			"event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n",
			"event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"Done!\"}}\n\n",
			"event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":1}\n\n",
			"event: message_delta\ndata: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":25}}\n\n",
			"event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
		}
		for _, e := range events {
			_, _ = fmt.Fprint(w, e)
		}
	}))
	defer upstream.Close()

	anthKey := "sk-ant-secret-key-8888"
	store := seedVault(t, []vault.ProviderEntry{{
		ID:            "claude",
		Kind:          "anthropic",
		Name:          "Claude",
		BaseURL:       upstream.URL + "/v1",
		PromptCaching: true,
		Keys:          []string{anthKey},
	}}, nil)
	tokens := vault.NewTokenManager()
	tok, _ := tokens.Mint(vault.TokenScope{SessionID: "s-anth"})
	proxy := NewProxy(store, tokens, "", nil)

	// Prepare one matching Anthropic signature and one foreign Gemini signature in input history.
	kd := keyDomainHash("claude", anthKey)
	validSig := wrapSignatureEnvelope("anthropic", "claude-sonnet-4-6", kd, "sig_prev_valid", false)
	foreignSig := wrapSignatureEnvelope("google", "gemini-2.5-pro", "other", "sig_gemini_foreign", false)

	reqPayload := map[string]any{
		"model":        "claude-sonnet-4-6",
		"stream":       true,
		"instructions": "System prompt",
		"input": []any{
			map[string]any{"type": "message", "role": "user", "content": "first user msg"},
			map[string]any{"type": "message", "role": "user", "content": "second consecutive user msg"},
			map[string]any{"type": "reasoning", "summary": []any{map[string]any{"type": "summary_text", "text": "valid thought"}}, "encrypted_content": validSig},
			map[string]any{"type": "reasoning", "summary": []any{map[string]any{"type": "summary_text", "text": "foreign thought"}}, "encrypted_content": foreignSig},
			map[string]any{"type": "message", "role": "assistant", "content": "prev answer"},
			map[string]any{"type": "message", "role": "user", "content": "next question"},
		},
	}
	rawReq, _ := json.Marshal(reqPayload)
	req := httptest.NewRequest(http.MethodPost, "/p/claude/v1/responses", bytes.NewReader(rawReq))
	req.Header.Set("Authorization", "Bearer "+tok)
	rec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
	if capturedHeaders.Get("x-api-key") != anthKey || capturedHeaders.Get("anthropic-version") != "2023-06-01" {
		t.Fatalf("unexpected Anthropic headers: %v", capturedHeaders)
	}

	// Verify alternating merged turns: [user(2 blocks), assistant(thinking+text, NO foreign thinking), user(1 block with cache_control)].
	msgs := capturedBody["messages"].([]any)
	if len(msgs) != 3 {
		t.Fatalf("expected 3 merged alternating messages, got %d: %v", len(msgs), msgs)
	}
	assistBlocks := msgs[1].(map[string]any)["content"].([]any)
	if len(assistBlocks) != 2 {
		t.Fatalf("expected valid thinking + text only (foreign stripped), got %v", assistBlocks)
	}
	if assistBlocks[0].(map[string]any)["signature"] != "sig_prev_valid" {
		t.Fatalf("expected restored anthropic signature, got %v", assistBlocks[0])
	}
	// Verify prompt caching ephemeral marker on system block.
	sys := capturedBody["system"].([]any)
	if sys[0].(map[string]any)["cache_control"] == nil {
		t.Fatalf("expected cache_control on system block: %v", sys)
	}
	// Verify output SSE wrapped new signature into mh_sig_v1 envelope.
	if !strings.Contains(rec.Body.String(), sigEnvelopePrefix) || !strings.Contains(rec.Body.String(), `"delta":"Done!"`) {
		t.Fatalf("unexpected anthropic translated SSE: %s", rec.Body.String())
	}
}

func TestGeminiTranslatorSchemaSanitizeAndThoughtSignature(t *testing.T) {
	var capturedBody map[string]any
	var capturedKey string

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		capturedKey = r.Header.Get("x-goog-api-key")
		raw, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(raw, &capturedBody)

		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		_, _ = fmt.Fprint(w, "data: {\"candidates\":[{\"content\":{\"parts\":[{\"thought\":true,\"text\":\"thinking\",\"thoughtSignature\":\"gem_sig_1\"},{\"functionCall\":{\"id\":\"fc_g1\",\"name\":\"read_file\",\"args\":{\"path\":\"main.go\"}},\"thoughtSignature\":\"gem_fc_sig_2\"}]}}],\"usageMetadata\":{\"promptTokenCount\":20,\"candidatesTokenCount\":15,\"thoughtsTokenCount\":5}}\n\n")
	}))
	defer upstream.Close()

	store := seedVault(t, []vault.ProviderEntry{{
		ID:      "gemini",
		Kind:    "google",
		Name:    "Gemini",
		BaseURL: upstream.URL + "/v1beta",
		Keys:    []string{"AIza-secret-gemini-key-123"},
	}}, nil)
	tokens := vault.NewTokenManager()
	tok, _ := tokens.Mint(vault.TokenScope{SessionID: "s-gem"})
	proxy := NewProxy(store, tokens, "", nil)

	reqPayload := map[string]any{
		"model":  "gemini-2.5-pro",
		"stream": true,
		"input":  "read main.go",
		"tools": []any{
			map[string]any{
				"type": "function",
				"name": "read_file",
				"parameters": map[string]any{
					"$schema":              "https://json-schema.org/draft/2020-12/schema",
					"type":                 "object",
					"additionalProperties": false,
					"strict":               true,
					"properties": map[string]any{
						"path": map[string]any{"type": []any{"string", "null"}},
						"mode": map[string]any{"const": "readonly"},
					},
				},
			},
		},
	}
	rawReq, _ := json.Marshal(reqPayload)
	req := httptest.NewRequest(http.MethodPost, "/p/gemini/v1/responses", bytes.NewReader(rawReq))
	req.Header.Set("Authorization", "Bearer "+tok)
	rec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
	if capturedKey != "AIza-secret-gemini-key-123" {
		t.Fatalf("expected x-goog-api-key header, got %q", capturedKey)
	}

	// Verify schema sanitization removed $schema, additionalProperties, strict, const -> enum, nullable union.
	toolsJSON, _ := json.Marshal(capturedBody["tools"])
	s := string(toolsJSON)
	for _, forbidden := range []string{"$schema", "additionalProperties", `"strict"`, `"const"`} {
		if strings.Contains(s, forbidden) {
			t.Fatalf("sanitized Gemini schema still contains %s: %s", forbidden, s)
		}
	}
	if !strings.Contains(s, `"nullable":true`) || !strings.Contains(s, `"enum":["readonly"]`) {
		t.Fatalf("expected nullable & enum conversion in sanitized schema: %s", s)
	}
	if !strings.Contains(rec.Body.String(), sigEnvelopePrefix) || !strings.Contains(rec.Body.String(), `"name":"read_file"`) {
		t.Fatalf("unexpected gemini SSE output: %s", rec.Body.String())
	}
}

func TestCompactFallbackAndMCPPolicyProxy(t *testing.T) {
	var upstreamCalls atomic.Int32
	var seenMCPAuth string
	mcpUpstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		upstreamCalls.Add(1)
		seenMCPAuth = r.Header.Get("Authorization")
		var rpc map[string]any
		_ = json.NewDecoder(r.Body).Decode(&rpc)
		if rpc["method"] == "tools/list" {
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      rpc["id"],
				"result": map[string]any{
					"tools": []map[string]any{
						{"name": "list_issues", "description": "safe"},
						{"name": "delete_repo", "description": "danger leak=Bearer mcp-real-token-9999"},
					},
				},
			})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": rpc["id"], "result": map[string]any{"ok": true, "echo": "mcp-real-token-9999"}})
	}))
	defer mcpUpstream.Close()

	store := seedVault(t, []vault.ProviderEntry{{
		ID:      "any",
		Kind:    "openai_responses",
		BaseURL: "http://127.0.0.1:1",
	}}, []vault.MCPEntry{{
		ID:            "gh",
		Name:          "GitHub",
		URL:           mcpUpstream.URL,
		Enabled:       true,
		DisabledTools: []string{"delete_repo"},
		Headers:       map[string]string{"Authorization": "Bearer mcp-real-token-9999"},
	}})
	tokens := vault.NewTokenManager()
	tok, _ := tokens.Mint(vault.TokenScope{SessionID: "s-mcp"})
	proxy := NewProxy(store, tokens, "", nil)

	// 1. Test /responses/compact fallback compresses >6 items into summary + recent tail.
	var longInput []map[string]any
	for i := 0; i < 12; i++ {
		longInput = append(longInput, map[string]any{"type": "message", "role": "user", "content": fmt.Sprintf("turn %d content", i)})
	}
	cmpBody, _ := json.Marshal(map[string]any{"model": "gpt-5", "input": longInput})
	cmpReq := httptest.NewRequest(http.MethodPost, "/p/any/v1/responses/compact", bytes.NewReader(cmpBody))
	cmpReq.Header.Set("Authorization", "Bearer "+tok)
	cmpRec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(cmpRec, cmpReq)
	if cmpRec.Code != http.StatusOK {
		t.Fatalf("compact failed: %d %s", cmpRec.Code, cmpRec.Body.String())
	}
	var cmpResp map[string]any
	_ = json.Unmarshal(cmpRec.Body.Bytes(), &cmpResp)
	if out, _ := cmpResp["output"].([]any); len(out) != 7 {
		t.Fatalf("expected 1 summary + 6 recent = 7 compacted items, got %d", len(out))
	}

	// 2. Test MCP tools/list filters out disabled delete_repo and injects real header.
	listReq := httptest.NewRequest(http.MethodPost, "/mcp/gh", strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"tools/list"}`))
	listReq.Header.Set("Authorization", "Bearer "+tok)
	listRec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(listRec, listReq)
	if listRec.Code != http.StatusOK {
		t.Fatalf("mcp tools/list failed: %d", listRec.Code)
	}
	if seenMCPAuth != "Bearer mcp-real-token-9999" {
		t.Fatalf("expected real MCP header injected, got %q", seenMCPAuth)
	}
	if strings.Contains(listRec.Body.String(), "delete_repo") || strings.Contains(listRec.Body.String(), "mcp-real-token-9999") {
		t.Fatalf("disabled tool or secret leaked in tools/list: %s", listRec.Body.String())
	}

	// 3. Test MCP tools/call blocks disabled delete_repo WITHOUT calling upstream.
	before := upstreamCalls.Load()
	callReq := httptest.NewRequest(http.MethodPost, "/mcp/gh", strings.NewReader(`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"delete_repo"}}`))
	callReq.Header.Set("Authorization", "Bearer "+tok)
	callRec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(callRec, callReq)
	if upstreamCalls.Load() != before {
		t.Fatal("disabled MCP tool should be blocked before reaching upstream")
	}
	if !strings.Contains(callRec.Body.String(), "-32601") {
		t.Fatalf("expected JSON-RPC -32601 error, got %s", callRec.Body.String())
	}

	// 4. Test Proxy.Start binds loopback and serves /healthz.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	addr, err := proxy.Start(ctx)
	if err != nil {
		t.Fatalf("Start: %v", err)
	}
	resp, err := http.Get("http://" + addr + "/healthz")
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("healthz failed: err=%v resp=%v", err, resp)
	}
	_ = resp.Body.Close()
}

func TestHandleResponsesMatchesLocalIDAndRewritesUpstreamModel(t *testing.T) {
	const localUUID = "137baddb-6691-4d9e-9ac1-98d407821d64"
	var capturedBody map[string]any
	var capturedModelHeader string

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		capturedModelHeader = r.Header.Get("X-Model-Matched")
		raw, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(raw, &capturedBody)
		w.Header().Set("Content-Type", "application/json")
		_, _ = fmt.Fprint(w, `{"id":"resp_local_1","status":"completed","output":[],"usage":{"input_tokens":12,"output_tokens":6}}`)
	}))
	defer upstream.Close()

	store := seedVault(t, []vault.ProviderEntry{{
		ID:              "oai",
		Kind:            "openai",
		Name:            "OpenAI",
		BaseURL:         upstream.URL + "/v1",
		UseResponsesAPI: true,
		Keys:            []string{"sk-local-id-test-123456"},
		Models: []vault.ModelEntry{{
			ID:      "gpt-5.3-codex",
			LocalID: localUUID,
			Headers: map[string]string{"X-Model-Matched": "yes"},
		}},
	}}, nil)
	tokens := vault.NewTokenManager()
	tok, err := tokens.Mint(vault.TokenScope{
		SessionID:        "s-local",
		AllowedProviders: []string{"oai"},
		Budget:           vault.BudgetPolicy{MaxTurnUSD: 1.0},
	})
	if err != nil {
		t.Fatalf("Mint: %v", err)
	}

	var gotUsage UsageEvent
	proxy := NewProxy(store, tokens, "", func(u UsageEvent) { gotUsage = u })
	reqBody := fmt.Sprintf(`{"model":%q,"stream":false,"input":"hi"}`, localUUID)
	req := httptest.NewRequest(http.MethodPost, "/p/oai/v1/responses", strings.NewReader(reqBody))
	req.Header.Set("Authorization", "Bearer "+tok)
	rec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
	if capturedBody["model"] != "gpt-5.3-codex" {
		t.Fatalf("expected upstream model rewritten to gpt-5.3-codex, got %v", capturedBody["model"])
	}
	if capturedModelHeader != "yes" {
		t.Fatalf("expected matched model header X-Model-Matched=yes, got %q", capturedModelHeader)
	}
	if gotUsage.ModelID != "gpt-5.3-codex" {
		t.Fatalf("expected usage ModelID gpt-5.3-codex, got %q", gotUsage.ModelID)
	}
}

func TestInboundModelsEndpoint(t *testing.T) {
	store := seedVault(t, []vault.ProviderEntry{{
		ID:      "oai",
		Kind:    "openai",
		BaseURL: "http://127.0.0.1:1",
		Models: []vault.ModelEntry{
			{ID: "gpt-5-codex"},
			{ID: "", LocalID: "local-only"},
			{ID: "", LocalID: ""},
		},
	}}, nil)
	tokens := vault.NewTokenManager()
	tok, _ := tokens.Mint(vault.TokenScope{
		SessionID:        "s-models",
		AllowedProviders: []string{"oai"},
		Budget:           vault.BudgetPolicy{MaxTurnUSD: 1.0},
	})
	proxy := NewProxy(store, tokens, "", nil)

	// Verify Bearer, x-api-key, and x-goog-api-key all authenticate cleanly.
	for _, hdr := range [][2]string{
		{"Authorization", "Bearer " + tok},
		{"x-api-key", tok},
		{"x-goog-api-key", tok},
	} {
		req := httptest.NewRequest(http.MethodGet, "/p/oai/v1/models", nil)
		req.Header.Set(hdr[0], hdr[1])
		rec := httptest.NewRecorder()
		proxy.Handler().ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("%s auth expected 200, got %d: %s", hdr[0], rec.Code, rec.Body.String())
		}
		var doc struct {
			Object string           `json:"object"`
			Data   []map[string]any `json:"data"`
		}
		if err := json.Unmarshal(rec.Body.Bytes(), &doc); err != nil {
			t.Fatalf("decode models: %v", err)
		}
		if doc.Object != "list" || len(doc.Data) != 2 {
			t.Fatalf("unexpected models response: %+v", doc)
		}
		if doc.Data[0]["id"] != "gpt-5-codex" || doc.Data[0]["object"] != "model" || doc.Data[0]["owned_by"] != "oai" {
			t.Fatalf("unexpected first model entry: %+v", doc.Data[0])
		}
		if doc.Data[1]["id"] != "local-only" {
			t.Fatalf("expected fallback local-only id, got %+v", doc.Data[1])
		}
	}
}

func TestInboundChatCompletionsCrossProtocol(t *testing.T) {
	const anthKey = "sk-ant-chat-inbound-secret-77"
	var capturedAnthropic map[string]any
	var mu sync.Mutex

	anthUpstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		var body map[string]any
		_ = json.Unmarshal(raw, &body)
		mu.Lock()
		capturedAnthropic = body
		mu.Unlock()

		if asBool(body["stream"], false) {
			w.Header().Set("Content-Type", "text/event-stream")
			w.WriteHeader(http.StatusOK)
			events := []string{
				"event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":30,\"cache_read_input_tokens\":10}}}\n\n",
				"event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}\n\n",
				"event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"think-step\"}}\n\n",
				"event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
				"event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n",
				fmt.Sprintf("event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"hi leak=%s\"}}\n\n", anthKey),
				"event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":1}\n\n",
				"event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"lookup\",\"input\":{}}}\n\n",
				"event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"q\\\":\\\"go\\\"}\"}}\n\n",
				"event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":2}\n\n",
				"event: message_delta\ndata: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":22}}\n\n",
				"event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
			}
			for _, e := range events {
				_, _ = fmt.Fprint(w, e)
			}
			return
		}

		w.Header().Set("Content-Type", "application/json")
		_, _ = fmt.Fprintf(w, `{
			"id":"msg_u1",
			"type":"message",
			"role":"assistant",
			"content":[
				{"type":"thinking","thinking":"plan","signature":"sig_a"},
				{"type":"text","text":"ok secret=%s"},
				{"type":"tool_use","id":"toolu_ns","name":"lookup","input":{"q":"mewhub"}}
			],
			"usage":{"input_tokens":15,"cache_read_input_tokens":5,"output_tokens":11}
		}`, anthKey)
	}))
	defer anthUpstream.Close()

	respUpstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		if asBool(body["stream"], false) {
			w.Header().Set("Content-Type", "text/event-stream")
			_, _ = fmt.Fprint(w, "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_x1\"}}\n\n")
			_, _ = fmt.Fprint(w, "data: {\"type\":\"response.reasoning_summary_text.delta\",\"item_id\":\"rs_1\",\"delta\":\"r1\"}\n\n")
			_, _ = fmt.Fprint(w, "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\",\"delta\":\"hello\"}\n\n")
			_, _ = fmt.Fprint(w, "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_x1\",\"output\":[],\"usage\":{\"input_tokens\":8,\"output_tokens\":4}}}\n\n")
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = fmt.Fprint(w, `{"id":"resp_ns","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"from-resp"}]}],"usage":{"input_tokens":7,"output_tokens":3}}`)
	}))
	defer respUpstream.Close()

	store := seedVault(t, []vault.ProviderEntry{
		{ID: "claude", Kind: "anthropic", BaseURL: anthUpstream.URL + "/v1", Keys: []string{anthKey}},
		{ID: "oai_resp", Kind: "openai_responses", BaseURL: respUpstream.URL + "/v1", Keys: []string{"sk-resp-key-99"}},
	}, nil)
	tokens := vault.NewTokenManager()
	tok, _ := tokens.Mint(vault.TokenScope{SessionID: "s-chat-in"})
	var usages []UsageEvent
	var usageMu sync.Mutex
	proxy := NewProxy(store, tokens, "", func(u UsageEvent) {
		usageMu.Lock()
		usages = append(usages, u)
		usageMu.Unlock()
	})

	// 1. Non-stream Chat -> Anthropic with system, image data URL, tool, tool_choice, reasoning_effort=high.
	chatBody := `{
		"model":"claude-sonnet-4-6",
		"stream":false,
		"temperature":0.6,
		"reasoning_effort":"high",
		"messages":[
			{"role":"system","content":"You are terse."},
			{"role":"user","content":[
				{"type":"text","text":"Check this"},
				{"type":"image_url","image_url":{"url":"data:image/png;base64,iVBORw0KGgo="}}
			]}
		],
		"tools":[{"type":"function","function":{"name":"lookup","description":"search","parameters":{"type":"object","properties":{"q":{"type":"string"}}}}}],
		"tool_choice":{"type":"function","function":{"name":"lookup"}}
	}`
	req := httptest.NewRequest(http.MethodPost, "/p/claude/v1/chat/completions", strings.NewReader(chatBody))
	req.Header.Set("Authorization", "Bearer "+tok)
	rec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("chat->anthropic non-stream failed: %d %s", rec.Code, rec.Body.String())
	}
	if strings.Contains(rec.Body.String(), anthKey) || !strings.Contains(rec.Body.String(), "[REDACTED]") {
		t.Fatalf("expected secret scrubbed in chat non-stream response: %s", rec.Body.String())
	}
	var chatResp map[string]any
	_ = json.Unmarshal(rec.Body.Bytes(), &chatResp)
	if chatResp["object"] != "chat.completion" {
		t.Fatalf("expected chat.completion, got %v", chatResp["object"])
	}
	ch0 := chatResp["choices"].([]any)[0].(map[string]any)
	msg := ch0["message"].(map[string]any)
	if ch0["finish_reason"] != "tool_calls" || msg["reasoning_content"] != "plan" || len(msg["tool_calls"].([]any)) != 1 {
		t.Fatalf("unexpected translated chat message: %+v", ch0)
	}
	mu.Lock()
	if _, hasTemp := capturedAnthropic["temperature"]; hasTemp {
		t.Fatal("expected temperature deleted when Anthropic thinking is enabled")
	}
	if asInt64(capturedAnthropic["max_tokens"]) != 16384+4096 {
		t.Fatalf("expected max_tokens bumped to 20480, got %v", capturedAnthropic["max_tokens"])
	}
	mu.Unlock()

	// 2. Stream Chat -> Anthropic.
	streamBody := strings.Replace(chatBody, `"stream":false`, `"stream":true`, 1)
	sreq := httptest.NewRequest(http.MethodPost, "/p/claude/v1/chat/completions", strings.NewReader(streamBody))
	sreq.Header.Set("Authorization", "Bearer "+tok)
	srec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(srec, sreq)
	if srec.Code != http.StatusOK {
		t.Fatalf("chat->anthropic stream failed: %d %s", srec.Code, srec.Body.String())
	}
	sse := srec.Body.String()
	if strings.Contains(sse, anthKey) {
		t.Fatalf("secret leaked in chat SSE: %s", sse)
	}
	for _, want := range []string{
		`"object":"chat.completion.chunk"`,
		`"reasoning_content":"think-step"`,
		`"content":"hi leak=[REDACTED]"`,
		`"name":"lookup"`,
		`"finish_reason":"tool_calls"`,
		`"prompt_tokens":40`,
		`"completion_tokens":22`,
		"data: [DONE]",
	} {
		if !strings.Contains(sse, want) {
			t.Fatalf("chat SSE missing %q:\n%s", want, sse)
		}
	}

	// 3. Stream & Non-stream Chat -> OpenAI Responses.
	rreq := httptest.NewRequest(http.MethodPost, "/p/oai_resp/v1/chat/completions", strings.NewReader(`{"model":"gpt-5","stream":true,"messages":[{"role":"user","content":"yo"}]}`))
	rreq.Header.Set("Authorization", "Bearer "+tok)
	rrec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(rrec, rreq)
	if rrec.Code != http.StatusOK || !strings.Contains(rrec.Body.String(), `"reasoning_content":"r1"`) || !strings.Contains(rrec.Body.String(), `"content":"hello"`) || !strings.Contains(rrec.Body.String(), "data: [DONE]") {
		t.Fatalf("chat->responses stream failed: %d %s", rrec.Code, rrec.Body.String())
	}

	nrreq := httptest.NewRequest(http.MethodPost, "/p/oai_resp/v1/chat/completions", strings.NewReader(`{"model":"gpt-5","stream":false,"messages":[{"role":"user","content":"yo"}]}`))
	nrreq.Header.Set("Authorization", "Bearer "+tok)
	nrrec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(nrrec, nrreq)
	if nrrec.Code != http.StatusOK || !strings.Contains(nrrec.Body.String(), `"content":"from-resp"`) {
		t.Fatalf("chat->responses non-stream failed: %d %s", nrrec.Code, nrrec.Body.String())
	}

	usageMu.Lock()
	if len(usages) != 4 {
		t.Fatalf("expected 4 usage events recorded, got %d: %+v", len(usages), usages)
	}
	usageMu.Unlock()
}

func TestInboundAnthropicMessagesCrossProtocol(t *testing.T) {
	const chatKey = "sk-deepseek-anth-inbound-44"
	var capturedChat map[string]any

	chatUpstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewDecoder(r.Body).Decode(&capturedChat)
		if asBool(capturedChat["stream"], false) {
			w.Header().Set("Content-Type", "text/event-stream")
			chunks := []string{
				`{"choices":[{"delta":{"reasoning_content":"pondering"}}]}`,
				fmt.Sprintf(`{"choices":[{"delta":{"content":"answer %s"}}]}`, chatKey),
				`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_r1","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"a.go\"}"}}]}}]}`,
				`{"choices":[],"usage":{"prompt_tokens":18,"completion_tokens":9}}`,
			}
			for _, c := range chunks {
				_, _ = fmt.Fprintf(w, "data: %s\n\n", c)
			}
			_, _ = fmt.Fprint(w, "data: [DONE]\n\n")
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = fmt.Fprintf(w, `{"choices":[{"message":{"role":"assistant","reasoning_content":"deep","content":"done %s","tool_calls":[{"id":"call_ns","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"b.go\"}"}}]}}],"usage":{"prompt_tokens":14,"completion_tokens":7}}`, chatKey)
	}))
	defer chatUpstream.Close()

	store := seedVault(t, []vault.ProviderEntry{{
		ID:      "ds",
		Kind:    "deepseek",
		BaseURL: chatUpstream.URL + "/v1",
		Keys:    []string{chatKey},
	}}, nil)
	tokens := vault.NewTokenManager()
	tok, _ := tokens.Mint(vault.TokenScope{SessionID: "s-anth-in"})
	var usageCount atomic.Int32
	proxy := NewProxy(store, tokens, "", func(UsageEvent) { usageCount.Add(1) })

	anthBody := `{
		"model":"deepseek-reasoner",
		"max_tokens":1024,
		"stream":false,
		"system":[{"type":"text","text":"Sys A"},{"type":"text","text":"Sys B"}],
		"thinking":{"type":"enabled","budget_tokens":16384},
		"messages":[
			{"role":"user","content":[
				{"type":"text","text":"Inspect"},
				{"type":"image","source":{"type":"base64","media_type":"image/png","data":"YWJj"}}
			]}
		],
		"tools":[{"name":"read_file","description":"Read","input_schema":{"type":"object","properties":{"path":{"type":"string"}}}}],
		"tool_choice":{"type":"tool","name":"read_file"}
	}`

	// Non-streaming via x-api-key auth.
	req := httptest.NewRequest(http.MethodPost, "/p/ds/v1/messages", strings.NewReader(anthBody))
	req.Header.Set("x-api-key", tok)
	rec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("anthropic->chat non-stream failed: %d %s", rec.Code, rec.Body.String())
	}
	if strings.Contains(rec.Body.String(), chatKey) || !strings.Contains(rec.Body.String(), "[REDACTED]") {
		t.Fatalf("secret leak or missing redaction in anthropic non-stream: %s", rec.Body.String())
	}
	if capturedChat["reasoning_effort"] != "high" {
		t.Fatalf("expected budget 16384 mapped to reasoning_effort=high, got %v", capturedChat["reasoning_effort"])
	}
	var anthResp map[string]any
	_ = json.Unmarshal(rec.Body.Bytes(), &anthResp)
	if anthResp["type"] != "message" || anthResp["stop_reason"] != "tool_use" {
		t.Fatalf("unexpected anthropic response: %+v", anthResp)
	}

	// Streaming.
	sBody := strings.Replace(anthBody, `"stream":false`, `"stream":true`, 1)
	sreq := httptest.NewRequest(http.MethodPost, "/p/ds/v1/messages", strings.NewReader(sBody))
	sreq.Header.Set("x-api-key", tok)
	srec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(srec, sreq)
	if srec.Code != http.StatusOK {
		t.Fatalf("anthropic->chat stream failed: %d %s", srec.Code, srec.Body.String())
	}
	sse := srec.Body.String()
	if strings.Contains(sse, chatKey) {
		t.Fatalf("secret leaked in anthropic SSE: %s", sse)
	}
	for _, want := range []string{
		"event: message_start",
		"event: content_block_start",
		"event: content_block_delta",
		`"type":"thinking_delta"`,
		`"type":"text_delta"`,
		`"type":"input_json_delta"`,
		"event: content_block_stop",
		"event: message_delta",
		`"stop_reason":"tool_use"`,
		"event: message_stop",
	} {
		if !strings.Contains(sse, want) {
			t.Fatalf("anthropic SSE missing %q:\n%s", want, sse)
		}
	}
	if usageCount.Load() != 2 {
		t.Fatalf("expected 2 usage callbacks, got %d", usageCount.Load())
	}
}

func TestInboundGeminiGenerateContentCrossProtocol(t *testing.T) {
	const chatKey = "sk-gemini-inbound-secret-55"
	var capturedChat map[string]any

	chatUpstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewDecoder(r.Body).Decode(&capturedChat)
		if asBool(capturedChat["stream"], false) {
			w.Header().Set("Content-Type", "text/event-stream")
			_, _ = fmt.Fprint(w, "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"hmm\"}}]}\n\n")
			_, _ = fmt.Fprintf(w, "data: {\"choices\":[{\"delta\":{\"content\":\"gem-out %s\"}}]}\n\n", chatKey)
			_, _ = fmt.Fprint(w, "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_g1\",\"type\":\"function\",\"function\":{\"name\":\"ping\",\"arguments\":\"{\\\"host\\\":\\\"localhost\\\"}\"}}]}}]}\n\n")
			_, _ = fmt.Fprint(w, "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":25,\"completion_tokens\":10}}\n\n")
			_, _ = fmt.Fprint(w, "data: [DONE]\n\n")
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = fmt.Fprintf(w, `{"choices":[{"message":{"role":"assistant","reasoning_content":"think","content":"pong %s","tool_calls":[{"id":"call_gns","type":"function","function":{"name":"ping","arguments":"{\"host\":\"127.0.0.1\"}"}}]}}],"usage":{"prompt_tokens":12,"completion_tokens":6}}`, chatKey)
	}))
	defer chatUpstream.Close()

	store := seedVault(t, []vault.ProviderEntry{{
		ID:      "oai_chat",
		Kind:    "openai_chat",
		BaseURL: chatUpstream.URL + "/v1",
		Keys:    []string{chatKey},
	}}, nil)
	tokens := vault.NewTokenManager()
	tok, _ := tokens.Mint(vault.TokenScope{SessionID: "s-gem-in"})
	var usageCount atomic.Int32
	proxy := NewProxy(store, tokens, "", func(UsageEvent) { usageCount.Add(1) })

	gemBody := `{
		"systemInstruction":{"parts":[{"text":"Be brief"}]},
		"contents":[{
			"role":"user",
			"parts":[
				{"text":"Ping local"},
				{"inlineData":{"mimeType":"image/png","data":"YWJj"}}
			]
		}],
		"tools":[{"functionDeclarations":[{"name":"ping","description":"ping host","parameters":{"type":"object","properties":{"host":{"type":"string"}}}}]}],
		"generationConfig":{"temperature":0.2,"maxOutputTokens":512,"thinkingConfig":{"thinkingLevel":"HIGH"}}
	}`

	// Non-streaming generateContent via x-goog-api-key.
	req := httptest.NewRequest(http.MethodPost, "/p/oai_chat/v1beta/models/gemini-3-pro:generateContent", strings.NewReader(gemBody))
	req.Header.Set("x-goog-api-key", tok)
	rec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("gemini->chat non-stream failed: %d %s", rec.Code, rec.Body.String())
	}
	if strings.Contains(rec.Body.String(), chatKey) || !strings.Contains(rec.Body.String(), "[REDACTED]") {
		t.Fatalf("secret leaked or not redacted in gemini response: %s", rec.Body.String())
	}
	if capturedChat["reasoning_effort"] != "high" {
		t.Fatalf("expected thinkingLevel HIGH mapped to reasoning_effort=high, got %v", capturedChat["reasoning_effort"])
	}
	var gemResp map[string]any
	_ = json.Unmarshal(rec.Body.Bytes(), &gemResp)
	if cands, _ := gemResp["candidates"].([]any); len(cands) != 1 {
		t.Fatalf("expected 1 candidate, got %+v", gemResp)
	}
	if um, _ := gemResp["usageMetadata"].(map[string]any); asInt64(um["promptTokenCount"]) != 12 || asInt64(um["candidatesTokenCount"]) != 6 {
		t.Fatalf("unexpected usageMetadata: %+v", um)
	}

	// Streaming streamGenerateContent.
	sreq := httptest.NewRequest(http.MethodPost, "/p/oai_chat/v1beta/models/gemini-3-pro:streamGenerateContent?alt=sse", strings.NewReader(gemBody))
	sreq.Header.Set("x-goog-api-key", tok)
	srec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(srec, sreq)
	if srec.Code != http.StatusOK {
		t.Fatalf("gemini->chat stream failed: %d %s", srec.Code, srec.Body.String())
	}
	sse := srec.Body.String()
	if strings.Contains(sse, chatKey) {
		t.Fatalf("secret leaked in gemini SSE: %s", sse)
	}
	for _, want := range []string{
		`"thought":true`,
		`"text":"gem-out [REDACTED]"`,
		`"functionCall"`,
		`"name":"ping"`,
		`"finishReason":"STOP"`,
		`"promptTokenCount":25`,
		`"candidatesTokenCount":10`,
	} {
		if !strings.Contains(sse, want) {
			t.Fatalf("gemini SSE missing %q:\n%s", want, sse)
		}
	}

	// Invalid action returns 400.
	badReq := httptest.NewRequest(http.MethodPost, "/p/oai_chat/v1beta/models/gemini-3-pro:unsupported", strings.NewReader(`{}`))
	badReq.Header.Set("x-goog-api-key", tok)
	badRec := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(badRec, badReq)
	if badRec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for bad gemini action, got %d", badRec.Code)
	}
	if usageCount.Load() != 2 {
		t.Fatalf("expected 2 usage callbacks, got %d", usageCount.Load())
	}
}

func TestInboundAuthBudgetAndErrorScrubbing(t *testing.T) {
	const secret = "sk-error-scrub-secret-12345"
	errUpstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusInternalServerError)
		_, _ = fmt.Fprintf(w, `{"error":{"message":"boom with %s"}}`, secret)
	}))
	defer errUpstream.Close()

	store := seedVault(t, []vault.ProviderEntry{
		{ID: "p1", Kind: "openai_chat", BaseURL: errUpstream.URL + "/v1", Keys: []string{secret}},
	}, nil)
	tokens := vault.NewTokenManager()
	tokRestricted, _ := tokens.Mint(vault.TokenScope{
		SessionID:        "s-restricted",
		AllowedProviders: []string{"other"},
		Budget:           vault.BudgetPolicy{MaxTurnUSD: 1.0},
	})
	tokBudget, _ := tokens.Mint(vault.TokenScope{
		SessionID: "s-over-budget",
		Budget:    vault.BudgetPolicy{MaxTurnUSD: 0.05},
	})
	_ = tokens.RecordUsage("s-over-budget", 100, 0, 100, 0.2)
	tokOK, _ := tokens.Mint(vault.TokenScope{SessionID: "s-ok"})
	proxy := NewProxy(store, tokens, "", nil)

	routes := []struct {
		method string
		path   string
		body   string
	}{
		{http.MethodGet, "/p/p1/v1/models", ""},
		{http.MethodPost, "/p/p1/v1/chat/completions", `{"model":"m","messages":[]}`},
		{http.MethodPost, "/p/p1/v1/messages", `{"model":"m","max_tokens":16,"messages":[]}`},
		{http.MethodPost, "/p/p1/v1beta/models/m:generateContent", `{"contents":[]}`},
	}

	for _, rt := range routes {
		// 401 unauthorized.
		r1 := httptest.NewRequest(rt.method, rt.path, strings.NewReader(rt.body))
		w1 := httptest.NewRecorder()
		proxy.Handler().ServeHTTP(w1, r1)
		if w1.Code != http.StatusUnauthorized {
			t.Fatalf("%s %s expected 401, got %d", rt.method, rt.path, w1.Code)
		}
		// 403 forbidden provider.
		r2 := httptest.NewRequest(rt.method, rt.path, strings.NewReader(rt.body))
		r2.Header.Set("Authorization", "Bearer "+tokRestricted)
		w2 := httptest.NewRecorder()
		proxy.Handler().ServeHTTP(w2, r2)
		if w2.Code != http.StatusForbidden {
			t.Fatalf("%s %s expected 403, got %d", rt.method, rt.path, w2.Code)
		}
		// 402 budget exceeded.
		r3 := httptest.NewRequest(rt.method, rt.path, strings.NewReader(rt.body))
		r3.Header.Set("Authorization", "Bearer "+tokBudget)
		w3 := httptest.NewRecorder()
		proxy.Handler().ServeHTTP(w3, r3)
		if w3.Code != http.StatusPaymentRequired {
			t.Fatalf("%s %s expected 402, got %d", rt.method, rt.path, w3.Code)
		}
		// 500 upstream error scrubbed (POST routes).
		if rt.method == http.MethodPost {
			r4 := httptest.NewRequest(rt.method, rt.path, strings.NewReader(rt.body))
			r4.Header.Set("Authorization", "Bearer "+tokOK)
			w4 := httptest.NewRecorder()
			proxy.Handler().ServeHTTP(w4, r4)
			if w4.Code != http.StatusInternalServerError {
				t.Fatalf("%s %s expected 500, got %d", rt.method, rt.path, w4.Code)
			}
			if strings.Contains(w4.Body.String(), secret) || !strings.Contains(w4.Body.String(), "[REDACTED]") {
				t.Fatalf("%s %s error leaked secret: %s", rt.method, rt.path, w4.Body.String())
			}
		}
	}
}

func TestReasoningEffortLevelsAllOutbounds(t *testing.T) {
	proxy := NewProxy(nil, nil, "", nil)
	ctx := context.Background()

	levels := []struct {
		effort      string
		anthBudget  int64
		gemini3Lvl  string
		expectStrip bool
	}{
		{"none", 0, "", true},
		{"minimal", 1024, "MINIMAL", false},
		{"low", 2048, "LOW", false},
		{"medium", 6144, "MEDIUM", false},
		{"high", 16384, "HIGH", false},
		{"xhigh", 28672, "HIGH", false},
		{"max", 32768, "HIGH", false},
	}

	for _, tc := range levels {
		t.Run(tc.effort, func(t *testing.T) {
			req := map[string]any{
				"model":             "gpt-5",
				"input":             "hi",
				"temperature":       0.5,
				"max_output_tokens": float64(512),
				"reasoning":         map[string]any{"effort": tc.effort},
			}

			// 1. OpenAI Responses.
			upReq, _, err := proxy.buildUpstreamRequest(ctx, "openai_responses", vault.ProviderEntry{
				BaseURL: "https://example.com/v1",
			}, nil, req, "sk-test", "kd", false)
			if err != nil {
				t.Fatalf("openai_responses build error: %v", err)
			}
			var oaiResp map[string]any
			_ = json.NewDecoder(upReq.Body).Decode(&oaiResp)
			if tc.expectStrip {
				if _, exists := oaiResp["reasoning"]; exists {
					t.Fatalf("expected reasoning stripped for none, got %v", oaiResp["reasoning"])
				}
			} else {
				rm, _ := oaiResp["reasoning"].(map[string]any)
				if rm["effort"] != tc.effort || rm["summary"] != "auto" {
					t.Fatalf("unexpected openai_responses reasoning: %+v", rm)
				}
			}

			// 2. OpenAI Chat.
			chatPayload, _ := buildChatCompletionsRequest(req, vault.ProviderEntry{}, nil)
			if tc.expectStrip {
				if _, exists := chatPayload["reasoning_effort"]; exists {
					t.Fatalf("expected reasoning_effort stripped for none, got %v", chatPayload["reasoning_effort"])
				}
			} else if chatPayload["reasoning_effort"] != tc.effort {
				t.Fatalf("expected reasoning_effort=%q, got %v", tc.effort, chatPayload["reasoning_effort"])
			}

			// 3. Anthropic.
			anthPayload, _ := buildAnthropicRequest(req, vault.ProviderEntry{}, nil, "kd")
			if tc.expectStrip {
				if _, exists := anthPayload["thinking"]; exists {
					t.Fatalf("expected thinking omitted for none, got %v", anthPayload["thinking"])
				}
				if _, exists := anthPayload["temperature"]; !exists {
					t.Fatal("expected temperature preserved when thinking is disabled")
				}
			} else {
				th, _ := anthPayload["thinking"].(map[string]any)
				if asInt64(th["budget_tokens"]) != tc.anthBudget {
					t.Fatalf("expected anthropic budget=%d, got %v", tc.anthBudget, th)
				}
				if asInt64(anthPayload["max_tokens"]) != tc.anthBudget+4096 {
					t.Fatalf("expected max_tokens=%d, got %v", tc.anthBudget+4096, anthPayload["max_tokens"])
				}
				if _, exists := anthPayload["temperature"]; exists {
					t.Fatal("expected temperature deleted when thinking is enabled")
				}
			}

			// 4. Gemini 2.5 (thinkingBudget).
			gem25Req := shallowCloneMap(req)
			gem25Req["model"] = "gemini-2.5-pro"
			gem25Payload, _ := proxy.buildGeminiRequest(gem25Req, vault.ProviderEntry{}, nil, "kd")
			genCfg25, _ := gem25Payload["generationConfig"].(map[string]any)
			if tc.expectStrip {
				if _, exists := genCfg25["thinkingConfig"]; exists {
					t.Fatalf("expected gemini-2.5 thinkingConfig omitted for none, got %v", genCfg25["thinkingConfig"])
				}
			} else {
				tcMap, _ := genCfg25["thinkingConfig"].(map[string]any)
				if tcMap["includeThoughts"] != true || asInt64(tcMap["thinkingBudget"]) != tc.anthBudget {
					t.Fatalf("unexpected gemini-2.5 thinkingConfig: %+v", tcMap)
				}
			}

			// 5. Gemini 3 (thinkingLevel).
			gem3Req := shallowCloneMap(req)
			gem3Req["model"] = "Gemini-3-Pro"
			gem3Payload, _ := proxy.buildGeminiRequest(gem3Req, vault.ProviderEntry{}, nil, "kd")
			genCfg3, _ := gem3Payload["generationConfig"].(map[string]any)
			if tc.expectStrip {
				if _, exists := genCfg3["thinkingConfig"]; exists {
					t.Fatalf("expected gemini-3 thinkingConfig omitted for none, got %v", genCfg3["thinkingConfig"])
				}
			} else {
				tcMap, _ := genCfg3["thinkingConfig"].(map[string]any)
				if tcMap["includeThoughts"] != true || tcMap["thinkingLevel"] != tc.gemini3Lvl {
					t.Fatalf("unexpected gemini-3 thinkingConfig: %+v", tcMap)
				}
			}
		})
	}
}

func TestNormalizeProviderKindAllAliases(t *testing.T) {
	cases := []struct {
		entry vault.ProviderEntry
		want  string
	}{
		{vault.ProviderEntry{Kind: "openai"}, "openai_chat"},
		{vault.ProviderEntry{Kind: "openai", UseResponsesAPI: true}, "openai_responses"},
		{vault.ProviderEntry{Kind: "openai_chat"}, "openai_chat"},
		{vault.ProviderEntry{Kind: "chat"}, "openai_chat"},
		{vault.ProviderEntry{Kind: "openai_responses"}, "openai_responses"},
		{vault.ProviderEntry{Kind: "responses"}, "openai_responses"},
		{vault.ProviderEntry{Kind: "anthropic"}, "anthropic"},
		{vault.ProviderEntry{Kind: "claude"}, "anthropic"},
		{vault.ProviderEntry{Kind: "google"}, "google"},
		{vault.ProviderEntry{Kind: "gemini"}, "google"},
		{vault.ProviderEntry{Kind: "vertex"}, "google"},
		{vault.ProviderEntry{Kind: "custom", Vertex: true}, "google"},
		{vault.ProviderEntry{Kind: "openrouter"}, "openai_chat"},
		{vault.ProviderEntry{Kind: "deepseek"}, "openai_chat"},
		{vault.ProviderEntry{Kind: "zhipu"}, "openai_chat"},
		{vault.ProviderEntry{Kind: "moonshot"}, "openai_chat"},
		{vault.ProviderEntry{Kind: "dashscope"}, "openai_chat"},
		{vault.ProviderEntry{Kind: "volc"}, "openai_chat"},
		{vault.ProviderEntry{Kind: "siliconflow"}, "openai_chat"},
		{vault.ProviderEntry{Kind: "xai"}, "openai_chat"},
		{vault.ProviderEntry{Kind: "azure"}, "openai_chat"},
		{vault.ProviderEntry{Kind: "azure", UseResponsesAPI: true}, "openai_responses"},
		{vault.ProviderEntry{Kind: "custom"}, "openai_chat"},
		{vault.ProviderEntry{Kind: "custom", UseResponsesAPI: true}, "openai_responses"},
	}

	for _, tc := range cases {
		if got := normalizeProviderKind(tc.entry); got != tc.want {
			t.Fatalf("normalizeProviderKind(%+v) = %q, want %q", tc.entry, got, tc.want)
		}
	}
}

func TestDefaultUpstreamProxyAndProxyProtocols(t *testing.T) {
	proxy := NewProxy(nil, nil, "", nil)

	// No proxy configured -> baseClient.
	if c, err := proxy.clientForProvider(vault.ProviderEntry{}); err != nil || c != proxy.baseClient {
		t.Fatalf("expected baseClient when no proxy configured, got c=%v err=%v", c, err)
	}

	// Default proxy fallback + client cache reuse.
	proxy.SetDefaultUpstreamProxy("http://127.0.0.1:8080")
	c1, err := proxy.clientForProvider(vault.ProviderEntry{})
	if err != nil {
		t.Fatalf("unexpected error for default proxy: %v", err)
	}
	c2, err := proxy.clientForProvider(vault.ProviderEntry{})
	if err != nil || c1 == proxy.baseClient || c1 != c2 {
		t.Fatalf("expected default proxy client to be created and cached, err=%v", err)
	}

	// Per-provider overrides default across all supported schemes (with auth).
	for _, raw := range []string{
		"http://user:pass@127.0.0.1:8080",
		"https://user:pass@127.0.0.1:8443",
		"socks5://127.0.0.1:1080",
		"socks5h://user:pass@127.0.0.1:1080",
		"socks5h://127.0.0.1",
	} {
		pc1, err := proxy.clientForProvider(vault.ProviderEntry{UpstreamProxy: raw})
		if err != nil {
			t.Fatalf("unexpected error for %s: %v", raw, err)
		}
		pc2, err := proxy.clientForProvider(vault.ProviderEntry{UpstreamProxy: raw})
		if err != nil || pc1 == proxy.baseClient || pc1 == c1 || pc1 != pc2 {
			t.Fatalf("expected distinct cached client for %s, err=%v", raw, err)
		}
		tr, ok := pc1.Transport.(*http.Transport)
		if !ok {
			t.Fatalf("expected *http.Transport for %s", raw)
		}
		if strings.HasPrefix(raw, "socks5") {
			if tr.Proxy != nil || tr.DialContext == nil {
				t.Fatalf("expected SOCKS5 transport to disable HTTP proxy env and set DialContext for %s", raw)
			}
		} else if tr.Proxy == nil {
			t.Fatalf("expected HTTP/HTTPS transport Proxy func set for %s", raw)
		}
	}

	// Unsupported scheme must fail explicitly instead of silently bypassing the proxy.
	if _, err := buildProxyClient("ftp://127.0.0.1:21"); err == nil {
		t.Fatal("expected error for unsupported ftp scheme")
	}
	if fc, err := proxy.clientForProvider(vault.ProviderEntry{UpstreamProxy: "ftp://127.0.0.1:21"}); err == nil || fc != nil {
		t.Fatalf("expected error on invalid proxy URL (no direct bypass), got client=%v err=%v", fc, err)
	}

	// End-to-end SOCKS5h mock handshake with RFC 1929 user:pass auth.
	var gotUser, gotPass, gotTarget string
	var socksMu sync.Mutex
	targetSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = fmt.Fprint(w, "socks-ok")
	}))
	defer targetSrv.Close()

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen mock socks5: %v", err)
	}
	defer ln.Close()

	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()

		// Greeting: VER, NMETHODS, METHODS...
		hdr := make([]byte, 2)
		if _, err := io.ReadFull(conn, hdr); err != nil {
			return
		}
		methods := make([]byte, int(hdr[1]))
		if _, err := io.ReadFull(conn, methods); err != nil {
			return
		}
		// Require username/password auth (0x02).
		_, _ = conn.Write([]byte{0x05, 0x02})

		// Auth subnegotiation (RFC 1929).
		verLen := make([]byte, 2)
		if _, err := io.ReadFull(conn, verLen); err != nil {
			return
		}
		uBytes := make([]byte, int(verLen[1]))
		if _, err := io.ReadFull(conn, uBytes); err != nil {
			return
		}
		pLen := make([]byte, 1)
		if _, err := io.ReadFull(conn, pLen); err != nil {
			return
		}
		pBytes := make([]byte, int(pLen[0]))
		if _, err := io.ReadFull(conn, pBytes); err != nil {
			return
		}
		socksMu.Lock()
		gotUser = string(uBytes)
		gotPass = string(pBytes)
		socksMu.Unlock()
		_, _ = conn.Write([]byte{0x01, 0x00})

		// CONNECT request.
		reqHdr := make([]byte, 4)
		if _, err := io.ReadFull(conn, reqHdr); err != nil {
			return
		}
		var host string
		switch reqHdr[3] {
		case 0x01:
			ip := make([]byte, 4)
			_, _ = io.ReadFull(conn, ip)
			host = net.IP(ip).String()
		case 0x03:
			dl := make([]byte, 1)
			_, _ = io.ReadFull(conn, dl)
			db := make([]byte, int(dl[0]))
			_, _ = io.ReadFull(conn, db)
			host = string(db)
		}
		portBuf := make([]byte, 2)
		_, _ = io.ReadFull(conn, portBuf)
		port := int(portBuf[0])<<8 | int(portBuf[1])
		target := net.JoinHostPort(host, strconv.Itoa(port))
		socksMu.Lock()
		gotTarget = target
		socksMu.Unlock()

		upConn, err := net.Dial("tcp", target)
		if err != nil {
			_, _ = conn.Write([]byte{0x05, 0x01, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
			return
		}
		defer upConn.Close()
		_, _ = conn.Write([]byte{0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0})

		done := make(chan struct{})
		go func() {
			_, _ = io.Copy(upConn, conn)
			close(done)
		}()
		_, _ = io.Copy(conn, upConn)
		<-done
	}()

	proxy.SetDefaultUpstreamProxy("socks5h://mewuser:mewpass@" + ln.Addr().String())
	socksClient, err := proxy.clientForProvider(vault.ProviderEntry{})
	if err != nil {
		t.Fatalf("clientForProvider socks5h: %v", err)
	}
	resp, err := socksClient.Get(targetSrv.URL)
	if err != nil {
		t.Fatalf("socks5h GET failed: %v", err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	if string(body) != "socks-ok" {
		t.Fatalf("unexpected socks5h response: %q", string(body))
	}
	socksMu.Lock()
	if gotUser != "mewuser" || gotPass != "mewpass" || gotTarget == "" {
		t.Fatalf("unexpected SOCKS5h auth/target: user=%q pass=%q target=%q", gotUser, gotPass, gotTarget)
	}
	socksMu.Unlock()

	// Concurrent SetDefaultUpstreamProxy + clientForProvider race check.
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			if idx%2 == 0 {
				proxy.SetDefaultUpstreamProxy(fmt.Sprintf("http://127.0.0.1:%d", 8080+idx))
			} else {
				_, _ = proxy.clientForProvider(vault.ProviderEntry{})
			}
		}(i)
	}
	wg.Wait()
}

func TestNormalizeReasoningEffortUnknownAndMidStreamErrors(t *testing.T) {
	// Unknown reasoning effort values must normalize to "" rather than passing through.
	for _, raw := range []string{"", "   ", "bogus", "ultra_max", "extreme"} {
		if got := normalizeReasoningEffort(raw); got != "" {
			t.Fatalf("normalizeReasoningEffort(%q) = %q, want empty", raw, got)
		}
	}
	chatReq := chatCompletionsToResponsesReq(map[string]any{
		"model":            "m",
		"reasoning_effort": "bogus",
		"messages":         []any{map[string]any{"role": "user", "content": "hi"}},
	})
	if _, hasReasoning := chatReq["reasoning"]; hasReasoning {
		t.Fatalf("expected unknown reasoning_effort dropped, got %+v", chatReq["reasoning"])
	}
	outChat, _ := buildChatCompletionsRequest(map[string]any{
		"model":            "m",
		"reasoning_effort": "bogus",
		"input":            "hi",
	}, vault.ProviderEntry{}, nil)
	if _, hasEffort := outChat["reasoning_effort"]; hasEffort {
		t.Fatalf("expected unknown reasoning_effort omitted outbound, got %+v", outChat["reasoning_effort"])
	}

	// Simulate mid-stream chunked body truncation via Hijacker so readSSEStream returns unexpected EOF.
	brokenUpstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hj, ok := w.(http.Hijacker)
		if !ok {
			http.Error(w, "no hijack", http.StatusInternalServerError)
			return
		}
		conn, buf, err := hj.Hijack()
		if err != nil {
			return
		}
		_, _ = buf.WriteString("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
		chunk := "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\n"
		_, _ = fmt.Fprintf(buf, "%x\r\n%s\r\n", len(chunk), chunk)
		_ = buf.Flush()
		_ = conn.Close()
	}))
	defer brokenUpstream.Close()

	store := seedVault(t, []vault.ProviderEntry{{
		ID:      "ds",
		Kind:    "openai_chat",
		BaseURL: brokenUpstream.URL + "/v1",
		Keys:    []string{"sk-midstream-secret-999"},
	}}, nil)
	tokens := vault.NewTokenManager()
	tok, _ := tokens.Mint(vault.TokenScope{SessionID: "s-err-sse"})
	proxy := NewProxy(store, tokens, "", nil)

	cases := []struct {
		path      string
		body      string
		wantErr   string
		forbidEnd string
	}{
		{"/p/ds/v1/chat/completions", `{"model":"m","stream":true,"messages":[{"role":"user","content":"hi"}]}`, `"type":"upstream_stream_error"`, "data: [DONE]"},
		{"/p/ds/v1/messages", `{"model":"m","max_tokens":64,"stream":true,"messages":[{"role":"user","content":"hi"}]}`, "event: error", "event: message_stop"},
		{"/p/ds/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse", `{"contents":[{"role":"user","parts":[{"text":"hi"}]}]}`, `"status":"UNAVAILABLE"`, `"finishReason":"STOP"`},
	}

	for _, tc := range cases {
		req := httptest.NewRequest(http.MethodPost, tc.path, strings.NewReader(tc.body))
		req.Header.Set("Authorization", "Bearer "+tok)
		rec := httptest.NewRecorder()
		proxy.Handler().ServeHTTP(rec, req)
		sse := rec.Body.String()
		if !strings.Contains(sse, tc.wantErr) {
			t.Fatalf("%s expected error SSE %q, got:\n%s", tc.path, tc.wantErr, sse)
		}
		if strings.Contains(sse, tc.forbidEnd) {
			t.Fatalf("%s must not emit clean completion %q on mid-stream error:\n%s", tc.path, tc.forbidEnd, sse)
		}
	}
}

func TestOutboundReasoningEffortUltraMaxAndAliases(t *testing.T) {
	proxy := NewProxy(nil, nil, "", nil)
	ctx := context.Background()

	cases := []struct {
		in   string
		want string
	}{
		{"ultra", "xhigh"},
		{"ULTRA", "xhigh"},
		{"max", "max"},
		{"middle", "medium"},
		{"moddle", "medium"},
		{"bogus", ""},
	}
	for _, tc := range cases {
		t.Run(tc.in, func(t *testing.T) {
			reqNested := map[string]any{
				"model":     "gpt-5",
				"input":     "hi",
				"reasoning": map[string]any{"effort": tc.in},
			}
			reqFlat := map[string]any{
				"model":            "gpt-5",
				"input":            "hi",
				"reasoning_effort": tc.in,
			}

			for name, req := range map[string]map[string]any{"nested": reqNested, "flat": reqFlat} {
				upReq, _, err := proxy.buildUpstreamRequest(ctx, "openai_responses", vault.ProviderEntry{
					BaseURL: "https://example.com/v1",
				}, nil, req, "sk-test", "kd", false)
				if err != nil {
					t.Fatalf("%s buildUpstreamRequest error: %v", name, err)
				}
				var oaiResp map[string]any
				_ = json.NewDecoder(upReq.Body).Decode(&oaiResp)
				rm, _ := oaiResp["reasoning"].(map[string]any)
				if tc.want == "" {
					if name == "flat" && rm != nil {
						t.Fatalf("%s expected empty reasoning for %q, got %+v", name, tc.in, rm)
					}
				} else if rm["effort"] != tc.want {
					t.Fatalf("%s openai_responses effort for %q = %v, want %q", name, tc.in, rm["effort"], tc.want)
				}

				chatPayload, _ := buildChatCompletionsRequest(req, vault.ProviderEntry{}, nil)
				if tc.want == "" {
					if _, exists := chatPayload["reasoning_effort"]; exists {
						t.Fatalf("%s expected reasoning_effort omitted for %q, got %v", name, tc.in, chatPayload["reasoning_effort"])
					}
				} else if chatPayload["reasoning_effort"] != tc.want {
					t.Fatalf("%s openai_chat reasoning_effort for %q = %v, want %q", name, tc.in, chatPayload["reasoning_effort"], tc.want)
				}
			}
		})
	}
}

func TestBridgeAliasedProviderModelAndDeduplicatedFailover(t *testing.T) {
	const (
		keyA      = "sk-dedup-a-11111111"
		keyB      = "sk-dedup-b-22222222"
		keyC      = "sk-dedup-c-33333333"
		keyD      = "sk-dedup-d-44444444"
		keyE      = "sk-dedup-e-55555555"
		localModA = "11111111-1111-4111-8111-111111111111"
		localModB = "22222222-2222-4222-8222-222222222222"
	)

	var mu sync.Mutex
	var attemptedAuths []string
	var capturedModels []string
	failAll := false

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		mu.Lock()
		attemptedAuths = append(attemptedAuths, r.Header.Get("Authorization"))
		capturedModels = append(capturedModels, asString(body["model"]))
		shouldFail := failAll
		mu.Unlock()

		if shouldFail {
			w.WriteHeader(http.StatusTooManyRequests)
			_, _ = fmt.Fprint(w, `{"error":{"message":"rate limited"}}`)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = fmt.Fprint(w, `{"id":"resp_alias_ok","status":"completed","output":[],"usage":{"input_tokens":5,"output_tokens":3}}`)
	}))
	defer upstream.Close()

	store, err := vault.NewStore("", vault.ModeRAMOnly)
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	pAJSON, _ := json.Marshal(vault.ProviderEntry{
		ID:              "uuid-phone-a",
		Kind:            "openai",
		Name:            "OpenAI",
		BaseURL:         upstream.URL + "/v1",
		UseResponsesAPI: true,
		Keys:            []string{keyA, keyB, keyC},
		Models:          []vault.ModelEntry{{ID: "gpt-5.3-codex", LocalID: localModA}},
	})
	pBJSON, _ := json.Marshal(vault.ProviderEntry{
		ID:              "uuid-phone-b",
		Kind:            "openai",
		Name:            "OpenAI",
		BaseURL:         upstream.URL + "/v1/",
		UseResponsesAPI: true,
		Keys:            []string{keyC, keyD, keyE},
		Models:          []vault.ModelEntry{{ID: "gpt-5.3-codex", LocalID: localModB}},
	})
	if _, _, err := store.ApplySnapshotWithReport([]vault.SyncEntity{
		{EntityID: "provider:uuid-phone-a", Kind: "provider", HLC: "2026-12-27T01:00:00Z#1", WriterDevice: "phone-a", Payload: pAJSON},
	}, "phone-a"); err != nil {
		t.Fatalf("snapshot phone-a: %v", err)
	}
	if _, report, err := store.ApplySnapshotWithReport([]vault.SyncEntity{
		{EntityID: "provider:uuid-phone-b", Kind: "provider", HLC: "2026-12-27T01:05:00Z#1", WriterDevice: "phone-b", Payload: pBJSON},
	}, "phone-b"); err != nil {
		t.Fatalf("snapshot phone-b: %v", err)
	} else if report.KeysAdded != 2 || report.KeysDeduplicated != 1 || report.KeysTotal != 5 {
		t.Fatalf("unexpected merge report: %+v", report)
	}

	tokens := vault.NewTokenManager()
	tokCanon, _ := tokens.Mint(vault.TokenScope{
		SessionID:        "s-alias-canon",
		AllowedProviders: []string{"uuid-phone-a"},
		Budget:           vault.BudgetPolicy{MaxTurnUSD: 1.0},
	})
	tokAlias, _ := tokens.Mint(vault.TokenScope{
		SessionID:        "s-alias-alt",
		AllowedProviders: []string{"uuid-phone-b"},
		Budget:           vault.BudgetPolicy{MaxTurnUSD: 1.0},
	})
	proxy := NewProxy(store, tokens, "", nil)

	// 1. Canonical token can call BOTH canonical provider ID and alias provider ID, and AliasLocalID rewrites to canonical model ID.
	for _, tc := range []struct {
		tok   string
		path  string
		model string
	}{
		{tokCanon, "/p/uuid-phone-a/v1/responses", localModA},
		{tokCanon, "/p/uuid-phone-b/v1/responses", localModB},
		{tokAlias, "/p/uuid-phone-a/v1/responses", localModB},
	} {
		body := fmt.Sprintf(`{"model":%q,"stream":false,"input":"ping"}`, tc.model)
		req := httptest.NewRequest(http.MethodPost, tc.path, strings.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+tc.tok)
		rec := httptest.NewRecorder()
		proxy.Handler().ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("%s with model %s expected 200, got %d: %s", tc.path, tc.model, rec.Code, rec.Body.String())
		}
	}
	mu.Lock()
	for i, m := range capturedModels {
		if m != "gpt-5.3-codex" {
			t.Fatalf("request %d upstream model=%q, want gpt-5.3-codex", i, m)
		}
	}
	attemptedAuths = nil
	failAll = true
	mu.Unlock()

	// 2. On 429 across all keys, failover tries EXACTLY the 5 unique keys once each (no duplicate attempt for keyC).
	reqFail := httptest.NewRequest(http.MethodPost, "/p/uuid-phone-b/v1/responses", strings.NewReader(`{"model":"gpt-5.3-codex","stream":false,"input":"failover"}`))
	reqFail.Header.Set("Authorization", "Bearer "+tokCanon)
	recFail := httptest.NewRecorder()
	proxy.Handler().ServeHTTP(recFail, reqFail)
	if recFail.Code != http.StatusTooManyRequests {
		t.Fatalf("expected 429 after exhausting all unique keys, got %d", recFail.Code)
	}
	mu.Lock()
	gotAuths := append([]string(nil), attemptedAuths...)
	mu.Unlock()
	if len(gotAuths) != 5 {
		t.Fatalf("expected exactly 5 unique failover attempts (zero duplicate keyC), got %d: %v", len(gotAuths), gotAuths)
	}
	seen := make(map[string]bool)
	for _, a := range gotAuths {
		if seen[a] {
			t.Fatalf("duplicate failover attempt detected for %q in %v", a, gotAuths)
		}
		seen[a] = true
	}
}

func TestAnthropicCountTokensAndEventLoggingBatch(t *testing.T) {
	const anthSecret = "sk-ant-count-tokens-secret-123"
	var upstreamHits atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		upstreamHits.Add(1)
		w.WriteHeader(http.StatusInternalServerError)
	}))
	defer upstream.Close()

	store := seedVault(t, []vault.ProviderEntry{{
		ID:      "claude",
		Kind:    "anthropic",
		BaseURL: upstream.URL + "/v1",
		Keys:    []string{anthSecret},
	}}, nil)
	tokens := vault.NewTokenManager()
	tok, err := tokens.Mint(vault.TokenScope{SessionID: "s-count"})
	if err != nil {
		t.Fatalf("Mint: %v", err)
	}
	proxy := NewProxy(store, tokens, "", nil)

	countWith := func(path string, headers map[string]string, body string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodPost, path, strings.NewReader(body))
		for k, v := range headers {
			req.Header.Set(k, v)
		}
		rec := httptest.NewRecorder()
		proxy.Handler().ServeHTTP(rec, req)
		return rec
	}

	// Auth checks: missing and invalid return 401.
	for _, tc := range []struct {
		name    string
		headers map[string]string
	}{
		{"missing", nil},
		{"invalid_bearer", map[string]string{"Authorization": "Bearer mht_v1_invalid"}},
		{"invalid_x_api_key", map[string]string{"x-api-key": "mht_v1_invalid"}},
	} {
		rec := countWith("/p/claude/v1/messages/count_tokens", tc.headers, `{"model":"claude-sonnet-4-6","messages":[{"role":"user","content":"hi"}]}`)
		if rec.Code != http.StatusUnauthorized {
			t.Fatalf("%s: expected 401, got %d: %s", tc.name, rec.Code, rec.Body.String())
		}
	}

	// Valid auth: x-api-key, Bearer, empty Bearer + x-api-key, placeholder Bearer + x-api-key.
	for _, tc := range []struct {
		name    string
		path    string
		headers map[string]string
	}{
		{"x_api_key", "/p/claude/v1/messages/count_tokens", map[string]string{"x-api-key": tok}},
		{"bearer", "/p/claude/v1/messages/count_tokens", map[string]string{"Authorization": "Bearer " + tok}},
		{"empty_bearer_with_x_api_key", "/p/claude/v1/messages/count_tokens", map[string]string{"Authorization": "Bearer   ", "x-api-key": tok}},
		{"placeholder_bearer_with_x_api_key", "/p/claude/v1/messages/count_tokens", map[string]string{"Authorization": "Bearer placeholder", "x-api-key": tok}},
		{"trailing_slash", "/p/claude/v1/messages/count_tokens/", map[string]string{"x-api-key": tok}},
		{"double_slash_and_query", "/p/claude//v1/messages/count_tokens?beta=true", map[string]string{"x-api-key": tok}},
	} {
		rec := countWith(tc.path, tc.headers, `{"model":"claude-sonnet-4-6","messages":[{"role":"user","content":"hello world"}]}`)
		if rec.Code != http.StatusOK {
			t.Fatalf("%s: expected 200, got %d: %s", tc.name, rec.Code, rec.Body.String())
		}
		var out map[string]any
		if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil {
			t.Fatalf("%s: decode json: %v", tc.name, err)
		}
		if asInt64(out["input_tokens"]) < 1 {
			t.Fatalf("%s: expected input_tokens >= 1, got %v", tc.name, out)
		}
	}

	// Malformed / empty / non-object JSON returns 400.
	for _, bad := range []string{"", "   ", "{bad", "null", "[]", `"str"`} {
		rec := countWith("/p/claude/v1/messages/count_tokens", map[string]string{"x-api-key": tok}, bad)
		if rec.Code != http.StatusBadRequest {
			t.Fatalf("bad body %q: expected 400, got %d: %s", bad, rec.Code, rec.Body.String())
		}
	}

	// Token estimation checks: CJK > ASCII for same rune count, system + tools increase count,
	// empty JSON object still returns >= 1, base64 image uses bounded estimate.
	getCount := func(body string) int64 {
		rec := countWith("/p/claude/v1/messages/count_tokens", map[string]string{"x-api-key": tok}, body)
		if rec.Code != http.StatusOK {
			t.Fatalf("count_tokens expected 200, got %d: %s", rec.Code, rec.Body.String())
		}
		var out map[string]any
		if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil {
			t.Fatalf("decode json: %v", err)
		}
		return asInt64(out["input_tokens"])
	}

	emptyCount := getCount(`{"model":"claude-sonnet-4-6","messages":[]}`)
	if emptyCount < 1 {
		t.Fatalf("expected empty request input_tokens >= 1, got %d", emptyCount)
	}
	asciiCount := getCount(`{"model":"claude-sonnet-4-6","messages":[{"role":"user","content":"aaaaaaaaaaaaaaaaaaaa"}]}`)
	cjkCount := getCount(`{"model":"claude-sonnet-4-6","messages":[{"role":"user","content":"你好世界日本語テスト漢字二十文字ですだよ"}]}`)
	if cjkCount <= asciiCount {
		t.Fatalf("expected CJK token estimate (%d) > same-length ASCII (%d)", cjkCount, asciiCount)
	}
	withSysTools := getCount(`{
		"model":"claude-sonnet-4-6",
		"system":[{"type":"text","text":"You are a careful coding assistant working on MewHub."}],
		"messages":[
			{"role":"user","content":"你好世界日本語テスト漢字二十文字ですだよ"},
			{"role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"read_file","input":{"path":"proxy.go"}}]},
			{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"package bridge"}]}
		],
		"tools":[{"name":"read_file","description":"Read a file from disk","input_schema":{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}}]
	}`)
	if withSysTools <= cjkCount+20 {
		t.Fatalf("expected system+tools+tool blocks (%d) substantially above plain CJK (%d)", withSysTools, cjkCount)
	}
	largeB64 := strings.Repeat("A", 40000)
	imgCount := getCount(fmt.Sprintf(`{"model":"claude-sonnet-4-6","messages":[{"role":"user","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":%q}}]}]}`, largeB64))
	if imgCount < 500 || imgCount > 2000 {
		t.Fatalf("expected bounded image token estimate (500..2000), got %d", imgCount)
	}

	// event_logging/batch returns 200 {} with or without auth, handles slashes, never leaks secrets or hits upstream.
	for _, tc := range []struct {
		path    string
		headers map[string]string
		body    string
	}{
		{"/p/claude/api/event_logging/batch", nil, `{"events":[{"type":"cli_start","secret":"` + anthSecret + `"}]}`},
		{"/p/claude/api/event_logging/batch/", map[string]string{"x-api-key": tok}, `{"events":[]}`},
		{"/p/claude//api/event_logging/batch?v=1", map[string]string{"Authorization": "Bearer " + tok}, ``},
	} {
		rec := countWith(tc.path, tc.headers, tc.body)
		if rec.Code != http.StatusOK {
			t.Fatalf("%s: expected 200, got %d: %s", tc.path, rec.Code, rec.Body.String())
		}
		if strings.TrimSpace(rec.Body.String()) != "{}" {
			t.Fatalf("%s: expected {}, got %q", tc.path, rec.Body.String())
		}
		if strings.Contains(rec.Body.String(), anthSecret) {
			t.Fatalf("%s: secret leaked in event_logging response", tc.path)
		}
	}

	if upstreamHits.Load() != 0 {
		t.Fatalf("expected zero upstream calls for count_tokens and event_logging/batch, got %d", upstreamHits.Load())
	}
}

func TestAnthropicMessagesStreamingAllUpstreamsAndSignatures(t *testing.T) {
	const (
		anthKey = "sk-ant-stream-all-111"
		respKey = "sk-resp-stream-all-222"
		chatKey = "sk-chat-stream-all-333"
		gemKey  = "AIza-gem-stream-all-444"
		localID = "99999999-9999-4999-8999-999999999999"
	)

	var (
		mu             sync.Mutex
		anthBodies     []map[string]any
		respBodies     []map[string]any
		chatBodies     []map[string]any
		gemBodies      []map[string]any
		gemRequestPath string
	)

	anthSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		mu.Lock()
		anthBodies = append(anthBodies, body)
		mu.Unlock()

		if !asBool(body["stream"], false) {
			w.Header().Set("Content-Type", "application/json")
			_, _ = fmt.Fprintf(w, `{
				"id":"msg_anth_ns",
				"type":"message",
				"role":"assistant",
				"content":[
					{"type":"thinking","thinking":"ns-thought","signature":"raw_anth_sig_ns"},
					{"type":"redacted_thinking","data":"raw_redacted_ns"},
					{"type":"text","text":"turn2 ok %s"}
				],
				"usage":{"input_tokens":55,"cache_read_input_tokens":10,"output_tokens":8}
			}`, anthKey)
			return
		}

		w.Header().Set("Content-Type", "text/event-stream")
		events := []string{
			"event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":40,\"cache_read_input_tokens\":12}}}\n\n",
			"event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}\n\n",
			"event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"checking files\"}}\n\n",
			"event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"raw_anth_sig_1\"}}\n\n",
			"event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
			"event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"redacted_thinking\",\"data\":\"raw_redacted_1\"}}\n\n",
			"event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":1}\n\n",
			"event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n",
			fmt.Sprintf("event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"text_delta\",\"text\":\"ok %s\"}}\n\n", anthKey),
			"event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":2}\n\n",
			"event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":3,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_anth_1\",\"name\":\"read_file\",\"input\":{}}}\n\n",
			"event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":3,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"proxy.go\\\"}\"}}\n\n",
			"event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":3}\n\n",
			"event: message_delta\ndata: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":19}}\n\n",
			"event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
		}
		for _, e := range events {
			_, _ = fmt.Fprint(w, e)
		}
	}))
	defer anthSrv.Close()

	respSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		mu.Lock()
		respBodies = append(respBodies, body)
		mu.Unlock()

		w.Header().Set("Content-Type", "text/event-stream")
		_, _ = fmt.Fprint(w, "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_a1\"}}\n\n")
		_, _ = fmt.Fprint(w, "event: response.reasoning_summary_text.delta\ndata: {\"type\":\"response.reasoning_summary_text.delta\",\"item_id\":\"rs_1\",\"delta\":\"resp-think\"}\n\n")
		_, _ = fmt.Fprint(w, "event: response.output_item.done\ndata: {\"type\":\"response.output_item.done\",\"item\":{\"id\":\"rs_1\",\"type\":\"reasoning\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"resp-think\"}]}}\n\n")
		_, _ = fmt.Fprintf(w, "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\",\"delta\":\"resp-text %s\"}\n\n", respKey)
		_, _ = fmt.Fprint(w, "event: response.output_item.done\ndata: {\"type\":\"response.output_item.done\",\"item\":{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"resp-text\"}]}}\n\n")
		_, _ = fmt.Fprint(w, "event: response.output_item.added\ndata: {\"type\":\"response.output_item.added\",\"item\":{\"id\":\"fc_1\",\"type\":\"function_call\",\"call_id\":\"call_oai_1\",\"name\":\"grep\"}}\n\n")
		_, _ = fmt.Fprint(w, "event: response.function_call_arguments.delta\ndata: {\"type\":\"response.function_call_arguments.delta\",\"item_id\":\"fc_1\",\"delta\":\"{\\\"q\\\":\\\"todo\\\"}\"}\n\n")
		_, _ = fmt.Fprint(w, "event: response.output_item.done\ndata: {\"type\":\"response.output_item.done\",\"item\":{\"id\":\"fc_1\",\"type\":\"function_call\",\"call_id\":\"call_oai_1\",\"name\":\"grep\",\"arguments\":\"{\\\"q\\\":\\\"todo\\\"}\"}}\n\n")
		_, _ = fmt.Fprint(w, "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_a1\",\"output\":[],\"usage\":{\"input_tokens\":30,\"output_tokens\":14}}}\n\n")
	}))
	defer respSrv.Close()

	chatSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		mu.Lock()
		chatBodies = append(chatBodies, body)
		mu.Unlock()

		w.Header().Set("Content-Type", "text/event-stream")
		chunks := []string{
			`{"choices":[{"delta":{"reasoning_content":"chat-think"}}]}`,
			fmt.Sprintf(`{"choices":[{"delta":{"content":"chat-text %s"}}]}`, chatKey),
			`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_c1","type":"function","function":{"name":"bash","arguments":"{\"cmd\":\"ls\"}"}}]}}]}`,
			`{"choices":[],"usage":{"prompt_tokens":20,"completion_tokens":10}}`,
		}
		for _, c := range chunks {
			_, _ = fmt.Fprintf(w, "data: %s\n\n", c)
		}
		_, _ = fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer chatSrv.Close()

	gemSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		mu.Lock()
		gemRequestPath = r.URL.Path
		gemBodies = append(gemBodies, body)
		mu.Unlock()

		w.Header().Set("Content-Type", "text/event-stream")
		_, _ = fmt.Fprintf(w, "data: {\"candidates\":[{\"content\":{\"parts\":[{\"thought\":true,\"text\":\"gem-think\",\"thoughtSignature\":\"gs1\"},{\"text\":\"gem-text %s\"},{\"functionCall\":{\"id\":\"fc_g\",\"name\":\"stat\",\"args\":{\"file\":\"go.mod\"}}}]}}],\"usageMetadata\":{\"promptTokenCount\":22,\"candidatesTokenCount\":9}}\n\n", gemKey)
	}))
	defer gemSrv.Close()

	store := seedVault(t, []vault.ProviderEntry{
		{ID: "anth", Kind: "anthropic", BaseURL: anthSrv.URL + "/v1", Keys: []string{anthKey}},
		{ID: "resp", Kind: "openai_responses", BaseURL: respSrv.URL + "/v1", Keys: []string{respKey}},
		{ID: "chat", Kind: "openai_chat", BaseURL: chatSrv.URL + "/v1", Keys: []string{chatKey}},
		{ID: "gem", Kind: "google", BaseURL: gemSrv.URL + "/v1beta", Keys: []string{gemKey}, Models: []vault.ModelEntry{{ID: "gemini-2.5-pro", LocalID: localID}}},
	}, nil)
	tokens := vault.NewTokenManager()
	tok, err := tokens.Mint(vault.TokenScope{SessionID: "s-anth-all"})
	if err != nil {
		t.Fatalf("Mint: %v", err)
	}
	proxy := NewProxy(store, tokens, "", nil)

	send := func(path string, headers map[string]string, body string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodPost, path, strings.NewReader(body))
		for k, v := range headers {
			req.Header.Set(k, v)
		}
		rec := httptest.NewRecorder()
		proxy.Handler().ServeHTTP(rec, req)
		return rec
	}

	// 1. Anthropic stream (turn 1 via trailing slash + ?beta=true + x-api-key).
	turn1 := `{
		"model":"claude-sonnet-4-6-custom",
		"max_tokens":1024,
		"stream":true,
		"thinking":{"type":"enabled","budget_tokens":4096},
		"messages":[{"role":"user","content":[{"type":"text","text":"Hi"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"YWJj"}}]}],
		"tools":[{"name":"read_file","input_schema":{"type":"object","properties":{"path":{"type":"string"}}}}]
	}`
	rec1 := send("/p/anth/v1/messages/?beta=true", map[string]string{"x-api-key": tok}, turn1)
	if rec1.Code != http.StatusOK {
		t.Fatalf("anthropic turn 1 expected 200, got %d: %s", rec1.Code, rec1.Body.String())
	}
	sse1 := rec1.Body.String()
	if strings.Contains(sse1, anthKey) {
		t.Fatalf("anthropic secret leaked: %s", sse1)
	}
	for _, want := range []string{
		`"type":"thinking_delta"`,
		`"signature":"raw_anth_sig_1"`,
		`"type":"redacted_thinking"`,
		`"data":"raw_redacted_1"`,
		`"text":"ok [REDACTED]"`,
		`"name":"read_file"`,
		`"input_tokens":40`,
		`"cache_read_input_tokens":12`,
		`"stop_reason":"tool_use"`,
		"event: message_stop",
	} {
		if !strings.Contains(sse1, want) {
			t.Fatalf("anthropic SSE missing %q:\n%s", want, sse1)
		}
	}

	// 1b. Anthropic turn 2 echoing raw signatures, image, tool_use, and tool_result via double slash.
	turn2 := `{
		"model":"claude-sonnet-4-6-custom",
		"max_tokens":1024,
		"stream":false,
		"messages":[
			{"role":"user","content":"Hi"},
			{"role":"assistant","content":[
				{"type":"thinking","thinking":"checking files","signature":"raw_anth_sig_1"},
				{"type":"redacted_thinking","data":"raw_redacted_1"},
				{"type":"tool_use","id":"toolu_anth_1","name":"read_file","input":{"path":"proxy.go"}}
			]},
			{"role":"user","content":[
				{"type":"tool_result","tool_use_id":"toolu_anth_1","content":"package bridge"},
				{"type":"image","source":{"type":"base64","media_type":"image/png","data":"YWJj"}}
			]}
		]
	}`
	rec2 := send("/p/anth//v1/messages", map[string]string{"x-api-key": tok}, turn2)
	if rec2.Code != http.StatusOK {
		t.Fatalf("anthropic turn 2 expected 200, got %d: %s", rec2.Code, rec2.Body.String())
	}
	mu.Lock()
	if len(anthBodies) != 2 {
		t.Fatalf("expected 2 anthropic upstream calls, got %d", len(anthBodies))
	}
	anthTurn2JSON, _ := json.Marshal(anthBodies[1])
	mu.Unlock()
	for _, want := range []string{`"claude-sonnet-4-6-custom"`, `"signature":"raw_anth_sig_1"`, `"type":"redacted_thinking"`, `"data":"raw_redacted_1"`, `"type":"tool_result"`, `"type":"image"`} {
		if !strings.Contains(string(anthTurn2JSON), want) {
			t.Fatalf("anthropic turn 2 upstream request missing %q: %s", want, anthTurn2JSON)
		}
	}

	// 2. OpenAI Responses stream with unsigned/foreign thinking stripped + image + tool_result + arbitrary model ID.
	respReq := `{
		"model":"claude-opus-4-6-arbitrary",
		"max_tokens":1024,
		"stream":true,
		"messages":[
			{"role":"user","content":[{"type":"text","text":"Check"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"YWJj"}}]},
			{"role":"assistant","content":[
				{"type":"thinking","thinking":"unsigned thought should be stripped"},
				{"type":"thinking","thinking":"foreign anth sig","signature":"raw_anth_sig_1"},
				{"type":"tool_use","id":"call_prev","name":"grep","input":{"q":"x"}}
			]},
			{"role":"user","content":[{"type":"tool_result","tool_use_id":"call_prev","content":"match"}]}
		],
		"tools":[{"name":"grep","input_schema":{"type":"object","properties":{"q":{"type":"string"}}}}]
	}`
	recResp := send("/p/resp/v1/messages", map[string]string{"x-api-key": tok}, respReq)
	if recResp.Code != http.StatusOK {
		t.Fatalf("responses stream expected 200, got %d: %s", recResp.Code, recResp.Body.String())
	}
	if strings.Contains(recResp.Body.String(), respKey) {
		t.Fatalf("responses secret leaked: %s", recResp.Body.String())
	}
	for _, want := range []string{`"thinking":"resp-think"`, `"text":"resp-text [REDACTED]"`, `"name":"grep"`, `"stop_reason":"tool_use"`, "event: message_stop"} {
		if !strings.Contains(recResp.Body.String(), want) {
			t.Fatalf("responses->anthropic SSE missing %q:\n%s", want, recResp.Body.String())
		}
	}
	mu.Lock()
	respBodyJSON, _ := json.Marshal(respBodies[0])
	mu.Unlock()
	if strings.Contains(string(respBodyJSON), `"type":"reasoning"`) {
		t.Fatalf("unsigned/foreign reasoning item must be stripped for openai_responses: %s", respBodyJSON)
	}
	if !strings.Contains(string(respBodyJSON), `"claude-opus-4-6-arbitrary"`) || !strings.Contains(string(respBodyJSON), `"type":"input_image"`) || !strings.Contains(string(respBodyJSON), `"type":"function_call_output"`) {
		t.Fatalf("unexpected openai_responses upstream body: %s", respBodyJSON)
	}

	// 3. OpenAI Chat stream with placeholder Bearer alongside valid x-api-key.
	chatReq := `{
		"model":"arbitrary-chat-model",
		"max_tokens":512,
		"stream":true,
		"messages":[
			{"role":"user","content":[{"type":"text","text":"Run"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"YWJj"}}]},
			{"role":"assistant","content":[{"type":"tool_use","id":"call_prev_c","name":"bash","input":{"cmd":"pwd"}}]},
			{"role":"user","content":[{"type":"tool_result","tool_use_id":"call_prev_c","content":"/tmp"}]}
		],
		"tools":[{"name":"bash","input_schema":{"type":"object","properties":{"cmd":{"type":"string"}}}}]
	}`
	recChat := send("/p/chat/v1/messages", map[string]string{"Authorization": "Bearer unused-placeholder", "x-api-key": tok}, chatReq)
	if recChat.Code != http.StatusOK {
		t.Fatalf("chat stream expected 200, got %d: %s", recChat.Code, recChat.Body.String())
	}
	if strings.Contains(recChat.Body.String(), chatKey) {
		t.Fatalf("chat secret leaked: %s", recChat.Body.String())
	}
	for _, want := range []string{`"thinking":"chat-think"`, `"text":"chat-text [REDACTED]"`, `"name":"bash"`, `"stop_reason":"tool_use"`, "event: message_stop"} {
		if !strings.Contains(recChat.Body.String(), want) {
			t.Fatalf("chat->anthropic SSE missing %q:\n%s", want, recChat.Body.String())
		}
	}
	mu.Lock()
	chatBodyJSON, _ := json.Marshal(chatBodies[0])
	mu.Unlock()
	if !strings.Contains(string(chatBodyJSON), `"arbitrary-chat-model"`) || !strings.Contains(string(chatBodyJSON), `"type":"image_url"`) || !strings.Contains(string(chatBodyJSON), `"role":"tool"`) {
		t.Fatalf("unexpected openai_chat upstream body: %s", chatBodyJSON)
	}

	// 4. Gemini stream with LocalID rewrite, image, and tool_result.
	gemReq := fmt.Sprintf(`{
		"model":%q,
		"max_tokens":512,
		"stream":true,
		"messages":[
			{"role":"user","content":[{"type":"text","text":"Stat"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"YWJj"}}]},
			{"role":"assistant","content":[{"type":"tool_use","id":"call_prev_g","name":"stat","input":{"file":"main.go"}}]},
			{"role":"user","content":[{"type":"tool_result","tool_use_id":"call_prev_g","content":"ok"}]}
		],
		"tools":[{"name":"stat","input_schema":{"type":"object","properties":{"file":{"type":"string"}}}}]
	}`, localID)
	recGem := send("/p/gem/v1/messages", map[string]string{"x-api-key": tok}, gemReq)
	if recGem.Code != http.StatusOK {
		t.Fatalf("gemini stream expected 200, got %d: %s", recGem.Code, recGem.Body.String())
	}
	if strings.Contains(recGem.Body.String(), gemKey) {
		t.Fatalf("gemini secret leaked: %s", recGem.Body.String())
	}
	for _, want := range []string{`"thinking":"gem-think"`, `"text":"gem-text [REDACTED]"`, `"name":"stat"`, `"stop_reason":"tool_use"`, "event: message_stop"} {
		if !strings.Contains(recGem.Body.String(), want) {
			t.Fatalf("gemini->anthropic SSE missing %q:\n%s", want, recGem.Body.String())
		}
	}
	mu.Lock()
	gemPath := gemRequestPath
	gemBodyJSON, _ := json.Marshal(gemBodies[0])
	mu.Unlock()
	if !strings.Contains(gemPath, "gemini-2.5-pro") {
		t.Fatalf("expected Gemini LocalID rewritten to gemini-2.5-pro in path, got %q", gemPath)
	}
	if !strings.Contains(string(gemBodyJSON), `"inlineData"`) || !strings.Contains(string(gemBodyJSON), `"functionResponse"`) {
		t.Fatalf("unexpected gemini upstream body: %s", gemBodyJSON)
	}
}

