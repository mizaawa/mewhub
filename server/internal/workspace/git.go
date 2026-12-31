package workspace

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
)

const (
	ShadowRefPrefix      = "refs/mewhub/turns/"
	maxUntrackedDiffSize = 200 * 1024
)

// GitAuth carries ephemeral credentials for remote git operations.
// Tokens are passed strictly through a short-lived 0700 GIT_ASKPASS helper script
// and are NEVER written to .git/config or logs.
type GitAuth struct {
	Token         string
	Username      string
	AuthorName    string
	Email         string
	GitHost       string
	PreferHTTPS   *bool
	UpstreamProxy string
}

// EffectivePreferHTTPS reports whether SSH remotes should be rewritten to HTTPS
// when a token is configured (defaults to true).
func (a GitAuth) EffectivePreferHTTPS() bool {
	if a.PreferHTTPS == nil {
		return true
	}
	return *a.PreferHTTPS
}

// GitBranchInfo represents a local or remote branch returned by GitBranches.
type GitBranchInfo struct {
	Name     string `json:"name"`
	Current  bool   `json:"current"`
	Remote   bool   `json:"remote"`
	Upstream string `json:"upstream,omitempty"`
}

// GitCommitResult summarizes the result of a git commit (and optional push).
type GitCommitResult struct {
	SHA     string `json:"sha"`
	Message string `json:"message"`
	Branch  string `json:"branch"`
	Pushed  bool   `json:"pushed"`
}

// GitFileStatus represents one changed file from git status.
type GitFileStatus struct {
	Path      string `json:"path"`
	IndexCode string `json:"index_code"`
	WorkCode  string `json:"work_code"`
	Status    string `json:"status"` // modified | added | deleted | renamed | untracked
}

// GitStatusResult summarizes repository branch and dirty files.
type GitStatusResult struct {
	IsGitRepo   bool               `json:"is_git_repo"`
	Branch      string             `json:"branch"`
	HeadSHA     string             `json:"head_sha,omitempty"`
	Clean       bool               `json:"clean"`
	Files       []GitFileStatus    `json:"files"`
	Checkpoints []ShadowCheckpoint `json:"checkpoints,omitempty"`
}

// DiffHunk is a parsed unified diff hunk supporting per-hunk revert.
type DiffHunk struct {
	Index    int      `json:"index"`
	Header   string   `json:"header"`
	OldStart int      `json:"old_start"`
	OldLines int      `json:"old_lines"`
	NewStart int      `json:"new_start"`
	NewLines int      `json:"new_lines"`
	Lines    []string `json:"lines"`
}

// DiffFile represents the diff of a single file.
type DiffFile struct {
	Path       string     `json:"path"`
	OldPath    string     `json:"old_path,omitempty"`
	Status     string     `json:"status"`
	Additions  int        `json:"additions"`
	Deletions  int        `json:"deletions"`
	Binary     bool       `json:"binary"`
	FileHeader []string   `json:"-"`
	Hunks      []DiffHunk `json:"hunks"`
	RawPatch   string     `json:"raw_patch,omitempty"`
}

// GitDiffResult holds parsed file diffs, aggregate counts, and the raw unified diff.
type GitDiffResult struct {
	Files          []DiffFile `json:"files"`
	RawDiff        string     `json:"raw_diff"`
	FilesChanged   int        `json:"files_changed"`
	TotalAdditions int        `json:"total_additions"`
	TotalDeletions int        `json:"total_deletions"`
}

// ShadowCheckpoint represents an invisible Git snapshot stored under refs/mewhub/turns/<turn_id>.
type ShadowCheckpoint struct {
	TurnID  string `json:"turn_id"`
	RefName string `json:"ref_name"`
	TreeOID string `json:"tree_oid"`
}

// GitStatus inspects repository branch and working tree status.
func GitStatus(ctx context.Context, root string) (*GitStatusResult, error) {
	if _, err := runGit(ctx, root, nil, nil, "rev-parse", "--is-inside-work-tree"); err != nil {
		return &GitStatusResult{IsGitRepo: false, Clean: true, Files: []GitFileStatus{}, Checkpoints: []ShadowCheckpoint{}}, nil
	}

	out, err := runGit(ctx, root, nil, nil, "status", "--porcelain=v1", "-b")
	if err != nil {
		return nil, err
	}
	headOut, _ := runGit(ctx, root, nil, nil, "rev-parse", "--short", "HEAD")

	res := &GitStatusResult{
		IsGitRepo:   true,
		HeadSHA:     strings.TrimSpace(headOut),
		Files:       []GitFileStatus{},
		Checkpoints: []ShadowCheckpoint{},
	}

	lines := strings.Split(strings.TrimRight(out, "\n"), "\n")
	for _, line := range lines {
		if line == "" {
			continue
		}
		if strings.HasPrefix(line, "## ") {
			b := strings.TrimPrefix(line, "## ")
			if idx := strings.Index(b, "..."); idx >= 0 {
				b = b[:idx]
			}
			if strings.HasPrefix(b, "No commits yet on ") {
				b = strings.TrimPrefix(b, "No commits yet on ")
			}
			res.Branch = strings.TrimSpace(b)
			continue
		}
		if len(line) < 4 {
			continue
		}
		x := string(line[0])
		y := string(line[1])
		p := strings.TrimSpace(line[3:])
		if idx := strings.Index(p, " -> "); idx >= 0 {
			p = p[idx+4:]
		}
		status := "modified"
		switch {
		case x == "?" && y == "?":
			status = "untracked"
		case x == "A" || y == "A":
			status = "added"
		case x == "D" || y == "D":
			status = "deleted"
		case x == "R" || y == "R":
			status = "renamed"
		}
		res.Files = append(res.Files, GitFileStatus{
			Path:      p,
			IndexCode: x,
			WorkCode:  y,
			Status:    status,
		})
	}
	res.Clean = len(res.Files) == 0
	if cps, cpErr := ListShadowCheckpoints(ctx, root); cpErr == nil && cps != nil {
		res.Checkpoints = cps
	}
	return res, nil
}

