package vault

import (
	"bytes"
	"cmp"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	ModeMachineSealed = "machine_sealed"
	ModeRAMOnly       = "ram_only"

	vmkFileName       = "host-seal.key"
	vaultFileName     = "secrets.vault.enc"
	vaultPersistAAD   = "mewhub-vault-store-v1"
	vaultVersion      = 2
	defaultDeviceID   = "_default"
	cloudNodeDeviceID = "_cloud_node"
	minScrubSecretLen = 6
)

type storedEntityMeta struct {
	EntityID     string `json:"entity_id"`
	Kind         string `json:"kind"`
	HLC          string `json:"hlc,omitempty"`
	ContentHash  string `json:"content_hash"`
	WriterDevice string `json:"writer_device,omitempty"`
}

type pendingConflict struct {
	Conflict SyncConflict `json:"conflict"`
	Incoming SyncEntity   `json:"incoming"`
}

type persistedVault struct {
	Version         int                              `json:"version"`
	Revision        int64                            `json:"revision"`
	UpdatedAt       int64                            `json:"updated_at"`
	Providers       map[string]ProviderEntry         `json:"providers"`
	ProviderAliases map[string]string                `json:"provider_aliases,omitempty"`
	MCPs            map[string]MCPEntry              `json:"mcps"`
	Searches        map[string]SearchEntry           `json:"searches"`
	Skills          map[string]SkillEntry            `json:"skills"`
	GitHubAuth      *GitHubAuthEntry                 `json:"github_auth,omitempty"`
	Meta            map[string]storedEntityMeta      `json:"meta"`
	Conflicts       map[string]pendingConflict       `json:"conflicts"`
	DeviceContribs  map[string]map[string]SyncEntity `json:"device_contribs,omitempty"`
	DeviceHashes    map[string]map[string]string     `json:"device_hashes,omitempty"`
}

type contribRef struct {
	deviceID  string
	scopedKey string
}

type incomingProviderRecord struct {
	deviceID  string
	scopedKey string
	entryID   string
	entityID  string
	rawKeys   []string
}

type providerContribItem struct {
	deviceID  string
	scopedKey string
	entity    SyncEntity
	entry     ProviderEntry
}

type mcpContribItem struct {
	deviceID  string
	scopedKey string
	entity    SyncEntity
	entry     MCPEntry
}

type searchContribItem struct {
	deviceID  string
	scopedKey string
	entity    SyncEntity
	entry     SearchEntry
}

type skillContribItem struct {
	deviceID  string
	scopedKey string
	entity    SyncEntity
	entry     SkillEntry
}

type githubContribItem struct {
	deviceID  string
	scopedKey string
	entity    SyncEntity
	entry     GitHubAuthEntry
}

// Store holds synced provider credentials, MCP headers, search configs, and
// skills either sealed to disk with a local VMK ("machine_sealed") or strictly
// in RAM ("ram_only").
type Store struct {
	mu       sync.RWMutex
	vaultDir string
	mode     string
	locked   bool
	vmk      []byte

	revision        int64
	updatedAt       int64
	providers       map[string]ProviderEntry
	providerAliases map[string]string
	providerSources map[string][]string
	mcps            map[string]MCPEntry
	searches        map[string]SearchEntry
	skills          map[string]SkillEntry
	githubAuth      *GitHubAuthEntry
	meta            map[string]storedEntityMeta
	conflicts       map[string]pendingConflict
	deviceContribs  map[string]map[string]SyncEntity
	deviceHashes    map[string]map[string]string
}

// NewStore creates or opens a vault store in vaultDir using the requested mode
// ("machine_sealed" or "ram_only").
func NewStore(vaultDir string, mode string) (*Store, error) {
	mode = strings.ToLower(strings.TrimSpace(mode))
	if mode == "" {
		mode = ModeMachineSealed
	}
	if mode != ModeMachineSealed && mode != ModeRAMOnly {
		return nil, fmt.Errorf("vault: unsupported mode %q", mode)
	}

	s := &Store{
		vaultDir:        vaultDir,
		mode:            mode,
		providers:       make(map[string]ProviderEntry),
		providerAliases: make(map[string]string),
		providerSources: make(map[string][]string),
		mcps:            make(map[string]MCPEntry),
		searches:        make(map[string]SearchEntry),
		skills:          make(map[string]SkillEntry),
		meta:            make(map[string]storedEntityMeta),
		conflicts:       make(map[string]pendingConflict),
		deviceContribs:  make(map[string]map[string]SyncEntity),
		deviceHashes:    make(map[string]map[string]string),
	}

	if mode == ModeRAMOnly {
		return s, nil
	}

	if strings.TrimSpace(vaultDir) == "" {
		return nil, errors.New("vault: vaultDir is required for machine_sealed mode")
	}
	if err := os.MkdirAll(vaultDir, 0o700); err != nil {
		return nil, fmt.Errorf("vault: create dir %q: %w", vaultDir, err)
	}

	vmk, err := loadOrCreateVMK(filepath.Join(vaultDir, vmkFileName))
	if err != nil {
		return nil, err
	}
	s.vmk = vmk

	encPath := filepath.Join(vaultDir, vaultFileName)
	if _, err := os.Stat(encPath); err == nil {
		if err := s.loadLocked(encPath); err != nil {
			return nil, err
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, fmt.Errorf("vault: stat encrypted store: %w", err)
	}

	return s, nil
}

// Summary returns non-sensitive counts and revision metadata for the vault.
func (s *Store) Summary() VaultSummary {
	s.mu.RLock()
	defer s.mu.RUnlock()
	totalKeys := 0
	for _, p := range s.providers {
		totalKeys += len(p.Keys)
	}
	deviceCount := 0
	for devID, entries := range s.deviceContribs {
		if devID == cloudNodeDeviceID {
			continue
		}
		if len(entries) > 0 {
			deviceCount++
		}
	}
	return VaultSummary{
		Mode:          s.mode,
		Locked:        s.locked,
		Revision:      s.revision,
		ProviderCount: len(s.providers),
		TotalKeyCount: totalKeys,
		DeviceCount:   deviceCount,
		MCPCount:      len(s.mcps),
		SearchCount:   len(s.searches),
		SkillCount:    len(s.skills),
		HasGitHubAuth: s.githubAuth != nil && strings.TrimSpace(s.githubAuth.Token) != "",
		ConflictCount: len(s.conflicts),
		UpdatedAt:     s.updatedAt,
	}
}

// ResolveProviderID follows provider alias mappings (with cycle guard) and
// returns the canonical provider ID.
func (s *Store) ResolveProviderID(id string) string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.resolveProviderIDLocked(id)
}

func (s *Store) resolveProviderIDLocked(id string) string {
	cur := strings.TrimSpace(id)
	if cur == "" {
		return ""
	}
	visited := make(map[string]struct{})
	for {
		if _, seen := visited[cur]; seen {
			return cur
		}
		visited[cur] = struct{}{}
		next, ok := s.providerAliases[cur]
		if !ok || strings.TrimSpace(next) == "" || next == cur {
			return cur
		}
		cur = strings.TrimSpace(next)
	}
}

// ProviderInventory returns non-secret provider metadata, masked keys,
// deterministic key fingerprints, aliases, and contributing device IDs sorted
// by canonical provider ID.
func (s *Store) ProviderInventory() []VaultProviderInventory {
	s.mu.RLock()
	defer s.mu.RUnlock()

	ids := make([]string, 0, len(s.providers))
	for id := range s.providers {
		ids = append(ids, id)
	}
	sort.Strings(ids)

	aliasesByCanon := s.aliasesByCanonicalLocked()
	out := make([]VaultProviderInventory, 0, len(ids))
	for _, id := range ids {
		p := s.providers[id]
		masked := make([]string, 0, len(p.Keys))
		fps := make([]string, 0, len(p.Keys))
		for _, k := range p.Keys {
			masked = append(masked, maskSecret(k))
			if fp := KeyFingerprint(k); fp != "" {
				fps = append(fps, fp)
			}
		}
		var sources []string
		if src := s.providerSources[id]; len(src) > 0 {
			sources = append([]string(nil), src...)
		}
		var models []string
		var modelEntries []VaultModelSummary
		if len(p.Models) > 0 {
			seenModels := make(map[string]struct{}, len(p.Models))
			models = make([]string, 0, len(p.Models))
			modelEntries = make([]VaultModelSummary, 0, len(p.Models))
			for _, m := range p.Models {
				mid := strings.TrimSpace(m.ID)
				if mid == "" {
					continue
				}
				if _, dup := seenModels[mid]; dup {
					continue
				}
				seenModels[mid] = struct{}{}
				models = append(models, mid)
				display := strings.TrimSpace(m.DisplayName)
				if display == "" {
					display = mid
				}
				ctxLen := m.ContextLength
				if ctxLen <= 0 {
					ctxLen = 128000
				}
				modelEntries = append(modelEntries, VaultModelSummary{
					ID:              mid,
					LocalID:         strings.TrimSpace(m.LocalID),
					DisplayName:     display,
					ContextLength:   ctxLen,
					Reasoning:       m.Reasoning,
					Vision:          m.Vision,
					Tools:           m.Tools,
					ReasoningLevels: normalizeModelReasoningLevels(m.ReasoningLevels, mid, display),
				})
			}
		}
		out = append(out, VaultProviderInventory{
			ID:                p.ID,
			AliasIDs:          aliasesByCanon[id],
			Name:              p.Name,
			Kind:              p.Kind,
			BaseURL:           p.BaseURL,
			KeyCount:          len(p.Keys),
			MaskedKeys:        masked,
			KeyFingerprints:   fps,
			SourceDevices:     sources,
			ModelCount:        len(p.Models),
			Models:            models,
			ModelsFingerprint: ModelsFingerprint(p.Models),
			ModelEntries:      modelEntries,
		})
	}
	return out
}

// ApplySnapshot performs a device-scoped merge of entities into the vault and
// returns the new revision.
func (s *Store) ApplySnapshot(entities []SyncEntity) (int64, error) {
	rev, _, err := s.ApplySnapshotWithReport(entities, "")
	return rev, err
}

// ApplySnapshotWithReport replaces only the acting device's contribution with
// entities, preserves all other devices' contributions, deduplicates keys and
// compatible cross-device providers, and returns the resulting MergeReport.
func (s *Store) ApplySnapshotWithReport(entities []SyncEntity, writerDevice string) (int64, MergeReport, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	deviceID := sanitizeSyncDeviceID(writerDevice)
	if deviceID == "" {
		for _, e := range entities {
			if w := sanitizeSyncDeviceID(e.WriterDevice); w != "" {
				deviceID = w
				break
			}
		}
	}
	deviceID = normalizeDeviceID(deviceID)

	nextDevContrib := make(map[string]SyncEntity)
	var incomingProviders []incomingProviderRecord
	newHashes := make(map[string]string)

	for _, raw := range entities {
		if raw.Deleted {
			continue
		}
		normEnt, provRec, skip, err := normalizeIncomingEntity(raw, deviceID)
		if err != nil {
			return s.revision, MergeReport{}, err
		}
		if skip {
			continue
		}
		sKey := scopedEntityKey(normEnt.Kind, normEnt.EntityID)
		nextDevContrib[sKey] = normEnt
		newHashes[normEnt.EntityID] = normEnt.ContentHash
		if provRec != nil {
			incomingProviders = append(incomingProviders, *provRec)
		}
	}

	next := s.cloneStateLocked()

	// Clear old hashes recorded only for this device's prior snapshot entries.
	if prevDev, ok := next.deviceContribs[deviceID]; ok {
		for _, prevEnt := range prevDev {
			if _, stillPresent := newHashes[prevEnt.EntityID]; !stillPresent {
				next.deleteDeviceHashLocked(prevEnt.EntityID, deviceID)
			}
		}
	}
	if len(nextDevContrib) == 0 {
		delete(next.deviceContribs, deviceID)
	} else {
		next.deviceContribs[deviceID] = nextDevContrib
	}
	for entityID, hash := range newHashes {
		next.setDeviceHashLocked(entityID, deviceID, hash)
	}

	canonByContrib := next.rebuildFromContribsLocked()

	// Clear conflicts superseded by this device's fresh snapshot.
	for id, pc := range next.conflicts {
		if pc.Conflict.IncomingDevice == deviceID {
			delete(next.conflicts, id)
		}
	}

	report := next.buildMergeReportLocked(s.providers, s.providerAliases, incomingProviders, canonByContrib)

	if err := s.commitNextLocked(next, time.Now().UnixMilli()); err != nil {
		return s.revision, MergeReport{}, err
	}
	return s.revision, report, nil
}

