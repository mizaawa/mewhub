package engine

import (
	"strings"
	"unicode"
)

// WorkPrompt expands one-shot composer commands only at the engine boundary.
// Events, queued messages and retries retain the user's original slash command.
// In particular, /plan is a workflow, NOT the read-only approval policy.
func WorkPrompt(engineID, policy, prompt string) string {
	switch engineID {
	case EngineCodexAppServer, EngineCodexExec, EngineClaudeCode, EngineOpenCode:
	default:
		return prompt
	}
	command, goal := strings.TrimSpace(prompt), ""
	if !strings.HasPrefix(command, "/") {
		return prompt
	}
	if i := strings.IndexFunc(command, unicode.IsSpace); i >= 0 {
		command, goal = command[:i], strings.TrimSpace(command[i:])
	}
	switch strings.ToLower(command) {
	case "/plan":
		if goal == "" {
			return "Ask the user what task they want to plan. Do not make changes."
		}
		if NormalizeApprovalPolicy(policy) == "plan" {
			return "Prepare a concise implementation plan only. Do not modify files.\n\n" + goal
		}
		return "First share a brief step-by-step plan (use the plan tool if available). " +
			"Then immediately implement the requested changes and verify the result in this same turn. " +
			"Do not stop after proposing the plan. Follow the current approval policy and use the normal tool approval flow when needed.\n\nTask:\n" + goal
	case "/init":
		file := "AGENTS.md"
		if engineID == EngineClaudeCode {
			file = "CLAUDE.md"
		}
		instruction := "Inspect this repository and initialize or update a concise " + file +
			" covering project layout, architecture, build/test commands, and coding conventions."
		if goal != "" {
			instruction += "\n\n" + goal
		}
		return instruction
	default:
		return prompt
	}
}