// GitDiff returns parsed unified diffs (including untracked non-ignored files) against HEAD.
func GitDiff(ctx context.Context, root, filePath string) (*GitDiffResult, error) {
	args := []string{"diff", "--no-color", "--unified=3"}
	if _, err := runGit(ctx, root, nil, nil, "rev-parse", "--verify", "HEAD"); err == nil {
		args = append(args, "HEAD")
	}
	var scopedSlash string
	if strings.TrimSpace(filePath) != "" {
		if _, err := ResolveBeneath(root, filePath); err != nil {
			return nil, err
		}
		scopedSlash = filepath.ToSlash(filePath)
		args = append(args, "--", scopedSlash)
	}
	raw, err := runGit(ctx, root, nil, nil, args...)
	if err != nil {
		return nil, err
	}
	files := ParseUnifiedDiff(raw)
	seen := make(map[string]struct{}, len(files))
	for _, f := range files {
		if f.Path != "" {
			seen[filepath.ToSlash(f.Path)] = struct{}{}
		}
	}

	var rawBuf strings.Builder
	rawBuf.WriteString(raw)

	// Synthesize added diffs for untracked non-ignored files so mobile diff views show new files too.
	lsArgs := []string{"ls-files", "--others", "--exclude-standard"}
	if scopedSlash != "" {
		lsArgs = append(lsArgs, "--", scopedSlash)
	}
	if untrackedOut, uErr := runGit(ctx, root, nil, nil, lsArgs...); uErr == nil {
		for _, line := range strings.Split(untrackedOut, "\n") {
			rel := strings.TrimSpace(line)
			if rel == "" {
				continue
			}
			relSlash := filepath.ToSlash(rel)
			if _, exists := seen[relSlash]; exists {
				continue
			}
			target, rErr := ResolveBeneath(root, rel)
			if rErr != nil {
				continue
			}
			fi, sErr := os.Stat(target)
			if sErr != nil || !fi.Mode().IsRegular() {
				continue
			}
			df, patch := synthesizeUntrackedDiff(target, relSlash, fi.Size())
			files = append(files, df)
			seen[relSlash] = struct{}{}
			if patch != "" {
				if rawBuf.Len() > 0 && !strings.HasSuffix(rawBuf.String(), "\n") {
					rawBuf.WriteByte('\n')
				}
				rawBuf.WriteString(patch)
			}
		}
	}

	res := &GitDiffResult{
		Files:        files,
		RawDiff:      rawBuf.String(),
		FilesChanged: len(files),
	}
	for _, f := range files {
		res.TotalAdditions += f.Additions
		res.TotalDeletions += f.Deletions
	}
	return res, nil
}

func synthesizeUntrackedDiff(absPath, relSlash string, fileSize int64) (DiffFile, string) {
	df := DiffFile{
		Path:   relSlash,
		Status: "added",
		Hunks:  []DiffHunk{},
	}
	f, err := os.Open(absPath)
	if err != nil {
		return df, ""
	}
	defer f.Close()

	readLimit := int64(maxUntrackedDiffSize)
	data, err := io.ReadAll(io.LimitReader(f, readLimit))
	if err != nil {
		return df, ""
	}
	probeLen := len(data)
	if probeLen > 8192 {
		probeLen = 8192
	}
	if bytes.IndexByte(data[:probeLen], 0) >= 0 {
		df.Binary = true
		patch := fmt.Sprintf("diff --git a/%s b/%s\nnew file mode 100644\nBinary files /dev/null and b/%s differ\n", relSlash, relSlash, relSlash)
		df.RawPatch = patch
		return df, patch
	}

	if len(data) == 0 {
		patch := fmt.Sprintf("diff --git a/%s b/%s\nnew file mode 100644\n--- /dev/null\n+++ b/%s\n", relSlash, relSlash, relSlash)
		df.RawPatch = patch
		return df, patch
	}

	text := strings.ReplaceAll(string(data), "\r\n", "\n")
	truncated := fileSize > readLimit
	if strings.HasSuffix(text, "\n") && !truncated {
		text = text[:len(text)-1]
	}
	srcLines := strings.Split(text, "\n")
	hunkLines := make([]string, 0, len(srcLines)+1)
	for _, l := range srcLines {
		hunkLines = append(hunkLines, "+"+l)
	}
	addCount := len(srcLines)
	if truncated {
		hunkLines = append(hunkLines, fmt.Sprintf("+... (truncated at %d bytes; total %d bytes)", maxUntrackedDiffSize, fileSize))
	}
	header := fmt.Sprintf("@@ -0,0 +1,%d @@", len(hunkLines))
	df.Additions = addCount
	df.FileHeader = []string{
		fmt.Sprintf("diff --git a/%s b/%s", relSlash, relSlash),
		"new file mode 100644",
		"--- /dev/null",
		"+++ b/" + relSlash,
	}
	df.Hunks = []DiffHunk{{
		Index:    0,
		Header:   header,
		OldStart: 0,
		OldLines: 0,
		NewStart: 1,
		NewLines: len(hunkLines),
		Lines:    hunkLines,
	}}
	var patch strings.Builder
	for _, hdr := range df.FileHeader {
		patch.WriteString(hdr)
		patch.WriteByte('\n')
	}
	patch.WriteString(header)
	patch.WriteByte('\n')
	for _, l := range hunkLines {
		patch.WriteString(l)
		patch.WriteByte('\n')
	}
	df.RawPatch = patch.String()
	return df, df.RawPatch
}