// ApplySnapshotReplace destructively replaces the entire vault across all
// devices with entities (used by explicit ?mode=replace).
func (s *Store) ApplySnapshotReplace(entities []SyncEntity) (int64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	nextContribs := make(map[string]map[string]SyncEntity)
	nextHashes := make(map[string]map[string]string)

	for _, raw := range entities {
		if raw.Deleted {
			continue
		}
		devID := normalizeDeviceID(sanitizeSyncDeviceID(raw.WriterDevice))
		normEnt, _, skip, err := normalizeIncomingEntity(raw, devID)
		if err != nil {
			return s.revision, err
		}
		if skip {
			continue
		}
		sKey := scopedEntityKey(normEnt.Kind, normEnt.EntityID)
		if nextContribs[devID] == nil {
			nextContribs[devID] = make(map[string]SyncEntity)
		}
		nextContribs[devID][sKey] = normEnt
		if nextHashes[normEnt.EntityID] == nil {
			nextHashes[normEnt.EntityID] = make(map[string]string)
		}
		nextHashes[normEnt.EntityID][devID] = normEnt.ContentHash
	}

	// Never allow a client's ?mode=replace snapshot to wipe cloud-managed GitHub auth.
	if cloudEntries, ok := s.deviceContribs[cloudNodeDeviceID]; ok && len(cloudEntries) > 0 {
		cloned := make(map[string]SyncEntity, len(cloudEntries))
		for sKey, ent := range cloudEntries {
			cloned[sKey] = cloneSyncEntity(ent)
			if nextHashes[ent.EntityID] == nil {
				nextHashes[ent.EntityID] = make(map[string]string)
			}
			nextHashes[ent.EntityID][cloudNodeDeviceID] = ent.ContentHash
		}
		nextContribs[cloudNodeDeviceID] = cloned
	}

	next := &Store{
		vaultDir:        s.vaultDir,
		mode:            s.mode,
		locked:          s.locked,
		vmk:             s.vmk,
		revision:        s.revision,
		updatedAt:       s.updatedAt,
		providers:       make(map[string]ProviderEntry),
		providerAliases: make(map[string]string),
		providerSources: make(map[string][]string),
		mcps:            make(map[string]MCPEntry),
		searches:        make(map[string]SearchEntry),
		skills:          make(map[string]SkillEntry),
		meta:            make(map[string]storedEntityMeta),
		conflicts:       make(map[string]pendingConflict),
		deviceContribs:  nextContribs,
		deviceHashes:    nextHashes,
	}

	next.rebuildFromContribsLocked()

	if err := s.commitNextLocked(next, time.Now().UnixMilli()); err != nil {
		return s.revision, err
	}
	return s.revision, nil
}

// ApplyDelta applies incremental entity mutations and returns the new revision
// plus any multi-device write conflicts detected during merge.
func (s *Store) ApplyDelta(entities []SyncEntity) (int64, []SyncConflict, error) {
	rev, conflicts, _, err := s.ApplyDeltaWithReport(entities, "")
	return rev, conflicts, err
}

// ApplyDeltaWithReport applies incremental device-scoped entity mutations,
// skips spurious conflicts when BaseHash matches the acting device's own last
// pushed hash, enriches true conflicts with key overlap counts, and returns the
// resulting revision, conflicts, and MergeReport.
func (s *Store) ApplyDeltaWithReport(entities []SyncEntity, writerDevice string) (int64, []SyncConflict, MergeReport, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	type preparedDelta struct {
		entity     SyncEntity
		effWriter  string
		storageDev string
		scopedKey  string
		provRec    *incomingProviderRecord
		skip       bool
	}

	prepared := make([]preparedDelta, 0, len(entities))
	for _, raw := range entities {
		e := cloneSyncEntity(raw)
		e.Kind = normalizeEntityKind(e.Kind)
		e.EntityID = strings.TrimSpace(e.EntityID)
		if e.EntityID == "" {
			return s.revision, nil, MergeReport{}, errors.New("vault: delta entity missing entity_id")
		}
		e.ContentHash = ensureContentHash(e)

		effWriter := sanitizeSyncDeviceID(e.WriterDevice)
		if effWriter == "" {
			effWriter = sanitizeSyncDeviceID(writerDevice)
		}
		e.WriterDevice = effWriter
		storageDev := normalizeDeviceID(effWriter)

		if e.Deleted {
			prepared = append(prepared, preparedDelta{
				entity:     e,
				effWriter:  effWriter,
				storageDev: storageDev,
				scopedKey:  scopedEntityKey(e.Kind, e.EntityID),
			})
			continue
		}

		normEnt, provRec, skip, err := normalizeIncomingEntity(e, effWriter)
		if err != nil {
			return s.revision, nil, MergeReport{}, err
		}
		prepared = append(prepared, preparedDelta{
			entity:     normEnt,
			effWriter:  effWriter,
			storageDev: storageDev,
			scopedKey:  scopedEntityKey(normEnt.Kind, normEnt.EntityID),
			provRec:    provRec,
			skip:       skip,
		})
	}

	next := s.cloneStateLocked()

	var detected []SyncConflict
	var incomingProviders []incomingProviderRecord
	nowMs := time.Now().UnixMilli()

	for _, item := range prepared {
		e := item.entity
		if existingMeta, exists := next.meta[e.EntityID]; exists {
			diffContent := e.ContentHash != existingMeta.ContentHash
			diffDevice := item.effWriter != "" && existingMeta.WriterDevice != "" && item.effWriter != existingMeta.WriterDevice
			ownLastHash := next.getDeviceHashLocked(e.EntityID, item.storageDev)
			matchesOwnHash := e.BaseHash != "" && ownLastHash != "" && e.BaseHash == ownLastHash
			baseMismatch := e.BaseHash != "" && existingMeta.ContentHash != "" && e.BaseHash != existingMeta.ContentHash && !matchesOwnHash
			staleHLC := e.BaseHash == "" && e.HLC != "" && existingMeta.HLC != "" && compareHLC(e.HLC, existingMeta.HLC) < 0

			if diffContent && diffDevice && (baseMismatch || staleHLC) {
				conflict := SyncConflict{
					EntityID:       e.EntityID,
					Kind:           e.Kind,
					ExistingMask:   next.maskExistingLocked(e.EntityID, existingMeta.Kind),
					IncomingMask:   maskIncomingEntity(e),
					ExistingDevice: existingMeta.WriterDevice,
					IncomingDevice: item.effWriter,
					DetectedAt:     nowMs,
				}
				if e.Kind == "provider" {
					if exP, ok := next.lookupProviderByEntityIDLocked(e.EntityID); ok {
						if e.Deleted {
							exUnique, _ := deduplicateKeys(exP.Keys)
							conflict.ExistingKeyCount = len(exUnique)
						} else {
							var inP ProviderEntry
							if json.Unmarshal(e.Payload, &inP) == nil {
								shared, exCnt, inCnt, newCnt := computeConflictKeyCounts(exP, inP)
								conflict.SharedKeyCount = shared
								conflict.ExistingKeyCount = exCnt
								conflict.IncomingKeyCount = inCnt
								conflict.NewKeyCount = newCnt
							}
						}
					}
				}
				next.conflicts[e.EntityID] = pendingConflict{
					Conflict: conflict,
					Incoming: cloneSyncEntity(e),
				}
				detected = append(detected, conflict)
				continue
			}
		}

		if e.Deleted || item.skip {
			next.deleteContribKeyLocked(item.storageDev, item.scopedKey)
			next.deleteDeviceHashLocked(e.EntityID, item.storageDev)
		} else {
			if next.deviceContribs[item.storageDev] == nil {
				next.deviceContribs[item.storageDev] = make(map[string]SyncEntity)
			}
			next.deviceContribs[item.storageDev][item.scopedKey] = cloneSyncEntity(e)
			next.setDeviceHashLocked(e.EntityID, item.storageDev, e.ContentHash)
			if item.provRec != nil {
				incomingProviders = append(incomingProviders, *item.provRec)
			}
		}
		delete(next.conflicts, e.EntityID)
	}

	canonByContrib := next.rebuildFromContribsLocked()
	report := next.buildMergeReportLocked(s.providers, s.providerAliases, incomingProviders, canonByContrib)

	if err := s.commitNextLocked(next, nowMs); err != nil {
		return s.revision, nil, MergeReport{}, err
	}
	return s.revision, detected, report, nil
}

// RevokeEntities globally deletes all entities matching any of entityIDs across
// all devices in the vault (resolving provider aliases as well).
func (s *Store) RevokeEntities(entityIDs []string) error {
	s.mu.Lock()
	defer s.mu.Unlock()

	next := s.cloneStateLocked()
	for _, id := range entityIDs {
		id = strings.TrimSpace(id)
		if id == "" {
			continue
		}
		next.deleteGloballyLocked(id)
	}

	next.rebuildFromContribsLocked()
	return s.commitNextLocked(next, time.Now().UnixMilli())
}

// Wipe destroys all in-memory and on-disk vault data and returns a signed receipt.
func (s *Store) Wipe(nodeSigner ed25519.PrivateKey) (WipeReceipt, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	cleared := len(s.providers) + len(s.mcps) + len(s.searches) + len(s.skills)
	if s.githubAuth != nil {
		cleared++
	}
	s.providers = make(map[string]ProviderEntry)
	s.providerAliases = make(map[string]string)
	s.providerSources = make(map[string][]string)
	s.mcps = make(map[string]MCPEntry)
	s.searches = make(map[string]SearchEntry)
	s.skills = make(map[string]SkillEntry)
	s.githubAuth = nil
	s.meta = make(map[string]storedEntityMeta)
	s.conflicts = make(map[string]pendingConflict)
	s.deviceContribs = make(map[string]map[string]SyncEntity)
	s.deviceHashes = make(map[string]map[string]string)
	s.revision++
	wipedAt := time.Now().UnixMilli()
	s.updatedAt = wipedAt

	var wipeErr error
	if s.mode == ModeMachineSealed && s.vaultDir != "" {
		var removeErrs []error
		if err := secureRemoveFile(filepath.Join(s.vaultDir, vaultFileName)); err != nil && !errors.Is(err, os.ErrNotExist) {
			removeErrs = append(removeErrs, fmt.Errorf("vault: remove %s: %w", vaultFileName, err))
		}
		if err := secureRemoveFile(filepath.Join(s.vaultDir, vmkFileName)); err != nil && !errors.Is(err, os.ErrNotExist) {
			removeErrs = append(removeErrs, fmt.Errorf("vault: remove %s: %w", vmkFileName, err))
		}
		zeroBytes(s.vmk)
		s.vmk = nil
		wipeErr = errors.Join(removeErrs...)
	}

	receipt := WipeReceipt{
		WipedAt:         wipedAt,
		EntitiesCleared: cleared,
		Mode:            s.mode,
	}
	if len(nodeSigner) == ed25519.PrivateKeySize {
		msg := fmt.Sprintf("mewhub-wipe-v1:%d:%d:%s", receipt.WipedAt, receipt.EntitiesCleared, receipt.Mode)
		sig := ed25519.Sign(nodeSigner, []byte(msg))
		receipt.Sig = base64.RawURLEncoding.EncodeToString(sig)
	}
	return receipt, wipeErr
}

// GetProvider returns a deep copy of the provider matching id (or its canonical
// target if id is an alias).
func (s *Store) GetProvider(id string) (ProviderEntry, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	canonID := s.resolveProviderIDLocked(id)
	p, ok := s.providers[canonID]
	if !ok {
		return ProviderEntry{}, false
	}
	return cloneProvider(p), true
}

// ListProviders returns all active providers sorted by ID.
func (s *Store) ListProviders() []ProviderEntry {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]ProviderEntry, 0, len(s.providers))
	for _, p := range s.providers {
		out = append(out, cloneProvider(p))
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	return out
}

// GetMCP returns a deep copy of the MCP server with the given ID.
func (s *Store) GetMCP(id string) (MCPEntry, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	m, ok := s.mcps[id]
	if !ok {
		return MCPEntry{}, false
	}
	return cloneMCP(m), true
}

// ListMCPs returns all active MCP entries sorted by ID.
func (s *Store) ListMCPs() []MCPEntry {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]MCPEntry, 0, len(s.mcps))
	for _, m := range s.mcps {
		out = append(out, cloneMCP(m))
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	return out
}

// GetSearch returns the active search configuration, selecting the entry with
// the most recent HLC (via compareHLCLatestFirst) and breaking ties by ID ascending.
func (s *Store) GetSearch() (SearchEntry, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if len(s.searches) == 0 {
		return SearchEntry{}, false
	}
	keys := make([]string, 0, len(s.searches))
	for k := range s.searches {
		keys = append(keys, k)
	}
	sort.Slice(keys, func(i, j int) bool {
		if c := compareHLCLatestFirst(s.searchHLCLocked(keys[i]), s.searchHLCLocked(keys[j])); c != 0 {
			return c < 0
		}
		return keys[i] < keys[j]
	})
	return s.searches[keys[0]], true
}

