package engine

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/mizaawa/mewhub/server/internal/protocol"
)

func TestPersistentEffortMappings(t *testing.T) {
	if got := MapCodexReasoningEffort("persistent"); got != "persistent" {
		t.Fatalf("MapCodexReasoningEffort(persistent) = %q, want persistent", got)
	}
	if got := claudeThinkingTokens("persistent"); got != "31999" {
		t.Fatalf("claudeThinkingTokens(persistent) = %q, want 31999", got)
	}
	claudeCases := map[string]string{
		"":           "",
		"minimal":    "low",
		"low":        "low",
		"medium":     "medium",
		"high":       "high",
		"xhigh":      "xhigh",
		"max":        "max",
		"persistent": "max",
		"ultra":      "max",
	}
	for in, want := range claudeCases {
		if got := mapClaudeEffortFlag(in); got != want {
			t.Fatalf("mapClaudeEffortFlag(%q) = %q, want %q", in, got, want)
		}
	}
	ocCases := map[string]string{
		"":           "",
		"minimal":    "low",
		"low":        "low",
		"medium":     "medium",
		"high":       "high",
		"xhigh":      "xhigh",
		"max":        "max",
		"persistent": "max",
		"ultra":      "max",
	}
	for in, want := range ocCases {
		if got := mapOpenCodeEffort(in); got != want {
			t.Fatalf("mapOpenCodeEffort(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestClaudeUltraCodeArgsAndManagedMD(t *testing.T) {
	args := buildClaudeTurnArgs(claudeTurnArgOptions{
		modelID:       "claude-opus-4-6",
		effort:        "persistent",
		permMode:      "default",
		ultraCodeMode: true,
		prompt:        "hi",
	})
	joined := strings.Join(args, " ")
	if !strings.Contains(joined, "--effort max") {
		t.Fatalf("expected --effort max in args: %v", args)
	}
	if !strings.Contains(joined, "--forward-subagent-text") {
		t.Fatalf("expected --forward-subagent-text in args: %v", args)
	}
	idx := slices.Index(args, "--agents")
	if idx < 0 || idx+1 >= len(args) {
		t.Fatalf("missing --agents payload in args: %v", args)
	}
	var agents map[string]map[string]string
	if err := json.Unmarshal([]byte(args[idx+1]), &agents); err != nil {
		t.Fatalf("invalid --agents JSON: %v", err)
	}
	for _, name := range []string{"architect", "implementer", "verifier"} {
		spec := agents[name]
		if spec["description"] == "" || spec["prompt"] == "" {
			t.Fatalf("agent %q missing description/prompt: %+v", name, spec)
		}
	}

	dir := t.TempDir()
	if err := writeDefaultClaudeMD(dir, "ask", true); err != nil {
		t.Fatal(err)
	}
	mdOn, _ := os.ReadFile(filepath.Join(dir, "CLAUDE.md"))
	if !strings.Contains(string(mdOn), "## UltraCode Multi-Agent Coordination Mode") {
		t.Fatalf("expected UltraCode section in CLAUDE.md:\n%s", string(mdOn))
	}
	if err := writeDefaultClaudeMD(dir, "ask", false); err != nil {
		t.Fatal(err)
	}
	mdOff, _ := os.ReadFile(filepath.Join(dir, "CLAUDE.md"))
	if strings.Contains(string(mdOff), "## UltraCode Multi-Agent Coordination Mode") {
		t.Fatalf("expected UltraCode section removed when disabled:\n%s", string(mdOff))
	}
}

func TestClaudeForwardedSubagentIsolation(t *testing.T) {
	var events []Event
	w := &claudeCodeWorker{
		cfg: LaunchConfig{SessionID: "ses_1"},
		cb: Callbacks{
			OnEvent: func(ev Event) {
				events = append(events, ev)
			},
		},
	}
	state := newClaudeStreamState()

	// Main assistant spawns an Agent tool.
	w.handleAssistantEvent("t1", state, map[string]any{
		"message": map[string]any{
			"content": []any{
				map[string]any{
					"type":  "tool_use",
					"id":    "agent_call_1",
					"name":  "Agent",
					"input": map[string]any{"subagent_type": "architect", "description": "Design"},
				},
			},
		},
	})
	// Main starts streaming text.
	w.handleStreamEvent("t1", state, map[string]any{
		"event": map[string]any{"type": "message_start"},
	})
	w.handleStreamEvent("t1", state, map[string]any{
		"event": map[string]any{
			"type":  "content_block_delta",
			"index": 0,
			"delta": map[string]any{"type": "text_delta", "text": "Main "},
		},
	})
	mainItemID := state.streamedTextIDs[0]

	// Forwarded subagent stream/assistant events must not reset or corrupt main bubble.
	w.handleStreamEvent("t1", state, map[string]any{
		"parent_tool_use_id": "agent_call_1",
		"event":              map[string]any{"type": "message_start"},
	})
	w.handleStreamEvent("t1", state, map[string]any{
		"parent_tool_use_id": "agent_call_1",
		"event": map[string]any{
			"type":  "content_block_delta",
			"index": 0,
			"delta": map[string]any{"type": "text_delta", "text": "Subagent noise"},
		},
	})
	w.handleAssistantEvent("t1", state, map[string]any{
		"parent_tool_use_id": "agent_call_1",
		"message": map[string]any{
			"content": []any{
				map[string]any{"type": "thinking", "thinking": "sub thought"},
				map[string]any{"type": "text", "text": "sub report"},
				map[string]any{"type": "tool_use", "id": "sub_read_1", "name": "Read", "input": map[string]any{"file_path": "a.go"}},
			},
		},
	})
	w.handleUserEvent("t1", state, map[string]any{
		"parent_tool_use_id": "agent_call_1",
		"message": map[string]any{
			"content": []any{
				map[string]any{"type": "tool_result", "tool_use_id": "sub_read_1", "content": "ok"},
			},
		},
	})

	// Finish main assistant message — must reuse mainItemID with clean text only!
	w.handleAssistantEvent("t1", state, map[string]any{
		"message": map[string]any{
			"content": []any{
				map[string]any{"type": "text", "text": "Main final"},
			},
		},
	})

	var msgCompleted []Event
	sawAgentOutput := false
	sawSubToolParent := false
	for _, ev := range events {
		switch ev.Type {
		case protocol.EventMessageCompleted:
			msgCompleted = append(msgCompleted, ev)
		case protocol.EventAgentOutput:
			if ev.Payload["agent_id"] == "agent_call_1" && ev.Payload["output_preview"] == "sub report" {
				sawAgentOutput = true
			}
		case protocol.EventToolCompleted:
			if ev.ItemID == "sub_read_1" && ev.Payload["parent_agent_id"] == "agent_call_1" {
				sawSubToolParent = true
			}
		}
	}
	if len(msgCompleted) != 1 || msgCompleted[0].ItemID != mainItemID || msgCompleted[0].Payload["text"] != "Main final" {
		t.Fatalf("unexpected main message completions: %+v (want id=%s)", msgCompleted, mainItemID)
	}
	if !sawAgentOutput {
		t.Fatalf("expected subagent text routed to agent.output, got events=%+v", events)
	}
	if !sawSubToolParent {
		t.Fatalf("expected subagent tool completion with parent_agent_id=agent_call_1, got events=%+v", events)
	}
}

func TestOpenCodeVariantsAndUltraCodeFiles(t *testing.T) {
	ocHome := t.TempDir()
	cfg := LaunchConfig{
		ProxyAddr:      "127.0.0.1:41901",
		ProviderID:     "p1",
		ModelID:        "gpt-5.3-codex",
		ApprovalPolicy: "ask",
		ExecutionTier:  "ultra",
	}
	cfgPath, err := WriteOpenCodeRuntimeFiles(cfg, ocHome, cfg.ModelID, cfg.ApprovalPolicy)
	if err != nil {
		t.Fatal(err)
	}
	rawCfg, _ := os.ReadFile(cfgPath)
	var doc map[string]any
	if err := json.Unmarshal(rawCfg, &doc); err != nil {
		t.Fatal(err)
	}
	variants := doc["providers"].(map[string]any)["mewhub_vault"].(map[string]any)["models"].(map[string]any)["gpt-5.3-codex"].(map[string]any)["variants"].([]any)
	efforts := make(map[string]any)
	for _, variant := range variants {
		v := variant.(map[string]any)
		efforts[v["id"].(string)] = v["settings"].(map[string]any)["reasoningEffort"]
	}
	for _, lv := range []string{"low", "medium", "high", "xhigh", "max"} {
		if efforts[lv] != lv {
			t.Fatalf("missing OpenCode variant %q: %+v", lv, variants)
		}
	}

	cfgDir := filepath.Join(ocHome, "config", "opencode")
	userAgentPath := filepath.Join(cfgDir, "agents", "custom_user.md")
	if err := os.WriteFile(userAgentPath, []byte("---\ndescription: user\nmode: subagent\n---\nkeep me\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"architect", "implementer", "verifier"} {
		data, err := os.ReadFile(filepath.Join(cfgDir, "agents", name+".md"))
		if err != nil {
			t.Fatalf("missing %s.md: %v", name, err)
		}
		if !strings.Contains(string(data), "mode: subagent") || !strings.Contains(string(data), "description:") {
			t.Fatalf("invalid frontmatter in %s.md:\n%s", name, string(data))
		}
	}
	agentsMD, _ := os.ReadFile(filepath.Join(cfgDir, "AGENTS.md"))
	if !strings.Contains(string(agentsMD), "## UltraCode Multi-Agent Coordination Mode") {
		t.Fatalf("expected UltraCode section in OpenCode AGENTS.md:\n%s", string(agentsMD))
	}

	// Switching back to standard tier cleans up managed subagents & section while keeping user agent files.
	cfg.ExecutionTier = "standard"
	if _, err := WriteOpenCodeRuntimeFiles(cfg, ocHome, cfg.ModelID, cfg.ApprovalPolicy); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"architect", "implementer", "verifier"} {
		if _, err := os.Stat(filepath.Join(cfgDir, "agents", name+".md")); !os.IsNotExist(err) {
			t.Fatalf("expected managed %s.md removed in standard tier", name)
		}
	}
	if _, err := os.Stat(userAgentPath); err != nil {
		t.Fatalf("user agent file should be preserved: %v", err)
	}
	agentsMDOff, _ := os.ReadFile(filepath.Join(cfgDir, "AGENTS.md"))
	if strings.Contains(string(agentsMDOff), "## UltraCode Multi-Agent Coordination Mode") {
		t.Fatalf("expected UltraCode section removed in standard tier:\n%s", string(agentsMDOff))
	}
}