// GitLog returns recent commit summaries.
func GitLog(ctx context.Context, root string, limit int) ([]map[string]string, error) {
	if limit <= 0 {
		limit = 20
	}
	out, err := runGit(ctx, root, nil, nil, "log", fmt.Sprintf("-n%d", limit), "--pretty=format:%H\t%h\t%an\t%at\t%s")
	if err != nil {
		return []map[string]string{}, nil
	}
	var res []map[string]string
	for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
		if line == "" {
			continue
		}
		parts := strings.SplitN(line, "\t", 5)
		if len(parts) < 5 {
			continue
		}
		res = append(res, map[string]string{
			"sha":     parts[0],
			"short":   parts[1],
			"author":  parts[2],
			"ts":      parts[3],
			"subject": parts[4],
		})
	}
	return res, nil
}

var hunkHeaderRe = regexp.MustCompile(`^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@`)

// ParseUnifiedDiff parses git unified diff output into structured DiffFile and DiffHunk objects.
func ParseUnifiedDiff(raw string) []DiffFile {
	if strings.TrimSpace(raw) == "" {
		return []DiffFile{}
	}
	var files []DiffFile
	var curFile *DiffFile
	var curHunk *DiffHunk
	var rawBuf strings.Builder

	flushHunk := func() {
		if curFile != nil && curHunk != nil {
			curFile.Hunks = append(curFile.Hunks, *curHunk)
			curHunk = nil
		}
	}
	flushFile := func() {
		flushHunk()
		if curFile != nil {
			curFile.RawPatch = rawBuf.String()
			files = append(files, *curFile)
			curFile = nil
			rawBuf.Reset()
		}
	}

	for _, line := range strings.Split(raw, "\n") {
		if strings.HasPrefix(line, "diff --git ") {
			flushFile()
			curFile = &DiffFile{Status: "modified", Hunks: []DiffHunk{}}
			curFile.FileHeader = append(curFile.FileHeader, line)
			rawBuf.WriteString(line + "\n")
			continue
		}
		if curFile == nil {
			continue
		}
		rawBuf.WriteString(line + "\n")

		if curHunk == nil && !strings.HasPrefix(line, "@@ ") {
			curFile.FileHeader = append(curFile.FileHeader, line)
			switch {
			case strings.HasPrefix(line, "new file mode"):
				curFile.Status = "added"
			case strings.HasPrefix(line, "deleted file mode"):
				curFile.Status = "deleted"
			case strings.HasPrefix(line, "Binary files "):
				curFile.Binary = true
			case strings.HasPrefix(line, "--- a/"):
				curFile.OldPath = strings.TrimPrefix(line, "--- a/")
			case strings.HasPrefix(line, "+++ b/"):
				curFile.Path = strings.TrimPrefix(line, "+++ b/")
			case strings.HasPrefix(line, "+++ /dev/null"):
				if curFile.Path == "" {
					curFile.Path = curFile.OldPath
				}
			}
			continue
		}

		if strings.HasPrefix(line, "@@ ") {
			flushHunk()
			h := DiffHunk{
				Index:  len(curFile.Hunks),
				Header: line,
			}
			if m := hunkHeaderRe.FindStringSubmatch(line); len(m) == 5 {
				h.OldStart, _ = strconv.Atoi(m[1])
				if m[2] == "" {
					h.OldLines = 1
				} else {
					h.OldLines, _ = strconv.Atoi(m[2])
				}
				h.NewStart, _ = strconv.Atoi(m[3])
				if m[4] == "" {
					h.NewLines = 1
				} else {
					h.NewLines, _ = strconv.Atoi(m[4])
				}
			}
			curHunk = &h
			continue
		}

		if curHunk != nil {
			curHunk.Lines = append(curHunk.Lines, line)
			if strings.HasPrefix(line, "+") && !strings.HasPrefix(line, "+++") {
				curFile.Additions++
			} else if strings.HasPrefix(line, "-") && !strings.HasPrefix(line, "---") {
				curFile.Deletions++
			}
		}
	}
	flushFile()
	return files
}