func (s *Store) searchHLCLocked(id string) string {
	best := ""
	for _, candidate := range []string{"search:" + id, id} {
		if m, ok := s.meta[candidate]; ok && normalizeEntityKind(m.Kind) == "search" {
			if compareHLCLatestFirst(m.HLC, best) < 0 {
				best = m.HLC
			}
		}
	}
	return best
}

// ListSkills returns all active skills sorted by ID.
func (s *Store) ListSkills() []SkillEntry {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]SkillEntry, 0, len(s.skills))
	for _, sk := range s.skills {
		out = append(out, sk)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	return out
}

// GetGitHubAuth returns a copy of the synced GitHub PAT and metadata if a token is configured.
func (s *Store) GetGitHubAuth() (GitHubAuthEntry, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if s.githubAuth == nil || strings.TrimSpace(s.githubAuth.Token) == "" {
		return GitHubAuthEntry{}, false
	}
	return *cloneGitHubAuth(s.githubAuth), true
}

// GetGitHubAuthConfig returns a copy of the active GitHub auth/Git config entry even if
// only commit identity or runtime flags are configured without a token.
func (s *Store) GetGitHubAuthConfig() (GitHubAuthEntry, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if s.githubAuth == nil {
		return GitHubAuthEntry{}, false
	}
	return *cloneGitHubAuth(s.githubAuth), true
}

// SetCloudGitHubAuth stores entry as a cloud-managed configuration under the synthetic
// "_cloud_node" contributor so background device sync snapshots never overwrite it,
// then rebuilds and atomically persists secrets.vault.enc.
func (s *Store) SetCloudGitHubAuth(entry GitHubAuthEntry, writerDevice string) (int64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	nowMs := time.Now().UnixMilli()
	cp := *cloneGitHubAuth(&entry)
	cp.CloudManaged = true
	cp.UpdatedAt = nowMs
	cp.UpdatedByDevice = strings.TrimSpace(writerDevice)
	if tok := strings.TrimSpace(cp.Token); tok != "" && strings.TrimSpace(cp.TokenKind) == "" {
		cp.TokenKind = ClassifyGitHubTokenKind(tok)
	}

	raw, err := json.Marshal(cp)
	if err != nil {
		return s.revision, fmt.Errorf("vault: encode cloud github_auth: %w", err)
	}
	ent := SyncEntity{
		EntityID:     "github_auth:default",
		Kind:         "github_auth",
		HLC:          fmt.Sprintf("%013d-0000-%s", nowMs, cloudNodeDeviceID),
		WriterDevice: cloudNodeDeviceID,
		Payload:      raw,
	}
	ent.ContentHash = ensureContentHash(ent)

	next := s.cloneStateLocked()
	if next.deviceContribs[cloudNodeDeviceID] == nil {
		next.deviceContribs[cloudNodeDeviceID] = make(map[string]SyncEntity)
	}
	next.deviceContribs[cloudNodeDeviceID]["github_auth:default"] = ent
	next.setDeviceHashLocked(ent.EntityID, cloudNodeDeviceID, ent.ContentHash)
	delete(next.conflicts, "github_auth:default")
	next.rebuildFromContribsLocked()

	if err := s.commitNextLocked(next, nowMs); err != nil {
		return s.revision, err
	}
	return s.revision, nil
}

// ClearCloudGitHubAuth removes github_auth entries from "_cloud_node" and every device
// contribution bucket so older clients' cached sync entities never ghost-resurrect a
// cleared token, then persists atomically.
func (s *Store) ClearCloudGitHubAuth() (int64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	next := s.cloneStateLocked()
	for devID, entries := range next.deviceContribs {
		for sKey, ent := range entries {
			if sKey == "github_auth:default" || normalizeEntityKind(ent.Kind) == "github_auth" {
				next.deleteDeviceHashLocked(ent.EntityID, devID)
				delete(entries, sKey)
			}
		}
		if len(entries) == 0 {
			delete(next.deviceContribs, devID)
		}
	}
	for entityID, pc := range next.conflicts {
		if entityID == "github_auth:default" || normalizeEntityKind(pc.Conflict.Kind) == "github_auth" {
			delete(next.conflicts, entityID)
		}
	}
	delete(next.deviceHashes, "github_auth:default")
	next.rebuildFromContribsLocked()

	if err := s.commitNextLocked(next, time.Now().UnixMilli()); err != nil {
		return s.revision, err
	}
	return s.revision, nil
}

// UpdateGitHubAuthVerification mutates verification metadata on the active GitHubAuthEntry
// in-place (and mirrors it into the backing deviceContribs entry, preferring "_cloud_node")
// and persists atomically if configured.
func (s *Store) UpdateGitHubAuthVerification(fn func(*GitHubAuthEntry)) error {
	if fn == nil {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.githubAuth == nil {
		return nil
	}

	next := s.cloneStateLocked()
	prevToken := strings.TrimSpace(next.githubAuth.Token)
	fn(next.githubAuth)
	raw, err := json.Marshal(*next.githubAuth)
	if err != nil {
		return fmt.Errorf("vault: encode verified github_auth: %w", err)
	}

	updatedContrib := false
	if cloudEntries, ok := next.deviceContribs[cloudNodeDeviceID]; ok {
		if ent, exists := cloudEntries["github_auth:default"]; exists && !ent.Deleted {
			ent.Payload = raw
			cloudEntries["github_auth:default"] = ent
			updatedContrib = true
		}
	}
	if !updatedContrib && prevToken != "" {
		for devID, entries := range next.deviceContribs {
			if devID == cloudNodeDeviceID {
				continue
			}
			for sKey, ent := range entries {
				if sKey != "github_auth:default" && normalizeEntityKind(ent.Kind) != "github_auth" {
					continue
				}
				var parsed GitHubAuthEntry
				if json.Unmarshal(ent.Payload, &parsed) == nil && strings.TrimSpace(parsed.Token) == prevToken {
					ent.Payload = raw
					entries[sKey] = ent
					break
				}
			}
		}
	}

	return s.commitNextLocked(next, time.Now().UnixMilli())
}

// ListConflicts returns all unresolved sync conflicts sorted by EntityID.
func (s *Store) ListConflicts() []SyncConflict {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]SyncConflict, 0, len(s.conflicts))
	for _, pc := range s.conflicts {
		out = append(out, pc.Conflict)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].EntityID < out[j].EntityID })
	return out
}

// ResolveConflict resolves an active conflict by entityID using one of:
// "keep_existing" (or "existing"/"local"), "keep_incoming" (or "incoming"/"remote"),
// "merge" (or "merge_dedup"/"combine"), or "delete" (or "revoke").
func (s *Store) ResolveConflict(entityID, resolution string) error {
	s.mu.Lock()
	defer s.mu.Unlock()

	pc, ok := s.conflicts[entityID]
	if !ok {
		return fmt.Errorf("vault: conflict %q not found", entityID)
	}

	next := s.cloneStateLocked()

	switch strings.ToLower(strings.TrimSpace(resolution)) {
	case "keep_existing", "existing", "local":
		delete(next.conflicts, entityID)

	case "keep_incoming", "incoming", "remote":
		incoming := cloneSyncEntity(pc.Incoming)
		incoming.Kind = normalizeEntityKind(incoming.Kind)
		if incoming.EntityID == "" {
			incoming.EntityID = entityID
		}
		incoming.ContentHash = ensureContentHash(incoming)

		if incoming.Deleted {
			next.deleteGloballyLocked(entityID)
		} else {
			normEnt, _, skip, err := normalizeIncomingEntity(incoming, incoming.WriterDevice)
			if err != nil {
				return err
			}
			next.deleteGloballyLocked(entityID)
			if !skip {
				devID := normalizeDeviceID(normEnt.WriterDevice)
				sKey := scopedEntityKey(normEnt.Kind, normEnt.EntityID)
				if next.deviceContribs[devID] == nil {
					next.deviceContribs[devID] = make(map[string]SyncEntity)
				}
				next.deviceContribs[devID][sKey] = normEnt
				next.setDeviceHashLocked(normEnt.EntityID, devID, normEnt.ContentHash)
			}
		}
		delete(next.conflicts, entityID)
		next.rebuildFromContribsLocked()

	case "merge", "merge_dedup", "combine":
		incoming := cloneSyncEntity(pc.Incoming)
		incoming.Kind = normalizeEntityKind(incoming.Kind)
		if incoming.EntityID == "" {
			incoming.EntityID = entityID
		}
		incoming.ContentHash = ensureContentHash(incoming)
		if incoming.Deleted {
			delete(next.conflicts, entityID)
			break
		}
		switch incoming.Kind {
		case "provider":
			var inP ProviderEntry
			if err := json.Unmarshal(incoming.Payload, &inP); err != nil {
				return fmt.Errorf("vault: decode incoming provider conflict %q: %w", entityID, err)
			}
			rawID := stripKindPrefix(entityID, "provider")
			if inP.ID == "" {
				inP.ID = rawID
			}
			exP, hasExisting := next.lookupProviderByEntityIDLocked(entityID)
			var merged ProviderEntry
			if hasExisting {
				merged = cloneProvider(exP)
				mergeProviderEntries(&merged, inP)
			} else {
				merged = cloneProvider(inP)
				merged.Keys, _ = deduplicateKeys(merged.Keys)
			}
			inDev := normalizeDeviceID(incoming.WriterDevice)
			exDev := normalizeDeviceID(pc.Conflict.ExistingDevice)
			sKey := scopedEntityKey("provider", merged.ID)
			if next.deviceContribs[inDev] == nil {
				next.deviceContribs[inDev] = make(map[string]SyncEntity)
			}
			// Preserve any keys/headers/models already contributed by inDev so conflict merge never drops them.
			if prevInEnt, exists := next.deviceContribs[inDev][sKey]; exists && !prevInEnt.Deleted {
				var prevInP ProviderEntry
				if json.Unmarshal(prevInEnt.Payload, &prevInP) == nil {
					mergedIn := cloneProvider(prevInP)
					mergeProviderEntries(&mergedIn, inP)
					inP = mergedIn
				}
			}
			if hasExisting {
				// Keep existing canonical endpoint so cross-device rebuild preserves it.
				inP.ID = exP.ID
				inP.Kind = exP.Kind
				inP.BaseURL = exP.BaseURL
				inP.ChatPath = exP.ChatPath
				inP.ResponsesPath = exP.ResponsesPath
				inP.UseResponsesAPI = exP.UseResponsesAPI
				inP.Vertex = exP.Vertex
			}
			inP.Keys, _ = deduplicateKeys(inP.Keys)
			// Ensure existing state is anchored under its owning device so merge survives rebuild.
			if hasExisting {
				if inDev == exDev {
					inP = cloneProvider(merged)
				} else {
					if next.deviceContribs[exDev] == nil {
						next.deviceContribs[exDev] = make(map[string]SyncEntity)
					}
					if _, exists := next.deviceContribs[exDev][sKey]; !exists {
						if raw, err := json.Marshal(exP); err == nil {
							next.deviceContribs[exDev][sKey] = SyncEntity{
								EntityID:     entityID,
								Kind:         "provider",
								WriterDevice: pc.Conflict.ExistingDevice,
								Payload:      raw,
							}
						}
					}
				}
			}
			inEnt := cloneSyncEntity(incoming)
			if raw, err := json.Marshal(inP); err == nil {
				inEnt.Payload = raw
			}
			next.deviceContribs[inDev][sKey] = inEnt
			next.setDeviceHashLocked(incoming.EntityID, inDev, incoming.ContentHash)
			next.rebuildFromContribsLocked()
			delete(next.conflicts, entityID)

		case "mcp":
			var inM MCPEntry
			if err := json.Unmarshal(incoming.Payload, &inM); err != nil {
				return fmt.Errorf("vault: decode incoming mcp conflict %q: %w", entityID, err)
			}
			rawID := stripKindPrefix(entityID, "mcp")
			if inM.ID == "" {
				inM.ID = rawID
			}
			normEnt, _, _, err := normalizeIncomingEntity(incoming, incoming.WriterDevice)
			if err != nil {
				return err
			}
			exM, hasEx := next.mcps[inM.ID]
			inDev := normalizeDeviceID(normEnt.WriterDevice)
			sKey := scopedEntityKey("mcp", inM.ID)
			if next.deviceContribs[inDev] == nil {
				next.deviceContribs[inDev] = make(map[string]SyncEntity)
			}
			if hasEx {
				merged := cloneMCP(exM)
				mergeMCPEntries(&merged, inM)
				if raw, err := json.Marshal(merged); err == nil {
					normEnt.Payload = raw
				}
			}
			next.deviceContribs[inDev][sKey] = normEnt
			next.setDeviceHashLocked(normEnt.EntityID, inDev, normEnt.ContentHash)
			next.rebuildFromContribsLocked()
			delete(next.conflicts, entityID)

		default:
			return fmt.Errorf("vault: merge resolution not supported for entity kind %q", pc.Conflict.Kind)
		}

	case "delete", "revoke":
		next.deleteGloballyLocked(entityID)
		delete(next.conflicts, entityID)
		next.rebuildFromContribsLocked()

	default:
		return fmt.Errorf("vault: unknown conflict resolution %q", resolution)
	}

	return s.commitNextLocked(next, time.Now().UnixMilli())
}

