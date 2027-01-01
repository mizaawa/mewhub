package engine

import (
	"strings"
	"testing"
)

func TestWorkPromptOneShotCommands(t *testing.T) {
	for _, id := range []string{EngineCodexAppServer, EngineCodexExec, EngineClaudeCode, EngineOpenCode} {
		t.Run(id, func(t *testing.T) {
			for _, policy := range []string{"ask", "sandbox_auto", "full_bypass"} {
				got := WorkPrompt(id, policy, "/PLAN\t修复界面\n并测试")
				if strings.HasPrefix(got, "/") || !strings.Contains(got, "implement") || !strings.Contains(got, "same turn") || !strings.HasSuffix(got, "修复界面\n并测试") {
					t.Fatalf("%s: %q", policy, got)
				}
			}
			if got := WorkPrompt(id, "plan", "/plan edit"); !strings.Contains(got, "Do not modify files") || strings.Contains(got, "same turn") {
				t.Fatalf("explicit read-only mode: %q", got)
			}
			if got := WorkPrompt(id, "ask", "/plan"); !strings.Contains(got, "Do not make changes") {
				t.Fatalf("missing goal: %q", got)
			}
			file := "AGENTS.md"
			if id == EngineClaudeCode {
				file = "CLAUDE.md"
			}
			if got := WorkPrompt(id, "ask", "/init extra focus"); !strings.Contains(got, file) || !strings.HasSuffix(got, "extra focus") {
				t.Fatalf("init: %q", got)
			}
			for _, raw := range []string{"/planner x", "/plan/file", "/other x", "read /plan x", " plain ", ""} {
				if got := WorkPrompt(id, "ask", raw); got != raw {
					t.Fatalf("unexpected expansion: %q => %q", raw, got)
				}
			}
		})
	}
	if got := WorkPrompt(EngineShell, "ask", "/plan x"); got != "/plan x" {
		t.Fatalf("shell command expanded: %q", got)
	}
}