// RevertHunk reverses a single hunk (0-indexed) in filePath using git apply -R.
// Falls back to staged hunks (via git diff --cached + git apply -R --index) and
// untracked added files (deleting the file when hunkIndex == 0).
func RevertHunk(ctx context.Context, root, filePath string, hunkIndex int) error {
	target, err := ResolveBeneath(root, filePath)
	if err != nil {
		return err
	}
	slashed := filepath.ToSlash(filePath)
	// 1. Try unstaged diff working tree against index.
	raw, err := runGit(ctx, root, nil, nil, "diff", "--no-color", "--unified=3", "--", slashed)
	if err != nil {
		return err
	}
	staged := false
	files := ParseUnifiedDiff(raw)
	if len(files) == 0 {
		// 2. Fallback to staged diff against HEAD (or empty tree when unborn).
		cachedRaw, cErr := runGit(ctx, root, nil, nil, "diff", "--cached", "--no-color", "--unified=3", "--", slashed)
		if cErr == nil {
			files = ParseUnifiedDiff(cachedRaw)
			if len(files) > 0 {
				staged = true
			}
		}
	}
	if len(files) == 0 {
		// 3. Fallback to untracked added file (synthesized as a single hunk 0).
		if untracked, uErr := runGit(ctx, root, nil, nil, "ls-files", "--others", "--exclude-standard", "--", slashed); uErr == nil && strings.TrimSpace(untracked) != "" {
			if hunkIndex != 0 {
				return fmt.Errorf("hunk index %d out of range (0..0)", hunkIndex)
			}
			realRoot, rErr := ResolveBeneath(root, "")
			if rErr != nil {
				return rErr
			}
			if isProtectedGitWrite(realRoot, target) {
				return ErrProtectedPath
			}
			return os.Remove(target)
		}
		return errors.New("no diff hunks found for file")
	}
	df := files[0]
	if hunkIndex < 0 || hunkIndex >= len(df.Hunks) {
		return fmt.Errorf("hunk index %d out of range (0..%d)", hunkIndex, len(df.Hunks)-1)
	}
	hunk := df.Hunks[hunkIndex]

	var patch strings.Builder
	for _, hdr := range df.FileHeader {
		patch.WriteString(hdr)
		patch.WriteByte('\n')
	}
	patch.WriteString(hunk.Header)
	patch.WriteByte('\n')
	for _, l := range hunk.Lines {
		patch.WriteString(l)
		patch.WriteByte('\n')
	}

	if staged {
		_, err = runGit(ctx, root, nil, strings.NewReader(patch.String()), "apply", "-R", "--index", "--unidiff-zero", "-")
		return err
	}
	_, err = runGit(ctx, root, nil, strings.NewReader(patch.String()), "apply", "-R", "--unidiff-zero", "-")
	return err
}

// CreateShadowCheckpoint captures the ENTIRE current working tree (tracked + untracked, honoring .gitignore)
// into a hidden Git tree ref refs/mewhub/turns/<turnID> using an isolated temporary GIT_INDEX_FILE.
// It NEVER modifies .git/index, HEAD, or real commit history.
func CreateShadowCheckpoint(ctx context.Context, root, turnID string) (*ShadowCheckpoint, error) {
	if err := validateTurnID(turnID); err != nil {
		return nil, err
	}
	gitDirOut, err := runGit(ctx, root, nil, nil, "rev-parse", "--git-dir")
	if err != nil {
		return nil, fmt.Errorf("not a git repository: %w", err)
	}
	gitDir := strings.TrimSpace(gitDirOut)
	if !filepath.IsAbs(gitDir) {
		gitDir = filepath.Join(root, gitDir)
	}

	// Create temporary index path outside .git/index so real staging is 100% untouched.
	tmpFile, err := os.CreateTemp("", "mewhub-shadow-idx-*")
	if err != nil {
		return nil, fmt.Errorf("create temp git index: %w", err)
	}
	tmpIdxPath := tmpFile.Name()
	_ = tmpFile.Close()
	defer os.Remove(tmpIdxPath)

	// Seed temp index from existing .git/index if present; otherwise remove empty file so git initializes it cleanly.
	realIdx := filepath.Join(gitDir, "index")
	if src, err := os.Open(realIdx); err == nil {
		dst, derr := os.OpenFile(tmpIdxPath, os.O_WRONLY|os.O_TRUNC, 0o600)
		if derr == nil {
			_, _ = io.Copy(dst, src)
			_ = dst.Close()
		}
		_ = src.Close()
	} else {
		_ = os.Remove(tmpIdxPath)
	}

	env := []string{"GIT_INDEX_FILE=" + tmpIdxPath}

	// Stage all working tree files into the TEMPORARY index only.
	if _, err := runGit(ctx, root, env, nil, "add", "-A"); err != nil {
		return nil, fmt.Errorf("shadow git add -A: %w", err)
	}
	treeOut, err := runGit(ctx, root, env, nil, "write-tree")
	if err != nil {
		return nil, fmt.Errorf("shadow git write-tree: %w", err)
	}
	treeOID := strings.TrimSpace(treeOut)
	refName := ShadowRefPrefix + turnID

	if _, err := runGit(ctx, root, nil, nil, "update-ref", refName, treeOID); err != nil {
		return nil, fmt.Errorf("shadow git update-ref %s: %w", refName, err)
	}

	return &ShadowCheckpoint{
		TurnID:  turnID,
		RefName: refName,
		TreeOID: treeOID,
	}, nil
}