// AllActiveSecrets returns a deduplicated list of all secret material currently
// held in the vault for feeding into Scrubber.
func (s *Store) AllActiveSecrets() []string {
	s.mu.RLock()
	defer s.mu.RUnlock()

	seen := make(map[string]struct{})
	add := func(v string) {
		v = strings.TrimSpace(v)
		if len(v) < minScrubSecretLen {
			return
		}
		seen[v] = struct{}{}
		// Also extract token portion from "Bearer <token>" or "Basic <token>".
		lower := strings.ToLower(v)
		for _, prefix := range []string{"bearer ", "basic ", "token "} {
			if strings.HasPrefix(lower, prefix) {
				tok := strings.TrimSpace(v[len(prefix):])
				if len(tok) >= minScrubSecretLen {
					seen[tok] = struct{}{}
				}
			}
		}
	}

	for _, p := range s.providers {
		for _, k := range p.Keys {
			add(k)
		}
		for _, v := range p.SecretHeaders {
			add(v)
		}
		for k, v := range p.Headers {
			if isSensitiveHeaderName(k) {
				add(v)
			}
		}
		if rawProxy := strings.TrimSpace(p.UpstreamProxy); rawProxy != "" {
			if u, err := url.Parse(rawProxy); err == nil && u.User != nil {
				if pw, ok := u.User.Password(); ok {
					add(pw)
				}
			}
		}
		for _, m := range p.Models {
			for k, v := range m.Headers {
				if isSensitiveHeaderName(k) {
					add(v)
				}
			}
		}
	}

	for _, m := range s.mcps {
		for k, v := range m.Headers {
			if isSensitiveHeaderName(k) || len(strings.TrimSpace(v)) >= 12 {
				add(v)
			}
		}
	}

	for _, se := range s.searches {
		add(se.APIKey)
	}

	if s.githubAuth != nil {
		add(s.githubAuth.Token)
	}

	out := make([]string, 0, len(seen))
	for k := range seen {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

func (s *Store) rebuildFromContribsLocked() map[contribRef]string {
	prevCanonProviders := make(map[string]struct{}, len(s.providers))
	for id := range s.providers {
		prevCanonProviders[id] = struct{}{}
	}
	prevAliases := maps.Clone(s.providerAliases)
	prevMeta := maps.Clone(s.meta)

	prevMCPIDs := make(map[string]struct{}, len(s.mcps))
	for id := range s.mcps {
		prevMCPIDs[id] = struct{}{}
	}
	prevSkillIDs := make(map[string]struct{}, len(s.skills))
	for id := range s.skills {
		prevSkillIDs[id] = struct{}{}
	}

	var (
		provItems   []providerContribItem
		mcpItems    []mcpContribItem
		searchItems []searchContribItem
		skillItems  []skillContribItem
		ghItems     []githubContribItem
	)

	for devID, entries := range s.deviceContribs {
		for sKey, ent := range entries {
			if ent.Deleted {
				continue
			}
			kind := normalizeEntityKind(ent.Kind)
			switch kind {
			case "provider":
				var p ProviderEntry
				if json.Unmarshal(ent.Payload, &p) != nil {
					continue
				}
				if p.ID == "" {
					p.ID = stripKindPrefix(ent.EntityID, "provider")
				}
				p.Keys, _ = deduplicateKeys(p.Keys)
				provItems = append(provItems, providerContribItem{
					deviceID:  devID,
					scopedKey: sKey,
					entity:    ent,
					entry:     p,
				})
			case "mcp":
				var m MCPEntry
				if json.Unmarshal(ent.Payload, &m) != nil {
					continue
				}
				if m.ID == "" {
					m.ID = stripKindPrefix(ent.EntityID, "mcp")
				}
				mcpItems = append(mcpItems, mcpContribItem{
					deviceID:  devID,
					scopedKey: sKey,
					entity:    ent,
					entry:     m,
				})
			case "search":
				var se SearchEntry
				if json.Unmarshal(ent.Payload, &se) != nil {
					continue
				}
				if se.ID == "" {
					se.ID = stripKindPrefix(ent.EntityID, "search")
					if se.ID == "" {
						se.ID = "default"
					}
				}
				searchItems = append(searchItems, searchContribItem{
					deviceID:  devID,
					scopedKey: sKey,
					entity:    ent,
					entry:     se,
				})
			case "skill":
				var sk SkillEntry
				if json.Unmarshal(ent.Payload, &sk) != nil {
					continue
				}
				if sk.ID == "" {
					sk.ID = stripKindPrefix(ent.EntityID, "skill")
				}
				skillItems = append(skillItems, skillContribItem{
					deviceID:  devID,
					scopedKey: sKey,
					entity:    ent,
					entry:     sk,
				})
			case "github_auth":
				var gh GitHubAuthEntry
				if json.Unmarshal(ent.Payload, &gh) != nil {
					continue
				}
				isCloud := devID == cloudNodeDeviceID
				if !isCloud {
					gh.CloudManaged = false
				}
				if !isCloud && strings.TrimSpace(gh.Token) == "" && strings.TrimSpace(gh.AuthorName) == "" && strings.TrimSpace(gh.Email) == "" {
					continue
				}
				ghItems = append(ghItems, githubContribItem{
					deviceID:  devID,
					scopedKey: sKey,
					entity:    ent,
					entry:     gh,
				})
			}
		}
	}

	nextProviders := make(map[string]ProviderEntry)
	nextAliases := make(map[string]string)
	nextMeta := make(map[string]storedEntityMeta)
	canonDevices := make(map[string]map[string]struct{})
	canonOrder := make([]string, 0)
	canonByContrib := make(map[contribRef]string)

	// Sort deterministically: existing canonical IDs stay canonical, then canonical
	// owner device from prevMeta (preserving key order across updates), then earliest
	// non-empty HLC, then deviceID, entry.ID, scopedKey.
	sort.Slice(provItems, func(i, j int) bool {
		a, b := provItems[i], provItems[j]
		_, aPrev := prevCanonProviders[a.entry.ID]
		_, bPrev := prevCanonProviders[b.entry.ID]
		if aPrev != bPrev {
			return aPrev
		}
		aOwner := false
		if pm, ok := prevMeta[a.entity.EntityID]; ok && pm.WriterDevice != "" && a.entity.WriterDevice == pm.WriterDevice {
			aOwner = true
		}
		bOwner := false
		if pm, ok := prevMeta[b.entity.EntityID]; ok && pm.WriterDevice != "" && b.entity.WriterDevice == pm.WriterDevice {
			bOwner = true
		}
		if aOwner != bOwner {
			return aOwner
		}
		if c := compareHLCEarliestFirst(a.entity.HLC, b.entity.HLC); c != 0 {
			return c < 0
		}
		if a.deviceID != b.deviceID {
			return a.deviceID < b.deviceID
		}
		if a.entry.ID != b.entry.ID {
			return a.entry.ID < b.entry.ID
		}
		return a.scopedKey < b.scopedKey
	})

	recordCanonDevice := func(canonID, devID string) {
		if canonDevices[canonID] == nil {
			canonDevices[canonID] = make(map[string]struct{})
		}
		canonDevices[canonID][devID] = struct{}{}
	}
	setMetaIfAbsent := func(ent SyncEntity, kind string) {
		if _, exists := nextMeta[ent.EntityID]; !exists {
			nextMeta[ent.EntityID] = storedEntityMeta{
				EntityID:     ent.EntityID,
				Kind:         kind,
				HLC:          ent.HLC,
				ContentHash:  ensureContentHash(ent),
				WriterDevice: ent.WriterDevice,
			}
		}
	}

	for _, item := range provItems {
		in := item.entry
		matchedCanon := ""

		// Rule 1: Exact ID match (or previously recorded alias match) AND compatible kind + normalized base_url.
		if ex, ok := nextProviders[in.ID]; ok && compatibleProviderEndpoint(ex, in) {
			matchedCanon = in.ID
		} else if prevTarget := resolveAliasInMap(prevAliases, in.ID); prevTarget != "" && prevTarget != in.ID {
			if ex, ok := nextProviders[prevTarget]; ok && compatibleProviderEndpoint(ex, in) {
				matchedCanon = prevTarget
			}
		}

		// Rule 2: Cross-device semantic match (never collapse distinct IDs from the same device).
		if matchedCanon == "" {
			for _, exID := range canonOrder {
				if _, sameDev := canonDevices[exID][item.deviceID]; sameDev {
					continue
				}
				ex := nextProviders[exID]
				if semanticProviderMatch(ex, in) {
					matchedCanon = exID
					break
				}
			}
		}

		if matchedCanon != "" {
			merged := nextProviders[matchedCanon]
			mergeProviderEntries(&merged, in)
			nextProviders[matchedCanon] = merged
			if in.ID != matchedCanon {
				nextAliases[in.ID] = matchedCanon
			}
			recordCanonDevice(matchedCanon, item.deviceID)
			canonByContrib[contribRef{deviceID: item.deviceID, scopedKey: item.scopedKey}] = matchedCanon
			setMetaIfAbsent(item.entity, "provider")
			continue
		}

		canonID := in.ID
		if _, taken := nextProviders[canonID]; taken {
			// Incompatible kind/base_url collision on exact ID across devices: preserve both.
			canonID = disambiguateProviderID(in.ID, item.deviceID, nextProviders)
		}
		cp := cloneProvider(in)
		cp.ID = canonID
		cp.Keys, _ = deduplicateKeys(cp.Keys)
		nextProviders[canonID] = cp
		canonOrder = append(canonOrder, canonID)
		recordCanonDevice(canonID, item.deviceID)
		canonByContrib[contribRef{deviceID: item.deviceID, scopedKey: item.scopedKey}] = canonID
		setMetaIfAbsent(item.entity, "provider")
	}

	nextSources := make(map[string][]string, len(canonDevices))
	for canonID, devSet := range canonDevices {
		list := make([]string, 0, len(devSet))
		for devID := range devSet {
			list = append(list, devID)
		}
		sort.Strings(list)
		nextSources[canonID] = list
	}

	// MCPs: latest HLC wins per ID; distinct IDs with same normalized URL+Transport deduplicate.
	nextMCPs := make(map[string]MCPEntry)
	mcpByID := make(map[string][]mcpContribItem)
	for _, it := range mcpItems {
		mcpByID[it.entry.ID] = append(mcpByID[it.entry.ID], it)
	}
	mcpIDOrder := make([]string, 0, len(mcpByID))
	for id := range mcpByID {
		mcpIDOrder = append(mcpIDOrder, id)
	}
	sort.Slice(mcpIDOrder, func(i, j int) bool {
		_, aPrev := prevMCPIDs[mcpIDOrder[i]]
		_, bPrev := prevMCPIDs[mcpIDOrder[j]]
		if aPrev != bPrev {
			return aPrev
		}
		return mcpIDOrder[i] < mcpIDOrder[j]
	})
	seenMCPURLTransport := make(map[string]string)
	for _, id := range mcpIDOrder {
		group := mcpByID[id]
		sort.Slice(group, func(i, j int) bool {
			if c := compareHLCLatestFirst(group[i].entity.HLC, group[j].entity.HLC); c != 0 {
				return c < 0
			}
			return group[i].deviceID < group[j].deviceID
		})
		winner := group[0]
		dedupKey := ""
		if u := normalizeBaseURL(winner.entry.URL); u != "" {
			dedupKey = u + "\x00" + strings.ToLower(strings.TrimSpace(winner.entry.Transport))
		}
		if dedupKey != "" {
			if exID, dup := seenMCPURLTransport[dedupKey]; dup {
				merged := nextMCPs[exID]
				mergeMCPEntries(&merged, winner.entry)
				nextMCPs[exID] = merged
				setMetaIfAbsent(winner.entity, "mcp")
				continue
			}
			seenMCPURLTransport[dedupKey] = winner.entry.ID
		}
		entry := cloneMCP(winner.entry)
		for _, other := range group[1:] {
			mergeMCPEntries(&entry, other.entry)
		}
		nextMCPs[entry.ID] = entry
		setMetaIfAbsent(winner.entity, "mcp")
	}

	// Searches: latest HLC wins per ID.
	nextSearches := make(map[string]SearchEntry)
	searchByID := make(map[string][]searchContribItem)
	for _, it := range searchItems {
		searchByID[it.entry.ID] = append(searchByID[it.entry.ID], it)
	}
	for id, group := range searchByID {
		sort.Slice(group, func(i, j int) bool {
			if c := compareHLCLatestFirst(group[i].entity.HLC, group[j].entity.HLC); c != 0 {
				return c < 0
			}
			return group[i].deviceID < group[j].deviceID
		})
		winner := group[0]
		nextSearches[id] = winner.entry
		setMetaIfAbsent(winner.entity, "search")
	}

	// Skills: latest HLC wins per ID; distinct IDs with same slug+identical content deduplicate.
	nextSkills := make(map[string]SkillEntry)
	skillByID := make(map[string][]skillContribItem)
	for _, it := range skillItems {
		skillByID[it.entry.ID] = append(skillByID[it.entry.ID], it)
	}
	skillIDOrder := make([]string, 0, len(skillByID))
	for id := range skillByID {
		skillIDOrder = append(skillIDOrder, id)
	}
	sort.Slice(skillIDOrder, func(i, j int) bool {
		_, aPrev := prevSkillIDs[skillIDOrder[i]]
		_, bPrev := prevSkillIDs[skillIDOrder[j]]
		if aPrev != bPrev {
			return aPrev
		}
		return skillIDOrder[i] < skillIDOrder[j]
	})
	seenSkillSlugContent := make(map[string]string)
	for _, id := range skillIDOrder {
		group := skillByID[id]
		sort.Slice(group, func(i, j int) bool {
			if c := compareHLCLatestFirst(group[i].entity.HLC, group[j].entity.HLC); c != 0 {
				return c < 0
			}
			return group[i].deviceID < group[j].deviceID
		})
		winner := group[0]
		slugKey := strings.ToLower(strings.TrimSpace(winner.entry.Slug))
		if slugKey != "" {
			dedupKey := slugKey + "\x00" + winner.entry.Content
			if _, dup := seenSkillSlugContent[dedupKey]; dup {
				setMetaIfAbsent(winner.entity, "skill")
				continue
			}
			seenSkillSlugContent[dedupKey] = winner.entry.ID
		}
		nextSkills[winner.entry.ID] = winner.entry
		setMetaIfAbsent(winner.entity, "skill")
	}

	// GitHubAuth: cloud-managed (_cloud_node) entries take precedence over device sync
	// snapshots; within the same tier latest HLC wins. If a device sync entry wins,
	// preserve AuthorName/Email/GitHost/PreferHTTPS/ConfigureGHCLI from other entries.
	var nextGH *GitHubAuthEntry
	if len(ghItems) > 0 {
		sort.Slice(ghItems, func(i, j int) bool {
			aCloud := ghItems[i].deviceID == cloudNodeDeviceID
			bCloud := ghItems[j].deviceID == cloudNodeDeviceID
			if aCloud != bCloud {
				return aCloud
			}
			if c := compareHLCLatestFirst(ghItems[i].entity.HLC, ghItems[j].entity.HLC); c != 0 {
				return c < 0
			}
			return ghItems[i].deviceID < ghItems[j].deviceID
		})
		cp := *cloneGitHubAuth(&ghItems[0].entry)
		isCloudWinner := ghItems[0].deviceID == cloudNodeDeviceID
		if !isCloudWinner {
			for _, item := range ghItems[1:] {
				if cp.AuthorName == "" && item.entry.AuthorName != "" {
					cp.AuthorName = item.entry.AuthorName
				}
				if cp.Email == "" && item.entry.Email != "" {
					cp.Email = item.entry.Email
				}
				if cp.GitHost == "" && item.entry.GitHost != "" {
					cp.GitHost = item.entry.GitHost
				}
				if cp.PreferHTTPS == nil && item.entry.PreferHTTPS != nil {
					v := *item.entry.PreferHTTPS
					cp.PreferHTTPS = &v
				}
				if cp.ConfigureGHCLI == nil && item.entry.ConfigureGHCLI != nil {
					v := *item.entry.ConfigureGHCLI
					cp.ConfigureGHCLI = &v
				}
			}
		}
		nextGH = &cp
		setMetaIfAbsent(ghItems[0].entity, "github_auth")
	}

	s.providers = nextProviders
	s.providerAliases = nextAliases
	s.providerSources = nextSources
	s.mcps = nextMCPs
	s.searches = nextSearches
	s.skills = nextSkills
	s.githubAuth = nextGH
	s.meta = nextMeta

	return canonByContrib
}

func (s *Store) buildMergeReportLocked(
	preProviders map[string]ProviderEntry,
	preAliases map[string]string,
	incoming []incomingProviderRecord,
	canonByContrib map[contribRef]string,
) MergeReport {
	var report MergeReport
	aliasesByCanon := s.aliasesByCanonicalLocked()

	grouped := make(map[string][]incomingProviderRecord)
	touched := make(map[string]struct{})
	for _, rec := range incoming {
		canonID := canonByContrib[contribRef{deviceID: rec.deviceID, scopedKey: rec.scopedKey}]
		if canonID == "" {
			canonID = s.resolveProviderIDLocked(rec.entryID)
		}
		grouped[canonID] = append(grouped[canonID], rec)
		touched[canonID] = struct{}{}
	}

	canonIDs := make([]string, 0, len(touched))
	for id := range touched {
		canonIDs = append(canonIDs, id)
	}
	sort.Strings(canonIDs)

	for _, canonID := range canonIDs {
		postP, ok := s.providers[canonID]
		if !ok {
			continue
		}
		preP, existedPre := preProviders[canonID]
		preKeySet := make(map[string]struct{}, len(preP.Keys))
		for _, k := range preP.Keys {
			if trimmed := strings.TrimSpace(k); trimmed != "" {
				preKeySet[trimmed] = struct{}{}
			}
		}

		seenIncoming := make(map[string]struct{})
		keysAdded := 0
		keysDedup := 0
		newAlias := false

		for _, rec := range grouped[canonID] {
			if rec.entryID != canonID {
				prevTarget := resolveAliasInMap(preAliases, rec.entryID)
				if prevTarget != canonID {
					newAlias = true
				}
			}
			for _, rawK := range rec.rawKeys {
				trimmed := strings.TrimSpace(rawK)
				if trimmed == "" {
					continue
				}
				if _, dupIn := seenIncoming[trimmed]; dupIn {
					keysDedup++
					continue
				}
				seenIncoming[trimmed] = struct{}{}
				if _, inPre := preKeySet[trimmed]; inPre {
					keysDedup++
				} else {
					keysAdded++
				}
			}
		}

		if !existedPre {
			report.ProvidersAdded++
		} else if keysAdded > 0 || newAlias || keySetDiffers(preP.Keys, postP.Keys) {
			report.ProvidersMerged++
		} else {
			report.ProvidersUnchanged++
		}

		masked := make([]string, 0, len(postP.Keys))
		for _, k := range postP.Keys {
			masked = append(masked, maskSecret(k))
		}
		var sources []string
		if src := s.providerSources[canonID]; len(src) > 0 {
			sources = append([]string(nil), src...)
		}
		report.KeysAdded += keysAdded
		report.KeysDeduplicated += keysDedup
		report.MergedProviders = append(report.MergedProviders, MergedProviderReport{
			CanonicalID:      canonID,
			AliasIDs:         aliasesByCanon[canonID],
			Name:             postP.Name,
			Kind:             postP.Kind,
			BaseURL:          postP.BaseURL,
			KeysAdded:        keysAdded,
			KeysDeduplicated: keysDedup,
			KeysTotal:        len(postP.Keys),
			SourceDevices:    sources,
			MaskedKeys:       masked,
		})
	}

	for canonID, p := range s.providers {
		report.KeysTotal += len(p.Keys)
		if _, wasTouched := touched[canonID]; !wasTouched {
			if _, existedPre := preProviders[canonID]; existedPre {
				report.ProvidersPreservedOtherDevices++
			}
		}
	}

	return report
}

func (s *Store) aliasesByCanonicalLocked() map[string][]string {
	out := make(map[string][]string)
	for aliasID := range s.providerAliases {
		canonID := s.resolveProviderIDLocked(aliasID)
		if canonID != "" && canonID != aliasID {
			out[canonID] = append(out[canonID], aliasID)
		}
	}
	for canonID := range out {
		sort.Strings(out[canonID])
	}
	return out
}

func (s *Store) deleteGloballyLocked(id string) {
	delete(s.meta, id)
	delete(s.conflicts, id)

	rawProvider := stripKindPrefix(id, "provider")
	canonProvider := s.resolveProviderIDLocked(rawProvider)
	providerScopedKeys := map[string]struct{}{
		scopedEntityKey("provider", id):            {},
		scopedEntityKey("provider", rawProvider):   {},
		scopedEntityKey("provider", canonProvider): {},
	}
	for aliasID := range s.providerAliases {
		if s.resolveProviderIDLocked(aliasID) == canonProvider {
			providerScopedKeys[scopedEntityKey("provider", aliasID)] = struct{}{}
			delete(s.conflicts, "provider:"+aliasID)
			delete(s.conflicts, aliasID)
		}
	}

	lowID := strings.ToLower(id)
	isGitHub := lowID == "github_auth" || strings.HasPrefix(lowID, "github_auth:")
	targetKeys := map[string]struct{}{
		scopedEntityKey("mcp", id):    {},
		scopedEntityKey("search", id): {},
		scopedEntityKey("skill", id):  {},
	}
	for pk := range providerScopedKeys {
		targetKeys[pk] = struct{}{}
	}
	if isGitHub {
		targetKeys["github_auth:default"] = struct{}{}
	}

	for devID, entries := range s.deviceContribs {
		for sKey, ent := range entries {
			if ent.EntityID == id {
				delete(s.deviceHashes, ent.EntityID)
				delete(entries, sKey)
				continue
			}
			if _, match := targetKeys[sKey]; match {
				s.deleteDeviceHashLocked(ent.EntityID, devID)
				delete(entries, sKey)
			}
		}
		if len(entries) == 0 {
			delete(s.deviceContribs, devID)
		}
	}
	delete(s.deviceHashes, id)
	delete(s.deviceHashes, "provider:"+canonProvider)
	delete(s.deviceHashes, canonProvider)
	delete(s.conflicts, "provider:"+canonProvider)
	delete(s.conflicts, canonProvider)
}

func (s *Store) deleteContribKeyLocked(devID, sKey string) {
	entries := s.deviceContribs[devID]
	if entries == nil {
		return
	}
	delete(entries, sKey)
	if len(entries) == 0 {
		delete(s.deviceContribs, devID)
	}
}

func (s *Store) setDeviceHashLocked(entityID, devID, hash string) {
	if entityID == "" || hash == "" {
		return
	}
	if s.deviceHashes[entityID] == nil {
		s.deviceHashes[entityID] = make(map[string]string)
	}
	s.deviceHashes[entityID][devID] = hash
}

func (s *Store) getDeviceHashLocked(entityID, devID string) string {
	if m := s.deviceHashes[entityID]; m != nil {
		return m[devID]
	}
	return ""
}

func (s *Store) deleteDeviceHashLocked(entityID, devID string) {
	m := s.deviceHashes[entityID]
	if m == nil {
		return
	}
	delete(m, devID)
	if len(m) == 0 {
		delete(s.deviceHashes, entityID)
	}
}

func (s *Store) lookupProviderByEntityIDLocked(entityID string) (ProviderEntry, bool) {
	rawID := stripKindPrefix(entityID, "provider")
	if p, ok := s.providers[s.resolveProviderIDLocked(rawID)]; ok {
		return p, true
	}
	if p, ok := s.providers[s.resolveProviderIDLocked(entityID)]; ok {
		return p, true
	}
	return ProviderEntry{}, false
}

func (s *Store) seedContribsFromV1Locked() {
	s.deviceContribs = make(map[string]map[string]SyncEntity)
	s.deviceHashes = make(map[string]map[string]string)

	findMeta := func(kind, id string) (string, storedEntityMeta) {
		prefixed := kind + ":" + id
		if m, ok := s.meta[prefixed]; ok {
			return prefixed, m
		}
		if m, ok := s.meta[id]; ok {
			return id, m
		}
		if kind == "github_auth" {
			for k, m := range s.meta {
				if normalizeEntityKind(m.Kind) == "github_auth" {
					return k, m
				}
			}
			return "github_auth:default", storedEntityMeta{EntityID: "github_auth:default", Kind: "github_auth"}
		}
		return prefixed, storedEntityMeta{EntityID: prefixed, Kind: kind}
	}

	addContrib := func(kind, id, metaID string, meta storedEntityMeta, payload any) {
		raw, err := json.Marshal(payload)
		if err != nil {
			return
		}
		ent := SyncEntity{
			EntityID:     metaID,
			Kind:         kind,
			HLC:          meta.HLC,
			ContentHash:  meta.ContentHash,
			WriterDevice: meta.WriterDevice,
			Payload:      raw,
		}
		ent.ContentHash = ensureContentHash(ent)
		devID := normalizeDeviceID(meta.WriterDevice)
		if s.deviceContribs[devID] == nil {
			s.deviceContribs[devID] = make(map[string]SyncEntity)
		}
		s.deviceContribs[devID][scopedEntityKey(kind, id)] = ent
		s.setDeviceHashLocked(metaID, devID, ent.ContentHash)
	}

	for id, p := range s.providers {
		metaID, m := findMeta("provider", id)
		addContrib("provider", id, metaID, m, p)
	}
	for id, mcp := range s.mcps {
		metaID, m := findMeta("mcp", id)
		addContrib("mcp", id, metaID, m, mcp)
	}
	for id, se := range s.searches {
		metaID, m := findMeta("search", id)
		addContrib("search", id, metaID, m, se)
	}
	for id, sk := range s.skills {
		metaID, m := findMeta("skill", id)
		addContrib("skill", id, metaID, m, sk)
	}
	if s.githubAuth != nil && (s.githubAuth.CloudManaged || strings.TrimSpace(s.githubAuth.Token) != "" || strings.TrimSpace(s.githubAuth.AuthorName) != "" || strings.TrimSpace(s.githubAuth.Email) != "") {
		metaID, m := findMeta("github_auth", "default")
		if s.githubAuth.CloudManaged {
			m.WriterDevice = cloudNodeDeviceID
		}
		addContrib("github_auth", "default", metaID, m, *s.githubAuth)
	}
}

func (s *Store) maskExistingLocked(entityID, kind string) string {
	switch normalizeEntityKind(kind) {
	case "provider":
		if p, ok := s.lookupProviderByEntityIDLocked(entityID); ok {
			return maskProvider(p)
		}
	case "mcp":
		id := stripKindPrefix(entityID, "mcp")
		if m, ok := s.mcps[id]; ok {
			return fmt.Sprintf("mcp:%s (%s)", m.Name, m.URL)
		}
		if m, ok := s.mcps[entityID]; ok {
			return fmt.Sprintf("mcp:%s (%s)", m.Name, m.URL)
		}
	case "search":
		id := stripKindPrefix(entityID, "search")
		if se, ok := s.searches[id]; ok {
			return fmt.Sprintf("search:%s key=%s", se.Type, maskSecret(se.APIKey))
		}
		if se, ok := s.searches[entityID]; ok {
			return fmt.Sprintf("search:%s key=%s", se.Type, maskSecret(se.APIKey))
		}
	case "skill":
		id := stripKindPrefix(entityID, "skill")
		if sk, ok := s.skills[id]; ok {
			return fmt.Sprintf("skill:%s (%s)", sk.Slug, sk.Title)
		}
		if sk, ok := s.skills[entityID]; ok {
			return fmt.Sprintf("skill:%s (%s)", sk.Slug, sk.Title)
		}
	case "github_auth":
		if s.githubAuth != nil {
			return fmt.Sprintf("github_auth:%s token=%s", s.githubAuth.Username, maskSecret(s.githubAuth.Token))
		}
	}
	return fmt.Sprintf("%s:%s", kind, entityID)
}

func maskIncomingEntity(e SyncEntity) string {
	if e.Deleted {
		return "deleted"
	}
	switch normalizeEntityKind(e.Kind) {
	case "provider":
		var p ProviderEntry
		if json.Unmarshal(e.Payload, &p) == nil {
			return maskProvider(p)
		}
	case "mcp":
		var m MCPEntry
		if json.Unmarshal(e.Payload, &m) == nil {
			return fmt.Sprintf("mcp:%s (%s)", m.Name, m.URL)
		}
	case "search":
		var se SearchEntry
		if json.Unmarshal(e.Payload, &se) == nil {
			return fmt.Sprintf("search:%s key=%s", se.Type, maskSecret(se.APIKey))
		}
	case "skill":
		var sk SkillEntry
		if json.Unmarshal(e.Payload, &sk) == nil {
			return fmt.Sprintf("skill:%s (%s)", sk.Slug, sk.Title)
		}
	case "github_auth":
		var gh GitHubAuthEntry
		if json.Unmarshal(e.Payload, &gh) == nil {
			return fmt.Sprintf("github_auth:%s token=%s", gh.Username, maskSecret(gh.Token))
		}
	}
	return fmt.Sprintf("%s:%s", e.Kind, e.EntityID)
}

func maskProvider(p ProviderEntry) string {
	keySummary := "no-key"
	if len(p.Keys) > 0 {
		keySummary = fmt.Sprintf("%d key(s), first=%s", len(p.Keys), maskSecret(p.Keys[0]))
	}
	return fmt.Sprintf("provider:%s (%s, %s)", p.Name, p.BaseURL, keySummary)
}

func maskSecret(s string) string {
	s = strings.TrimSpace(s)
	if s == "" {
		return "(empty)"
	}
	if len(s) <= 8 {
		return "***"
	}
	return s[:4] + "***" + s[len(s)-4:]
}

func (s *Store) persistLocked() error {
	if s.mode != ModeMachineSealed {
		return nil
	}
	if len(s.vmk) != aes256KeyLen {
		vmk, err := loadOrCreateVMK(filepath.Join(s.vaultDir, vmkFileName))
		if err != nil {
			return err
		}
		s.vmk = vmk
	}

	payload := persistedVault{
		Version:         vaultVersion,
		Revision:        s.revision,
		UpdatedAt:       s.updatedAt,
		Providers:       s.providers,
		ProviderAliases: s.providerAliases,
		MCPs:            s.mcps,
		Searches:        s.searches,
		Skills:          s.skills,
		GitHubAuth:      s.githubAuth,
		Meta:            s.meta,
		Conflicts:       s.conflicts,
		DeviceContribs:  s.deviceContribs,
		DeviceHashes:    s.deviceHashes,
	}
	plain, err := json.Marshal(payload)
	if err != nil {
		return fmt.Errorf("vault: marshal state: %w", err)
	}
	defer zeroBytes(plain)

	block, err := aes.NewCipher(s.vmk)
	if err != nil {
		return fmt.Errorf("vault: init AES cipher: %w", err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return fmt.Errorf("vault: init AES-GCM: %w", err)
	}
	nonce := make([]byte, aesGCMNonceLen)
	if _, err := io.ReadFull(rand.Reader, nonce); err != nil {
		return fmt.Errorf("vault: generate persist nonce: %w", err)
	}
	sealed := gcm.Seal(nonce, nonce, plain, []byte(vaultPersistAAD))

	target := filepath.Join(s.vaultDir, vaultFileName)
	return atomicWriteFile(target, sealed, 0o600)
}

func (s *Store) loadLocked(encPath string) error {
	data, err := os.ReadFile(encPath)
	if err != nil {
		return fmt.Errorf("vault: read %q: %w", encPath, err)
	}
	if len(data) < aesGCMNonceLen+16 {
		return errors.New("vault: corrupted encrypted vault file")
	}

	block, err := aes.NewCipher(s.vmk)
	if err != nil {
		return fmt.Errorf("vault: init AES cipher: %w", err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return fmt.Errorf("vault: init AES-GCM: %w", err)
	}
	plain, err := gcm.Open(nil, data[:aesGCMNonceLen], data[aesGCMNonceLen:], []byte(vaultPersistAAD))
	if err != nil {
		return fmt.Errorf("vault: decrypt encrypted store: %w", err)
	}
	defer zeroBytes(plain)

	var pv persistedVault
	if err := json.Unmarshal(plain, &pv); err != nil {
		return fmt.Errorf("vault: decode decrypted store: %w", err)
	}

	s.revision = pv.Revision
	s.updatedAt = pv.UpdatedAt
	if pv.Providers != nil {
		s.providers = pv.Providers
	}
	if pv.ProviderAliases != nil {
		s.providerAliases = pv.ProviderAliases
	}
	if pv.MCPs != nil {
		s.mcps = pv.MCPs
	}
	if pv.Searches != nil {
		s.searches = pv.Searches
	}
	if pv.Skills != nil {
		s.skills = pv.Skills
	}
	s.githubAuth = pv.GitHubAuth
	if pv.Meta != nil {
		s.meta = pv.Meta
	}
	if pv.Conflicts != nil {
		s.conflicts = pv.Conflicts
	}
	if pv.DeviceContribs != nil {
		s.deviceContribs = pv.DeviceContribs
	}
	if pv.DeviceHashes != nil {
		s.deviceHashes = pv.DeviceHashes
	}

	hasLegacyData := len(s.providers) > 0 || len(s.mcps) > 0 || len(s.searches) > 0 || len(s.skills) > 0 || s.githubAuth != nil
	if pv.Version < vaultVersion || (len(s.deviceContribs) == 0 && hasLegacyData) {
		s.seedContribsFromV1Locked()
	}
	s.rebuildFromContribsLocked()
	return nil
}

func loadOrCreateVMK(path string) ([]byte, error) {
	if data, err := os.ReadFile(path); err == nil {
		if len(data) == aes256KeyLen {
			return data, nil
		}
		// Also tolerate hex-encoded or base64-encoded VMKs written by external tools.
		trimmed := strings.TrimSpace(string(data))
		if raw, err := hex.DecodeString(trimmed); err == nil && len(raw) == aes256KeyLen {
			return raw, nil
		}
		if raw, err := decodeBase64Flex(trimmed); err == nil && len(raw) == aes256KeyLen {
			return raw, nil
		}
		return nil, fmt.Errorf("vault: invalid VMK length in %q", path)
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, fmt.Errorf("vault: read VMK %q: %w", path, err)
	}

	vmk := make([]byte, aes256KeyLen)
	if _, err := io.ReadFull(rand.Reader, vmk); err != nil {
		return nil, fmt.Errorf("vault: generate VMK: %w", err)
	}
	if err := atomicWriteFile(path, vmk, 0o600); err != nil {
		return nil, fmt.Errorf("vault: write VMK: %w", err)
	}
	return vmk, nil
}

func atomicWriteFile(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, ".mewhub-vault-*.tmp")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()

	if err := tmp.Chmod(perm); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}

func secureRemoveFile(path string) error {
	info, err := os.Stat(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	if f, err := os.OpenFile(path, os.O_WRONLY, 0); err == nil {
		zeros := make([]byte, info.Size())
		_, _ = f.WriteAt(zeros, 0)
		_ = f.Sync()
		_ = f.Close()
	}
	return os.Remove(path)
}

func normalizeIncomingEntity(raw SyncEntity, writerDevice string) (SyncEntity, *incomingProviderRecord, bool, error) {
	e := cloneSyncEntity(raw)
	e.Kind = normalizeEntityKind(e.Kind)
	e.EntityID = strings.TrimSpace(e.EntityID)
	e.ContentHash = ensureContentHash(e)
	e.WriterDevice = sanitizeSyncDeviceID(e.WriterDevice)
	if e.WriterDevice == "" {
		e.WriterDevice = sanitizeSyncDeviceID(writerDevice)
	}
	storageDev := normalizeDeviceID(e.WriterDevice)

	switch e.Kind {
	case "provider":
		var entry ProviderEntry
		if err := json.Unmarshal(e.Payload, &entry); err != nil {
			return SyncEntity{}, nil, false, fmt.Errorf("vault: decode provider %q: %w", e.EntityID, err)
		}
		if entry.ID == "" {
			entry.ID = stripKindPrefix(e.EntityID, "provider")
		}
		if e.EntityID == "" {
			e.EntityID = entry.ID
		}
		rawKeys := append([]string(nil), entry.Keys...)
		entry.Keys, _ = deduplicateKeys(entry.Keys)
		normPayload, err := json.Marshal(entry)
		if err != nil {
			return SyncEntity{}, nil, false, fmt.Errorf("vault: encode provider %q: %w", e.EntityID, err)
		}
		e.Payload = normPayload
		rec := &incomingProviderRecord{
			deviceID:  storageDev,
			scopedKey: scopedEntityKey("provider", e.EntityID),
			entryID:   entry.ID,
			entityID:  e.EntityID,
			rawKeys:   rawKeys,
		}
		return e, rec, false, nil

	case "mcp":
		var entry MCPEntry
		if err := json.Unmarshal(e.Payload, &entry); err != nil {
			return SyncEntity{}, nil, false, fmt.Errorf("vault: decode mcp %q: %w", e.EntityID, err)
		}
		if entry.ID == "" {
			entry.ID = stripKindPrefix(e.EntityID, "mcp")
		}
		if e.EntityID == "" {
			e.EntityID = entry.ID
		}
		return e, nil, false, nil

	case "search":
		var entry SearchEntry
		if err := json.Unmarshal(e.Payload, &entry); err != nil {
			return SyncEntity{}, nil, false, fmt.Errorf("vault: decode search %q: %w", e.EntityID, err)
		}
		if entry.ID == "" {
			entry.ID = stripKindPrefix(e.EntityID, "search")
			if entry.ID == "" {
				entry.ID = "default"
			}
		}
		if e.EntityID == "" {
			e.EntityID = entry.ID
		}
		return e, nil, false, nil

	case "skill":
		var entry SkillEntry
		if err := json.Unmarshal(e.Payload, &entry); err != nil {
			return SyncEntity{}, nil, false, fmt.Errorf("vault: decode skill %q: %w", e.EntityID, err)
		}
		if entry.ID == "" {
			entry.ID = stripKindPrefix(e.EntityID, "skill")
		}
		if e.EntityID == "" {
			e.EntityID = entry.ID
		}
		return e, nil, false, nil

	case "github_auth":
		var entry GitHubAuthEntry
		if err := json.Unmarshal(e.Payload, &entry); err != nil {
			return SyncEntity{}, nil, false, fmt.Errorf("vault: decode github_auth %q: %w", e.EntityID, err)
		}
		if e.EntityID == "" {
			e.EntityID = "github_auth:default"
		}
		wasCloudManaged := entry.CloudManaged
		// Never allow untrusted sync payloads to claim cloud-managed authority.
		entry.CloudManaged = false
		normPayload, err := json.Marshal(entry)
		if err != nil {
			return SyncEntity{}, nil, false, fmt.Errorf("vault: encode github_auth %q: %w", e.EntityID, err)
		}
		e.Payload = normPayload
		if wasCloudManaged || strings.TrimSpace(raw.ContentHash) == "" {
			e.ContentHash = ""
			e.ContentHash = ensureContentHash(e)
		}
		if strings.TrimSpace(entry.Token) == "" && strings.TrimSpace(entry.AuthorName) == "" && strings.TrimSpace(entry.Email) == "" {
			return e, nil, true, nil
		}
		return e, nil, false, nil

	default:
		return SyncEntity{}, nil, false, fmt.Errorf("vault: unsupported entity kind %q", raw.Kind)
	}
}

// sanitizeSyncDeviceID prevents untrusted sync payloads or callers from
// claiming the reserved cloud-managed contributor ID ("_cloud_node").
func sanitizeSyncDeviceID(deviceID string) string {
	d := strings.TrimSpace(deviceID)
	if d == "" || d == cloudNodeDeviceID {
		return ""
	}
	return d
}

func normalizeDeviceID(deviceID string) string {
	d := strings.TrimSpace(deviceID)
	if d == "" {
		return defaultDeviceID
	}
	return d
}

func scopedEntityKey(kind, id string) string {
	k := normalizeEntityKind(kind)
	raw := strings.TrimSpace(stripKindPrefix(strings.TrimSpace(id), k))
	if k == "github_auth" {
		return "github_auth:default"
	}
	if raw == "" {
		return k + ":default"
	}
	return k + ":" + raw
}

func normalizeBaseURL(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if u, err := url.Parse(s); err == nil && u.Scheme != "" && u.Host != "" {
		scheme := strings.ToLower(u.Scheme)
		hostname := strings.ToLower(u.Hostname())
		port := u.Port()
		if (scheme == "http" && port == "80") || (scheme == "https" && port == "443") {
			port = ""
		}
		host := hostname
		if strings.Contains(hostname, ":") {
			host = "[" + hostname + "]"
		}
		if port != "" {
			host += ":" + port
		}
		u.Scheme = scheme
		u.Host = host
		u.Path = strings.TrimRight(u.Path, "/")
		u.RawPath = strings.TrimRight(u.RawPath, "/")
		return strings.TrimRight(u.String(), "/")
	}
	return strings.TrimRight(s, "/")
}

func normalizeEndpointPath(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if !strings.HasPrefix(s, "/") {
		s = "/" + s
	}
	return strings.TrimRight(s, "/")
}

func normalizeProviderKindForMatch(raw string) string {
	switch k := strings.ToLower(strings.TrimSpace(raw)); k {
	case "google", "gemini":
		return "google"
	case "anthropic", "claude":
		return "anthropic"
	case "openai_responses", "responses":
		return "openai_responses"
	case "openai_chat", "chat":
		return "openai_chat"
	default:
		return k
	}
}

func deduplicateKeys(keys []string) (unique []string, dupCount int) {
	if len(keys) == 0 {
		return nil, 0
	}
	seen := make(map[string]struct{}, len(keys))
	unique = make([]string, 0, len(keys))
	for _, k := range keys {
		trimmed := strings.TrimSpace(k)
		if trimmed == "" {
			continue
		}
		if _, ok := seen[trimmed]; ok {
			dupCount++
			continue
		}
		seen[trimmed] = struct{}{}
		unique = append(unique, trimmed)
	}
	if len(unique) == 0 {
		return nil, dupCount
	}
	return unique, dupCount
}

func sharedTrimmedKeyCount(a, b []string) int {
	au, _ := deduplicateKeys(a)
	bu, _ := deduplicateKeys(b)
	if len(au) == 0 || len(bu) == 0 {
		return 0
	}
	set := make(map[string]struct{}, len(au))
	for _, k := range au {
		set[k] = struct{}{}
	}
	shared := 0
	for _, k := range bu {
		if _, ok := set[k]; ok {
			shared++
		}
	}
	return shared
}

func computeConflictKeyCounts(existing, incoming ProviderEntry) (shared, existingCount, incomingCount, newCount int) {
	exUnique, _ := deduplicateKeys(existing.Keys)
	inUnique, _ := deduplicateKeys(incoming.Keys)
	existingCount = len(exUnique)
	incomingCount = len(inUnique)
	set := make(map[string]struct{}, existingCount)
	for _, k := range exUnique {
		set[k] = struct{}{}
	}
	for _, k := range inUnique {
		if _, ok := set[k]; ok {
			shared++
		} else {
			newCount++
		}
	}
	return shared, existingCount, incomingCount, newCount
}

func compatibleProviderEndpoint(a, b ProviderEntry) bool {
	ka := normalizeProviderKindForMatch(a.Kind)
	kb := normalizeProviderKindForMatch(b.Kind)
	if ka != "" && kb != "" && ka != kb {
		return false
	}
	ua := normalizeBaseURL(a.BaseURL)
	ub := normalizeBaseURL(b.BaseURL)
	if ua != "" && ub != "" && ua != ub {
		return false
	}
	return true
}

func semanticProviderMatch(existing, incoming ProviderEntry) bool {
	ka := normalizeProviderKindForMatch(existing.Kind)
	kb := normalizeProviderKindForMatch(incoming.Kind)
	if ka == "" || ka != kb {
		return false
	}
	ua := normalizeBaseURL(existing.BaseURL)
	ub := normalizeBaseURL(incoming.BaseURL)
	if ua == "" || ua != ub {
		return false
	}
	if existing.UseResponsesAPI != incoming.UseResponsesAPI {
		return false
	}
	if existing.Vertex != incoming.Vertex {
		return false
	}
	if normalizeEndpointPath(existing.ChatPath) != normalizeEndpointPath(incoming.ChatPath) {
		return false
	}
	if normalizeEndpointPath(existing.ResponsesPath) != normalizeEndpointPath(incoming.ResponsesPath) {
		return false
	}
	if sharedTrimmedKeyCount(existing.Keys, incoming.Keys) > 0 {
		return true
	}
	na := strings.ToLower(strings.TrimSpace(existing.Name))
	nb := strings.ToLower(strings.TrimSpace(incoming.Name))
	return na != "" && na == nb
}

func mergeProviderEntries(dst *ProviderEntry, src ProviderEntry) {
	if dst.Name == "" && src.Name != "" {
		dst.Name = src.Name
	}
	if dst.Kind == "" && src.Kind != "" {
		dst.Kind = src.Kind
	}
	if dst.BaseURL == "" && src.BaseURL != "" {
		dst.BaseURL = src.BaseURL
	}
	if dst.ChatPath == "" && src.ChatPath != "" {
		dst.ChatPath = src.ChatPath
	}
	if dst.ResponsesPath == "" && src.ResponsesPath != "" {
		dst.ResponsesPath = src.ResponsesPath
	}
	if dst.UpstreamProxy == "" && src.UpstreamProxy != "" {
		dst.UpstreamProxy = src.UpstreamProxy
	}

	combinedKeys := make([]string, 0, len(dst.Keys)+len(src.Keys))
	combinedKeys = append(combinedKeys, dst.Keys...)
	combinedKeys = append(combinedKeys, src.Keys...)
	dst.Keys, _ = deduplicateKeys(combinedKeys)

	for _, sm := range src.Models {
		matchIdx := -1
		for i := range dst.Models {
			dm := dst.Models[i]
			if (sm.ID != "" && dm.ID == sm.ID) || (sm.ID == "" && dm.ID == "" && sm.LocalID != "" && dm.LocalID == sm.LocalID) {
				matchIdx = i
				break
			}
		}
		if matchIdx < 0 {
			dst.Models = append(dst.Models, cloneModel(sm))
			continue
		}
		dm := &dst.Models[matchIdx]
		addAlias := func(alias string) {
			alias = strings.TrimSpace(alias)
			if alias == "" || alias == dm.LocalID || slices.Contains(dm.AliasLocalIDs, alias) {
				return
			}
			dm.AliasLocalIDs = append(dm.AliasLocalIDs, alias)
		}
		if sm.LocalID != "" {
			if dm.LocalID == "" {
				dm.LocalID = sm.LocalID
			} else if sm.LocalID != dm.LocalID {
				addAlias(sm.LocalID)
			}
		}
		for _, a := range sm.AliasLocalIDs {
			addAlias(a)
		}
		if dm.DisplayName == "" && sm.DisplayName != "" {
			dm.DisplayName = sm.DisplayName
		}
		if dm.ContextLength == 0 && sm.ContextLength > 0 {
			dm.ContextLength = sm.ContextLength
		}
		if sm.Reasoning {
			dm.Reasoning = true
		}
		if sm.Vision {
			dm.Vision = true
		}
		if sm.Tools {
			dm.Tools = true
		}
		if len(sm.ReasoningLevels) > 0 {
			if len(dm.ReasoningLevels) == 0 {
				dm.ReasoningLevels = normalizeModelReasoningLevels(sm.ReasoningLevels, dm.ID, dm.DisplayName)
			} else {
				combined := make([]string, 0, len(dm.ReasoningLevels)+len(sm.ReasoningLevels))
				combined = append(combined, dm.ReasoningLevels...)
				combined = append(combined, sm.ReasoningLevels...)
				dm.ReasoningLevels = normalizeModelReasoningLevels(combined, dm.ID, dm.DisplayName)
			}
		}
		if len(sm.Headers) > 0 {
			if dm.Headers == nil {
				dm.Headers = make(map[string]string, len(sm.Headers))
			}
			for k, v := range sm.Headers {
				dm.Headers[k] = v
			}
		}
		if len(sm.CustomBodies) > 0 {
			if dm.CustomBodies == nil {
				dm.CustomBodies = make(map[string]any, len(sm.CustomBodies))
			}
			for k, v := range deepCloneMap(sm.CustomBodies) {
				dm.CustomBodies[k] = v
			}
		}
	}

	if len(src.Headers) > 0 {
		if dst.Headers == nil {
			dst.Headers = make(map[string]string, len(src.Headers))
		}
		for k, v := range src.Headers {
			dst.Headers[k] = v
		}
	}
	if len(src.SecretHeaders) > 0 {
		if dst.SecretHeaders == nil {
			dst.SecretHeaders = make(map[string]string, len(src.SecretHeaders))
		}
		for k, v := range src.SecretHeaders {
			dst.SecretHeaders[k] = v
		}
	}
	if len(src.CustomBodies) > 0 {
		if dst.CustomBodies == nil {
			dst.CustomBodies = make(map[string]any, len(src.CustomBodies))
		}
		for k, v := range deepCloneMap(src.CustomBodies) {
			dst.CustomBodies[k] = v
		}
	}
}

func mergeMCPEntries(dst *MCPEntry, src MCPEntry) {
	if dst.Name == "" && src.Name != "" {
		dst.Name = src.Name
	}
	if dst.Transport == "" && src.Transport != "" {
		dst.Transport = src.Transport
	}
	for _, t := range src.DisabledTools {
		t = strings.TrimSpace(t)
		if t != "" && !slices.Contains(dst.DisabledTools, t) {
			dst.DisabledTools = append(dst.DisabledTools, t)
		}
	}
	if len(src.Headers) > 0 {
		if dst.Headers == nil {
			dst.Headers = make(map[string]string, len(src.Headers))
		}
		for k, v := range src.Headers {
			if _, exists := dst.Headers[k]; !exists {
				dst.Headers[k] = v
			}
		}
	}
}

func resolveAliasInMap(aliases map[string]string, id string) string {
	cur := strings.TrimSpace(id)
	if cur == "" || len(aliases) == 0 {
		return cur
	}
	visited := make(map[string]struct{})
	for {
		if _, seen := visited[cur]; seen {
			return cur
		}
		visited[cur] = struct{}{}
		next, ok := aliases[cur]
		if !ok || strings.TrimSpace(next) == "" || next == cur {
			return cur
		}
		cur = strings.TrimSpace(next)
	}
}

func disambiguateProviderID(baseID, devID string, taken map[string]ProviderEntry) string {
	candidate := baseID + "__" + devID
	if _, exists := taken[candidate]; !exists {
		return candidate
	}
	for i := 2; ; i++ {
		c := fmt.Sprintf("%s__%s_%d", baseID, devID, i)
		if _, exists := taken[c]; !exists {
			return c
		}
	}
}

func keySetDiffers(a, b []string) bool {
	au, _ := deduplicateKeys(a)
	bu, _ := deduplicateKeys(b)
	if len(au) != len(bu) {
		return true
	}
	set := make(map[string]struct{}, len(au))
	for _, k := range au {
		set[k] = struct{}{}
	}
	for _, k := range bu {
		if _, ok := set[k]; !ok {
			return true
		}
	}
	return false
}

func parseDecimalUint(s string) (uint64, bool) {
	if s == "" {
		return 0, false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return 0, false
		}
	}
	v, err := strconv.ParseUint(s, 10, 64)
	if err != nil {
		return 0, false
	}
	return v, true
}

func parseNumericHLC(s string) (ts uint64, counter uint64, device string, ok bool) {
	parts := strings.SplitN(s, ":", 3)
	if len(parts) < 2 {
		return 0, 0, "", false
	}
	ts, ok = parseDecimalUint(parts[0])
	if !ok {
		return 0, 0, "", false
	}
	counter, ok = parseDecimalUint(parts[1])
	if !ok {
		return 0, 0, "", false
	}
	if len(parts) == 3 {
		device = parts[2]
	}
	return ts, counter, device, true
}

func compareHLC(a, b string) int {
	a, b = strings.TrimSpace(a), strings.TrimSpace(b)
	if a == b {
		return 0
	}
	if aTs, aCtr, aDev, aOK := parseNumericHLC(a); aOK {
		if bTs, bCtr, bDev, bOK := parseNumericHLC(b); bOK {
			if c := cmp.Compare(aTs, bTs); c != 0 {
				return c
			}
			if c := cmp.Compare(aCtr, bCtr); c != 0 {
				return c
			}
			return cmp.Compare(aDev, bDev)
		}
	}
	return cmp.Compare(a, b)
}

func compareHLCEarliestFirst(a, b string) int {
	a, b = strings.TrimSpace(a), strings.TrimSpace(b)
	if a == b {
		return 0
	}
	if a != "" && b == "" {
		return -1
	}
	if a == "" && b != "" {
		return 1
	}
	return compareHLC(a, b)
}

func compareHLCLatestFirst(a, b string) int {
	a, b = strings.TrimSpace(a), strings.TrimSpace(b)
	if a == b {
		return 0
	}
	if a != "" && b == "" {
		return -1
	}
	if a == "" && b != "" {
		return 1
	}
	return -compareHLC(a, b)
}

func normalizeEntityKind(kind string) string {
	switch strings.ToLower(strings.TrimSpace(kind)) {
	case "provider", "providers":
		return "provider"
	case "mcp", "mcps", "mcp_server":
		return "mcp"
	case "search", "search_engine":
		return "search"
	case "skill", "skills", "prompt":
		return "skill"
	case "github_auth", "github", "gh_auth":
		return "github_auth"
	default:
		return strings.ToLower(strings.TrimSpace(kind))
	}
}

func stripKindPrefix(entityID, kind string) string {
	prefix := kind + ":"
	if strings.HasPrefix(strings.ToLower(entityID), prefix) {
		return entityID[len(prefix):]
	}
	return entityID
}

func canonicalizeJSON(raw json.RawMessage) []byte {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return nil
	}
	dec := json.NewDecoder(bytes.NewReader(trimmed))
	dec.UseNumber()
	var v any
	if err := dec.Decode(&v); err != nil {
		return raw
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return raw
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return raw
	}
	return bytes.TrimSuffix(buf.Bytes(), []byte("\n"))
}

func ensureContentHash(e SyncEntity) string {
	if strings.TrimSpace(e.ContentHash) != "" {
		return strings.TrimSpace(e.ContentHash)
	}
	h := sha256.New()
	_, _ = io.WriteString(h, normalizeEntityKind(e.Kind))
	_, _ = io.WriteString(h, ":")
	if e.Deleted {
		_, _ = io.WriteString(h, "deleted")
	} else {
		_, _ = h.Write(canonicalizeJSON(e.Payload))
	}
	return hex.EncodeToString(h.Sum(nil))
}

func isSensitiveHeaderName(name string) bool {
	l := strings.ToLower(strings.TrimSpace(name))
	for _, needle := range []string{
		"authorization",
		"api-key",
		"apikey",
		"token",
		"secret",
		"cookie",
		"passwd",
		"password",
		"auth",
		"subscription-key",
		"x-key",
		"access-key",
		"credential",
		"signature",
	} {
		if strings.Contains(l, needle) {
			return true
		}
	}
	return false
}

func (s *Store) cloneStateLocked() *Store {
	return &Store{
		vaultDir:        s.vaultDir,
		mode:            s.mode,
		locked:          s.locked,
		vmk:             s.vmk,
		revision:        s.revision,
		updatedAt:       s.updatedAt,
		providers:       cloneProviderMap(s.providers),
		providerAliases: cloneMap(s.providerAliases),
		providerSources: cloneStringSliceMap(s.providerSources),
		mcps:            cloneMCPMap(s.mcps),
		searches:        cloneMap(s.searches),
		skills:          cloneMap(s.skills),
		githubAuth:      cloneGitHubAuth(s.githubAuth),
		meta:            cloneMap(s.meta),
		conflicts:       cloneConflictMap(s.conflicts),
		deviceContribs:  cloneDeviceContribs(s.deviceContribs),
		deviceHashes:    cloneNestedStringMap(s.deviceHashes),
	}
}

func (s *Store) commitNextLocked(next *Store, nowMs int64) error {
	next.revision++
	next.updatedAt = nowMs
	if err := next.persistLocked(); err != nil {
		// If persistLocked lazily created a new VMK file before failing, keep s.vmk aligned with disk.
		if len(s.vmk) != aes256KeyLen && len(next.vmk) == aes256KeyLen {
			s.vmk = next.vmk
		}
		return err
	}
	s.vmk = next.vmk
	s.revision = next.revision
	s.updatedAt = next.updatedAt
	s.providers = next.providers
	s.providerAliases = next.providerAliases
	s.providerSources = next.providerSources
	s.mcps = next.mcps
	s.searches = next.searches
	s.skills = next.skills
	s.githubAuth = next.githubAuth
	s.meta = next.meta
	s.conflicts = next.conflicts
	s.deviceContribs = next.deviceContribs
	s.deviceHashes = next.deviceHashes
	return nil
}

func cloneMap[K comparable, V any](src map[K]V) map[K]V {
	out := make(map[K]V, len(src))
	maps.Copy(out, src)
	return out
}

func cloneStringSliceMap(src map[string][]string) map[string][]string {
	out := make(map[string][]string, len(src))
	for k, v := range src {
		if v != nil {
			out[k] = append([]string(nil), v...)
		} else {
			out[k] = nil
		}
	}
	return out
}

func cloneNestedStringMap(src map[string]map[string]string) map[string]map[string]string {
	out := make(map[string]map[string]string, len(src))
	for k, inner := range src {
		if inner != nil {
			out[k] = cloneMap(inner)
		}
	}
	return out
}

func cloneMCPMap(src map[string]MCPEntry) map[string]MCPEntry {
	out := make(map[string]MCPEntry, len(src))
	for k, v := range src {
		out[k] = cloneMCP(v)
	}
	return out
}

func cloneConflictMap(src map[string]pendingConflict) map[string]pendingConflict {
	out := make(map[string]pendingConflict, len(src))
	for k, v := range src {
		out[k] = pendingConflict{
			Conflict: v.Conflict,
			Incoming: cloneSyncEntity(v.Incoming),
		}
	}
	return out
}

func cloneDeviceContribs(src map[string]map[string]SyncEntity) map[string]map[string]SyncEntity {
	out := make(map[string]map[string]SyncEntity, len(src))
	for devID, entries := range src {
		if entries == nil {
			continue
		}
		clonedEntries := make(map[string]SyncEntity, len(entries))
		for sKey, ent := range entries {
			clonedEntries[sKey] = cloneSyncEntity(ent)
		}
		out[devID] = clonedEntries
	}
	return out
}

func cloneGitHubAuth(src *GitHubAuthEntry) *GitHubAuthEntry {
	if src == nil {
		return nil
	}
	cp := *src
	if src.PreferHTTPS != nil {
		v := *src.PreferHTTPS
		cp.PreferHTTPS = &v
	}
	if src.ConfigureGHCLI != nil {
		v := *src.ConfigureGHCLI
		cp.ConfigureGHCLI = &v
	}
	if src.TokenValid != nil {
		v := *src.TokenValid
		cp.TokenValid = &v
	}
	if src.VerifiedScopes != nil {
		cp.VerifiedScopes = append([]string(nil), src.VerifiedScopes...)
	}
	return &cp
}

func cloneSyncEntity(e SyncEntity) SyncEntity {
	out := e
	if e.Payload != nil {
		out.Payload = append(json.RawMessage(nil), e.Payload...)
	}
	return out
}

func cloneProviderMap(src map[string]ProviderEntry) map[string]ProviderEntry {
	out := make(map[string]ProviderEntry, len(src))
	for k, v := range src {
		out[k] = cloneProvider(v)
	}
	return out
}

func cloneProvider(p ProviderEntry) ProviderEntry {
	out := p
	if p.Headers != nil {
		out.Headers = maps.Clone(p.Headers)
	}
	if p.SecretHeaders != nil {
		out.SecretHeaders = maps.Clone(p.SecretHeaders)
	}
	if p.Keys != nil {
		out.Keys = append([]string(nil), p.Keys...)
	}
	if p.Models != nil {
		out.Models = make([]ModelEntry, len(p.Models))
		for i, m := range p.Models {
			out.Models[i] = cloneModel(m)
		}
	}
	if p.CustomBodies != nil {
		out.CustomBodies = deepCloneMap(p.CustomBodies)
	}
	return out
}

func cloneModel(m ModelEntry) ModelEntry {
	out := m
	if m.AliasLocalIDs != nil {
		out.AliasLocalIDs = append([]string(nil), m.AliasLocalIDs...)
	}
	if m.ReasoningLevels != nil {
		out.ReasoningLevels = append([]string(nil), m.ReasoningLevels...)
	}
	if m.Headers != nil {
		out.Headers = maps.Clone(m.Headers)
	}
	if m.CustomBodies != nil {
		out.CustomBodies = deepCloneMap(m.CustomBodies)
	}
	return out
}

func cloneMCP(m MCPEntry) MCPEntry {
	out := m
	if m.DisabledTools != nil {
		out.DisabledTools = append([]string(nil), m.DisabledTools...)
	}
	if m.Headers != nil {
		out.Headers = maps.Clone(m.Headers)
	}
	return out
}

func deepCloneMap(src map[string]any) map[string]any {
	if src == nil {
		return nil
	}
	raw, err := json.Marshal(src)
	if err != nil {
		return maps.Clone(src)
	}
	var dst map[string]any
	if err := json.Unmarshal(raw, &dst); err != nil {
		return maps.Clone(src)
	}
	return dst
}