// DiffTreeToWorkingTree diffs baseTreeRef against the current working tree (tracked + untracked,
// honoring .gitignore) using an isolated temporary GIT_INDEX_FILE so .git/index is never modified.
func DiffTreeToWorkingTree(ctx context.Context, root, baseTreeRef string) (*GitDiffResult, error) {
	baseTreeRef = strings.TrimSpace(baseTreeRef)
	if baseTreeRef == "" {
		return nil, errors.New("base tree ref is required")
	}
	baseTreeOut, err := runGit(ctx, root, nil, nil, "rev-parse", "--verify", baseTreeRef+"^{tree}")
	if err != nil {
		return nil, fmt.Errorf("resolve base tree %s: %w", baseTreeRef, err)
	}
	baseTreeOID := strings.TrimSpace(baseTreeOut)

	gitDirOut, err := runGit(ctx, root, nil, nil, "rev-parse", "--git-dir")
	if err != nil {
		return nil, fmt.Errorf("not a git repository: %w", err)
	}
	gitDir := strings.TrimSpace(gitDirOut)
	if !filepath.IsAbs(gitDir) {
		gitDir = filepath.Join(root, gitDir)
	}

	tmpFile, err := os.CreateTemp("", "mewhub-diff-idx-*")
	if err != nil {
		return nil, fmt.Errorf("create temp git index: %w", err)
	}
	tmpIdxPath := tmpFile.Name()
	_ = tmpFile.Close()
	defer os.Remove(tmpIdxPath)

	realIdx := filepath.Join(gitDir, "index")
	if src, err := os.Open(realIdx); err == nil {
		dst, derr := os.OpenFile(tmpIdxPath, os.O_WRONLY|os.O_TRUNC, 0o600)
		if derr == nil {
			_, _ = io.Copy(dst, src)
			_ = dst.Close()
		}
		_ = src.Close()
	} else {
		_ = os.Remove(tmpIdxPath)
	}

	env := []string{"GIT_INDEX_FILE=" + tmpIdxPath}
	if _, err := runGit(ctx, root, env, nil, "add", "-A"); err != nil {
		return nil, fmt.Errorf("diff tree git add -A: %w", err)
	}
	curTreeOut, err := runGit(ctx, root, env, nil, "write-tree")
	if err != nil {
		return nil, fmt.Errorf("diff tree git write-tree: %w", err)
	}
	curTreeOID := strings.TrimSpace(curTreeOut)

	if curTreeOID == baseTreeOID {
		return &GitDiffResult{
			Files:          []DiffFile{},
			RawDiff:        "",
			FilesChanged:   0,
			TotalAdditions: 0,
			TotalDeletions: 0,
		}, nil
	}

	raw, err := runGit(ctx, root, nil, nil, "diff", "--no-color", "--unified=3", baseTreeOID, curTreeOID)
	if err != nil {
		return nil, err
	}
	files := ParseUnifiedDiff(raw)
	res := &GitDiffResult{
		Files:        files,
		RawDiff:      raw,
		FilesChanged: len(files),
	}
	for _, f := range files {
		res.TotalAdditions += f.Additions
		res.TotalDeletions += f.Deletions
	}
	return res, nil
}

// ListShadowCheckpoints lists all refs/mewhub/turns/* checkpoints in the repo.
func ListShadowCheckpoints(ctx context.Context, root string) ([]ShadowCheckpoint, error) {
	out, err := runGit(ctx, root, nil, nil, "for-each-ref", "--format=%(refname) %(objectname)", ShadowRefPrefix)
	if err != nil {
		return []ShadowCheckpoint{}, nil
	}
	var list []ShadowCheckpoint
	for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
		if line == "" {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		refName := fields[0]
		list = append(list, ShadowCheckpoint{
			TurnID:  strings.TrimPrefix(refName, ShadowRefPrefix),
			RefName: refName,
			TreeOID: fields[1],
		})
	}
	return list, nil
}

// RollbackShadowCheckpoint restores the working directory cleanly to the exact snapshot saved in
// refs/mewhub/turns/<turnID>, removing files added after the snapshot without touching HEAD or real commits.
func RollbackShadowCheckpoint(ctx context.Context, root, turnID string) error {
	if err := validateTurnID(turnID); err != nil {
		return err
	}
	refName := ShadowRefPrefix + turnID
	treeOut, err := runGit(ctx, root, nil, nil, "rev-parse", "--verify", refName+"^{tree}")
	if err != nil {
		return fmt.Errorf("shadow checkpoint %s not found: %w", turnID, err)
	}
	treeOID := strings.TrimSpace(treeOut)

	// 1. Collect paths currently tracked or untracked (non-ignored) in working tree.
	curFilesOut, err := runGit(ctx, root, nil, nil, "ls-files", "--cached", "--others", "--exclude-standard")
	if err != nil {
		return fmt.Errorf("list current files: %w", err)
	}
	// 2. Collect paths that exist in the snapshot tree.
	snapFilesOut, err := runGit(ctx, root, nil, nil, "ls-tree", "-r", "--name-only", treeOID)
	if err != nil {
		return fmt.Errorf("list snapshot tree files: %w", err)
	}

	snapSet := map[string]struct{}{}
	for _, f := range strings.Split(snapFilesOut, "\n") {
		if s := strings.TrimSpace(f); s != "" {
			snapSet[s] = struct{}{}
		}
	}

	// Remove files that were created after the checkpoint.
	for _, f := range strings.Split(curFilesOut, "\n") {
		s := strings.TrimSpace(f)
		if s == "" {
			continue
		}
		if _, keep := snapSet[s]; !keep {
			if target, err := ResolveBeneath(root, s); err == nil {
				_ = os.Remove(target)
			}
		}
	}

	// 3. Read snapshot tree into an isolated temporary index and checkout all files to working tree.
	tmpFile, err := os.CreateTemp("", "mewhub-restore-idx-*")
	if err != nil {
		return err
	}
	tmpIdxPath := tmpFile.Name()
	_ = tmpFile.Close()
	_ = os.Remove(tmpIdxPath)
	defer os.Remove(tmpIdxPath)

	env := []string{"GIT_INDEX_FILE=" + tmpIdxPath}
	if _, err := runGit(ctx, root, env, nil, "read-tree", treeOID); err != nil {
		return fmt.Errorf("shadow read-tree: %w", err)
	}
	if len(snapSet) > 0 {
		if _, err := runGit(ctx, root, env, nil, "checkout-index", "-a", "-f"); err != nil {
			return fmt.Errorf("shadow checkout-index: %w", err)
		}
	}
	return nil
}

// CreateWorktree creates an isolated git worktree for parallel session forks.
func CreateWorktree(ctx context.Context, repoRoot, worktreePath, branchName string) error {
	if err := os.MkdirAll(filepath.Dir(worktreePath), 0o755); err != nil {
		return err
	}
	_, err := runGit(ctx, repoRoot, nil, nil, "worktree", "add", "-b", branchName, worktreePath)
	return err
}

// GitInit initializes a git repository in root (defaulting branch to main).
func GitInit(ctx context.Context, root string) error {
	if _, err := runGit(ctx, root, nil, nil, "init", "-b", "main"); err == nil {
		return nil
	}
	_, err := runGit(ctx, root, nil, nil, "init")
	return err
}

// GitStage stages specific workspace paths or all changes when all is true.
func GitStage(ctx context.Context, root string, paths []string, all bool) error {
	if all {
		_, err := runGit(ctx, root, nil, nil, "add", "-A")
		return err
	}
	if len(paths) == 0 {
		return errors.New("paths required when all is false")
	}
	args := []string{"add", "--"}
	for _, p := range paths {
		if _, err := ResolveBeneath(root, p); err != nil {
			return err
		}
		args = append(args, filepath.ToSlash(p))
	}
	_, err := runGit(ctx, root, nil, nil, args...)
	return err
}

// GitCommit commits currently staged changes and returns the resulting commit metadata.
func GitCommit(ctx context.Context, root, message, authorName, authorEmail string) (*GitCommitResult, error) {
	msg := strings.TrimSpace(message)
	if msg == "" {
		return nil, errors.New("commit message is required")
	}
	var prefixArgs []string
	if out, err := runGit(ctx, root, nil, nil, "config", "--local", "--get", "user.name"); err != nil || strings.TrimSpace(out) == "" {
		if strings.TrimSpace(authorName) != "" {
			prefixArgs = append(prefixArgs, "-c", "user.name="+strings.TrimSpace(authorName))
		} else if gout, gerr := runGit(ctx, root, nil, nil, "config", "--get", "user.name"); gerr != nil || strings.TrimSpace(gout) == "" {
			prefixArgs = append(prefixArgs, "-c", "user.name=MewHub")
		}
	}
	if out, err := runGit(ctx, root, nil, nil, "config", "--local", "--get", "user.email"); err != nil || strings.TrimSpace(out) == "" {
		if strings.TrimSpace(authorEmail) != "" {
			prefixArgs = append(prefixArgs, "-c", "user.email="+strings.TrimSpace(authorEmail))
		} else if gout, gerr := runGit(ctx, root, nil, nil, "config", "--get", "user.email"); gerr != nil || strings.TrimSpace(gout) == "" {
			prefixArgs = append(prefixArgs, "-c", "user.email=mewhub@local")
		}
	}
	args := append(prefixArgs, "commit", "-m", msg)
	if _, err := runGit(ctx, root, nil, nil, args...); err != nil {
		return nil, err
	}
	shaOut, _ := runGit(ctx, root, nil, nil, "rev-parse", "--short", "HEAD")
	brOut, _ := runGit(ctx, root, nil, nil, "rev-parse", "--abbrev-ref", "HEAD")
	return &GitCommitResult{
		SHA:     strings.TrimSpace(shaOut),
		Message: msg,
		Branch:  strings.TrimSpace(brOut),
	}, nil
}

// GitPush pushes branch to remote using ephemeral GIT_ASKPASS credentials (never stored in .git/config).
func GitPush(ctx context.Context, root, remote, branch string, setUpstream bool, auth GitAuth) error {
	if strings.TrimSpace(remote) == "" {
		remote = "origin"
	}
	if err := validateRefArg(remote, "remote"); err != nil {
		return err
	}
	if strings.TrimSpace(branch) == "" {
		out, err := runGit(ctx, root, nil, nil, "rev-parse", "--abbrev-ref", "HEAD")
		if err != nil {
			return err
		}
		branch = strings.TrimSpace(out)
	}
	if err := validateBranchName(branch); err != nil {
		return err
	}
	env, cleanup, err := withAskPassEnv(auth)
	if err != nil {
		return err
	}
	defer cleanup()

	args := []string{"push"}
	if setUpstream {
		args = append(args, "-u")
	}
	args = append(args, remote, branch)
	_, err = runGit(ctx, root, env, nil, args...)
	return scrubGitErr(err, auth.Token)
}

// GitPull pulls updates from remote/branch using ephemeral GIT_ASKPASS credentials.
func GitPull(ctx context.Context, root, remote, branch string, auth GitAuth) (string, error) {
	if strings.TrimSpace(remote) == "" {
		remote = "origin"
	}
	if err := validateRefArg(remote, "remote"); err != nil {
		return "", err
	}
	args := []string{"pull", remote}
	if strings.TrimSpace(branch) != "" {
		if err := validateBranchName(branch); err != nil {
			return "", err
		}
		args = append(args, branch)
	}
	env, cleanup, err := withAskPassEnv(auth)
	if err != nil {
		return "", err
	}
	defer cleanup()

	out, err := runGit(ctx, root, env, nil, args...)
	return out, scrubGitErr(err, auth.Token)
}

// GitBranches lists local and remote branches in the repository.
func GitBranches(ctx context.Context, root string) ([]GitBranchInfo, error) {
	out, err := runGit(ctx, root, nil, nil, "for-each-ref", "--format=%(HEAD)|%(refname)|%(refname:short)|%(upstream:short)", "refs/heads", "refs/remotes")
	if err != nil {
		return []GitBranchInfo{}, err
	}
	branches := []GitBranchInfo{}
	for _, line := range strings.Split(out, "\n") {
		line = strings.TrimRight(line, "\r")
		if strings.TrimSpace(line) == "" {
			continue
		}
		parts := strings.SplitN(line, "|", 4)
		if len(parts) < 4 {
			continue
		}
		headMark := strings.TrimSpace(parts[0])
		fullRef := strings.TrimSpace(parts[1])
		shortName := strings.TrimSpace(parts[2])
		upstream := strings.TrimSpace(parts[3])
		if strings.HasSuffix(fullRef, "/HEAD") {
			continue
		}
		branches = append(branches, GitBranchInfo{
			Name:     shortName,
			Current:  headMark == "*",
			Remote:   strings.HasPrefix(fullRef, "refs/remotes/"),
			Upstream: upstream,
		})
	}
	return branches, nil
}

// GitCheckout switches to an existing branch, creates a new branch when create is true,
// or creates/switches to a local tracking branch when checking out a remote-only ref.
func GitCheckout(ctx context.Context, root, branch string, create bool) error {
	branch = strings.TrimSpace(branch)
	if err := validateBranchName(branch); err != nil {
		return err
	}
	if create {
		_, err := runGit(ctx, root, nil, nil, "checkout", "-b", branch)
		return err
	}
	if _, err := runGit(ctx, root, nil, nil, "show-ref", "--verify", "--quiet", "refs/heads/"+branch); err == nil {
		_, err := runGit(ctx, root, nil, nil, "checkout", branch)
		return err
	}
	if _, err := runGit(ctx, root, nil, nil, "show-ref", "--verify", "--quiet", "refs/remotes/"+branch); err == nil {
		if _, localName, ok := strings.Cut(branch, "/"); ok && localName != "" && localName != "HEAD" && validateBranchName(localName) == nil {
			if _, lErr := runGit(ctx, root, nil, nil, "show-ref", "--verify", "--quiet", "refs/heads/"+localName); lErr == nil {
				_, err := runGit(ctx, root, nil, nil, "checkout", localName)
				return err
			}
			_, err := runGit(ctx, root, nil, nil, "checkout", "-b", localName, "--track", branch)
			return err
		}
	}
	_, err := runGit(ctx, root, nil, nil, "checkout", branch)
	return err
}

// GitClone clones repoURL into destPath using ephemeral GIT_ASKPASS credentials (never embedded in .git/config).
func GitClone(ctx context.Context, repoURL, destPath, branch string, auth GitAuth) error {
	trimmedURL := strings.TrimSpace(repoURL)
	if trimmedURL == "" || strings.HasPrefix(trimmedURL, "-") {
		return errors.New("invalid repository url")
	}
	if !isAllowedCloneURL(trimmedURL) {
		return errors.New("unsupported repository url scheme")
	}
	if strings.TrimSpace(destPath) == "" {
		return errors.New("destination path is required")
	}
	if err := os.MkdirAll(filepath.Dir(destPath), 0o755); err != nil {
		return fmt.Errorf("create parent dir: %w", err)
	}

	env, cleanup, err := withAskPassEnv(auth)
	if err != nil {
		return err
	}
	defer cleanup()

	args := []string{"clone"}
	if strings.TrimSpace(branch) != "" {
		if err := validateBranchName(branch); err != nil {
			return err
		}
		args = append(args, "--branch", strings.TrimSpace(branch))
	}
	args = append(args, "--", trimmedURL, destPath)
	_, err = runGit(ctx, filepath.Dir(destPath), env, nil, args...)
	return scrubGitErr(err, auth.Token)
}

// GitRemoteRepoSlug extracts owner and repository name from the configured git remote URL.
func GitRemoteRepoSlug(ctx context.Context, root, remote string) (owner, repo string, err error) {
	if strings.TrimSpace(remote) == "" {
		remote = "origin"
	}
	raw, err := runGit(ctx, root, nil, nil, "remote", "get-url", remote)
	if err != nil {
		return "", "", err
	}
	return ParseRepoSlugFromURL(strings.TrimSpace(raw))
}

// ParseRepoSlugFromURL extracts (owner, repo) from HTTPS, SSH, or SCP-style git URLs.
func ParseRepoSlugFromURL(rawURL string) (owner, repo string, err error) {
	u := strings.TrimSpace(rawURL)
	u = strings.TrimSuffix(u, "/")
	u = strings.TrimSuffix(u, ".git")
	var pathPart string
	switch {
	case strings.Contains(u, "://"):
		idx := strings.Index(u, "://")
		rest := u[idx+3:]
		slash := strings.IndexByte(rest, '/')
		if slash < 0 {
			return "", "", fmt.Errorf("invalid remote url %q", rawURL)
		}
		pathPart = rest[slash+1:]
	case strings.Contains(u, ":"):
		_, pathPart, _ = strings.Cut(u, ":")
	default:
		return "", "", fmt.Errorf("invalid remote url %q", rawURL)
	}
	pathPart = strings.Trim(pathPart, "/")
	parts := strings.Split(pathPart, "/")
	if len(parts) < 2 {
		return "", "", fmt.Errorf("could not parse owner/repo from %q", rawURL)
	}
	owner = parts[len(parts)-2]
	repo = parts[len(parts)-1]
	if owner == "" || repo == "" || owner == ".." || repo == ".." {
		return "", "", fmt.Errorf("invalid owner/repo in %q", rawURL)
	}
	return owner, repo, nil
}

func isAllowedCloneURL(u string) bool {
	low := strings.ToLower(u)
	if strings.HasPrefix(low, "https://") || strings.HasPrefix(low, "http://") || strings.HasPrefix(low, "ssh://") || strings.HasPrefix(u, "git@") {
		return true
	}
	// Permit existing local filesystem repositories for local workflows and automated tests.
	if fi, err := os.Stat(u); err == nil && fi.IsDir() {
		return true
	}
	return false
}

func validateRefArg(v, label string) error {
	s := strings.TrimSpace(v)
	if s == "" || len(s) > 128 || strings.HasPrefix(s, "-") || strings.Contains(s, "..") || strings.ContainsAny(s, " \t\r\n") {
		return fmt.Errorf("invalid %s name", label)
	}
	return nil
}

func validateBranchName(branch string) error {
	return validateRefArg(branch, "branch")
}

// withAskPassEnv constructs an ephemeral 0700 GIT_ASKPASS script passing the token strictly via env vars.
func withAskPassEnv(auth GitAuth) ([]string, func(), error) {
	env := []string{"GIT_TERMINAL_PROMPT=0"}
	if p := strings.TrimSpace(auth.UpstreamProxy); p != "" {
		env = append(env, "HTTPS_PROXY="+p, "HTTP_PROXY="+p, "ALL_PROXY="+p)
	}
	tok := strings.TrimSpace(auth.Token)
	if tok == "" {
		return env, func() {}, nil
	}
	user := strings.TrimSpace(auth.Username)
	if user == "" {
		user = "x-access-token"
	}
	tmp, err := os.CreateTemp("", "mewhub-askpass-*")
	if err != nil {
		return nil, nil, fmt.Errorf("create askpass helper: %w", err)
	}
	scriptPath := tmp.Name()
	script := "#!/bin/sh\ncase \"$1\" in\n*Username*|*username*|*User*) printf '%s\\n' \"$MEWHUB_GIT_USER\" ;;\n*) printf '%s\\n' \"$MEWHUB_GIT_TOKEN\" ;;\nesac\n"
	if _, err := tmp.WriteString(script); err != nil {
		_ = tmp.Close()
		_ = os.Remove(scriptPath)
		return nil, nil, fmt.Errorf("write askpass helper: %w", err)
	}
	if err := tmp.Chmod(0o700); err != nil {
		_ = tmp.Close()
		_ = os.Remove(scriptPath)
		return nil, nil, fmt.Errorf("chmod askpass helper: %w", err)
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(scriptPath)
		return nil, nil, fmt.Errorf("close askpass helper: %w", err)
	}
	env = append(env,
		"GIT_ASKPASS="+scriptPath,
		"GIT_ASKPASS_REQUIRE=force",
		"MEWHUB_GIT_USER="+user,
		"MEWHUB_GIT_TOKEN="+tok,
	)
	if auth.EffectivePreferHTTPS() {
		host := SanitizeGitHost(auth.GitHost)
		env = append(env,
			"GIT_CONFIG_COUNT=2",
			"GIT_CONFIG_KEY_0=url.https://"+host+"/.insteadOf",
			"GIT_CONFIG_VALUE_0=git@"+host+":",
			"GIT_CONFIG_KEY_1=url.https://"+host+"/.insteadOf",
			"GIT_CONFIG_VALUE_1=ssh://git@"+host+"/",
		)
	}
	return env, func() { _ = os.Remove(scriptPath) }, nil
}

func scrubGitErr(err error, secret string) error {
	if err == nil || strings.TrimSpace(secret) == "" {
		return err
	}
	msg := strings.ReplaceAll(err.Error(), secret, "[REDACTED]")
	return errors.New(msg)
}

func validateTurnID(turnID string) error {
	if turnID == "" || len(turnID) > 128 {
		return errors.New("invalid turn_id")
	}
	for _, r := range turnID {
		if !((r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' || r == '.') {
			return fmt.Errorf("invalid character %q in turn_id", r)
		}
	}
	if strings.Contains(turnID, "..") {
		return errors.New("invalid turn_id sequence")
	}
	return nil
}

func runGit(ctx context.Context, root string, extraEnv []string, stdin io.Reader, args ...string) (string, error) {
	cmd := exec.CommandContext(ctx, "git", args...)
	cmd.Dir = root
	if len(extraEnv) > 0 {
		cmd.Env = append(os.Environ(), extraEnv...)
	}
	if stdin != nil {
		cmd.Stdin = stdin
	}
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(stderr.String())
		if msg == "" {
			msg = err.Error()
		}
		return "", fmt.Errorf("git %s: %s", strings.Join(args, " "), msg)
	}
	return stdout.String(), nil
}
