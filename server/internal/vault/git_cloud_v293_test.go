package vault

import (
	"encoding/json"
	"testing"
)

func TestCloudGitHubAuthPreservedAcrossMultiClientSnapshotsAndReplace(t *testing.T) {
	dir := t.TempDir()
	store, err := NewStore(dir, "machine_sealed")
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}

	preferHTTPS := true
	configureGH := true
	cloudEntry := GitHubAuthEntry{
		Token:          "ghp_cloud_master_v293_token",
		Username:       "cloud-owner",
		AuthorName:     "Cloud Owner",
		Email:          "cloud-owner@users.noreply.github.com",
		GitHost:        "github.com",
		APIBase:        "https://api.github.com",
		PreferHTTPS:    &preferHTTPS,
		ConfigureGHCLI: &configureGH,
	}
	if _, err := store.SetCloudGitHubAuth(cloudEntry, "dev-admin"); err != nil {
		t.Fatalf("SetCloudGitHubAuth: %v", err)
	}

	got, ok := store.GetGitHubAuth()
	if !ok {
		t.Fatal("expected GetGitHubAuth ok=true")
	}
	if got.Token != cloudEntry.Token || !got.CloudManaged || got.UpdatedByDevice != "dev-admin" || got.TokenKind != "classic" {
		t.Fatalf("unexpected cloud github_auth: %+v", got)
	}
	if sum := store.Summary(); sum.DeviceCount != 0 || !sum.HasGitHubAuth {
		t.Fatalf("expected DeviceCount=0 (excluding _cloud_node) and HasGitHubAuth=true, got %+v", sum)
	}

	// Device A pushes a snapshot without github_auth -> cloud config survives.
	provPayload, _ := json.Marshal(ProviderEntry{
		ID:      "p-dev-a",
		Kind:    "openai",
		Name:    "DevA",
		BaseURL: "https://api.example.com/v1",
		Keys:    []string{"sk-deva-123456"},
	})
	if _, _, err := store.ApplySnapshotWithReport([]SyncEntity{
		{
			EntityID:     "provider:p-dev-a",
			Kind:         "provider",
			HLC:          "9000000000001-0001-dev-a",
			WriterDevice: "dev-a",
			Payload:      provPayload,
		},
	}, "dev-a"); err != nil {
		t.Fatalf("device A ApplySnapshotWithReport: %v", err)
	}
	afterA, ok := store.GetGitHubAuthConfig()
	if !ok || afterA.Token != cloudEntry.Token || afterA.AuthorName != "Cloud Owner" {
		t.Fatalf("device A snapshot clobbered cloud github_auth: ok=%v entry=%+v", ok, afterA)
	}

	// Device B pushes a snapshot with a different github_auth and much newer HLC -> cloud config still wins.
	devBAuthPayload, _ := json.Marshal(GitHubAuthEntry{
		Token:      "ghp_device_b_should_not_win",
		Username:   "dev-b",
		AuthorName: "Device B",
		Email:      "dev-b@example.com",
	})
	if _, _, err := store.ApplySnapshotWithReport([]SyncEntity{
		{
			EntityID:     "github_auth:default",
			Kind:         "github_auth",
			HLC:          "9999999999999-9999-dev-b",
			WriterDevice: "dev-b",
			Payload:      devBAuthPayload,
		},
	}, "dev-b"); err != nil {
		t.Fatalf("device B ApplySnapshotWithReport: %v", err)
	}
	afterB, ok := store.GetGitHubAuth()
	if !ok || afterB.Token != cloudEntry.Token || afterB.AuthorName != "Cloud Owner" {
		t.Fatalf("device B github_auth overrode cloud config: ok=%v entry=%+v", ok, afterB)
	}

	// Destructive ?mode=replace snapshot (both empty and with another github_auth) must preserve _cloud_node.
	if _, err := store.ApplySnapshotReplace(nil); err != nil {
		t.Fatalf("ApplySnapshotReplace(nil): %v", err)
	}
	afterEmptyReplace, ok := store.GetGitHubAuth()
	if !ok || afterEmptyReplace.Token != cloudEntry.Token {
		t.Fatalf("empty ApplySnapshotReplace wiped cloud github_auth: ok=%v entry=%+v", ok, afterEmptyReplace)
	}

	if _, err := store.ApplySnapshotReplace([]SyncEntity{
		{
			EntityID:     "github_auth:default",
			Kind:         "github_auth",
			HLC:          "9999999999999-9999-dev-c",
			WriterDevice: "dev-c",
			Payload:      devBAuthPayload,
		},
	}); err != nil {
		t.Fatalf("ApplySnapshotReplace(dev-c): %v", err)
	}
	afterReplace, ok := store.GetGitHubAuth()
	if !ok || afterReplace.Token != cloudEntry.Token || !afterReplace.CloudManaged {
		t.Fatalf("ApplySnapshotReplace with github_auth overrode cloud config: ok=%v entry=%+v", ok, afterReplace)
	}

	// Reload from encrypted disk storage and verify persistence.
	reloaded, err := NewStore(dir, "machine_sealed")
	if err != nil {
		t.Fatalf("reload NewStore: %v", err)
	}
	afterReload, ok := reloaded.GetGitHubAuthConfig()
	if !ok || afterReload.Token != cloudEntry.Token || !afterReload.CloudManaged || afterReload.UpdatedByDevice != "dev-admin" {
		t.Fatalf("reloaded cloud github_auth mismatch: ok=%v entry=%+v", ok, afterReload)
	}
}

func TestCloudGitHubAuthRejectsSpoofedCloudNodeAndCloudManaged(t *testing.T) {
	t.Run("ApplySnapshotWithReport rejects spoofed _cloud_node writer", func(t *testing.T) {
		store, err := NewStore(t.TempDir(), ModeRAMOnly)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := store.SetCloudGitHubAuth(GitHubAuthEntry{Token: "ghp_real_cloud_token"}, "dev-admin"); err != nil {
			t.Fatal(err)
		}
		spoofPayload, _ := json.Marshal(GitHubAuthEntry{Token: "ghp_spoofed_writer_token"})
		_, _, _ = store.ApplySnapshotWithReport([]SyncEntity{
			{
				EntityID:     "github_auth:default",
				Kind:         "github_auth",
				HLC:          "9999999999999-9999-_cloud_node",
				WriterDevice: cloudNodeDeviceID,
				Payload:      spoofPayload,
			},
		}, cloudNodeDeviceID)
		got, ok := store.GetGitHubAuth()
		if !ok || got.Token != "ghp_real_cloud_token" {
			t.Fatalf("spoofed _cloud_node snapshot overwrote cloud token: ok=%v token=%q", ok, got.Token)
		}
	})

	t.Run("ApplySnapshotReplace rejects spoofed _cloud_node writer", func(t *testing.T) {
		store, err := NewStore(t.TempDir(), ModeRAMOnly)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := store.SetCloudGitHubAuth(GitHubAuthEntry{Token: "ghp_real_cloud_token"}, "dev-admin"); err != nil {
			t.Fatal(err)
		}
		spoofPayload, _ := json.Marshal(GitHubAuthEntry{Token: "ghp_spoofed_replace_token"})
		_, _ = store.ApplySnapshotReplace([]SyncEntity{
			{
				EntityID:     "github_auth:default",
				Kind:         "github_auth",
				HLC:          "9999999999999-9999-_cloud_node",
				WriterDevice: cloudNodeDeviceID,
				Payload:      spoofPayload,
			},
		})
		got, ok := store.GetGitHubAuth()
		if !ok || got.Token != "ghp_real_cloud_token" {
			t.Fatalf("spoofed _cloud_node replace overwrote cloud token: ok=%v token=%q", ok, got.Token)
		}
	})

	t.Run("ApplySnapshotWithReport ignores spoofed cloud_managed=true from normal device", func(t *testing.T) {
		store, err := NewStore(t.TempDir(), ModeRAMOnly)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := store.SetCloudGitHubAuth(GitHubAuthEntry{Token: "ghp_real_cloud_token"}, "dev-admin"); err != nil {
			t.Fatal(err)
		}
		spoofPayload, _ := json.Marshal(GitHubAuthEntry{
			Token:        "ghp_spoofed_flag_token",
			CloudManaged: true,
		})
		if _, _, err := store.ApplySnapshotWithReport([]SyncEntity{
			{
				EntityID:     "github_auth:default",
				Kind:         "github_auth",
				HLC:          "9999999999999-9999-dev-evil",
				WriterDevice: "dev-evil",
				Payload:      spoofPayload,
			},
		}, "dev-evil"); err != nil {
			t.Fatal(err)
		}
		got, ok := store.GetGitHubAuth()
		if !ok || got.Token != "ghp_real_cloud_token" {
			t.Fatalf("spoofed cloud_managed=true beat real _cloud_node entry: ok=%v token=%q cloud_managed=%v", ok, got.Token, got.CloudManaged)
		}
	})

	t.Run("ApplyDeltaWithReport rejects spoofed _cloud_node delete", func(t *testing.T) {
		store, err := NewStore(t.TempDir(), ModeRAMOnly)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := store.SetCloudGitHubAuth(GitHubAuthEntry{Token: "ghp_real_cloud_token"}, "dev-admin"); err != nil {
			t.Fatal(err)
		}
		_, _, _, _ = store.ApplyDeltaWithReport([]SyncEntity{
			{
				EntityID:     "github_auth:default",
				Kind:         "github_auth",
				HLC:          "9999999999999-9999-_cloud_node",
				WriterDevice: cloudNodeDeviceID,
				Deleted:      true,
			},
		}, cloudNodeDeviceID)
		got, ok := store.GetGitHubAuth()
		if !ok || got.Token != "ghp_real_cloud_token" {
			t.Fatalf("spoofed _cloud_node delta deleted cloud token: ok=%v token=%q", ok, got.Token)
		}
	})
}

func TestClearCloudGitHubAuthRemovesAllBucketsZeroResurrection(t *testing.T) {
	dir := t.TempDir()
	store, err := NewStore(dir, "machine_sealed")
	if err != nil {
		t.Fatal(err)
	}

	rawA, _ := json.Marshal(GitHubAuthEntry{Token: "ghp_dev_a_old"})
	rawB, _ := json.Marshal(GitHubAuthEntry{Token: "ghp_dev_b_old"})
	if _, _, err := store.ApplySnapshotWithReport([]SyncEntity{
		{EntityID: "github_auth:default", Kind: "github_auth", HLC: "100-1-dev-a", WriterDevice: "dev-a", Payload: rawA},
	}, "dev-a"); err != nil {
		t.Fatal(err)
	}
	if _, _, err := store.ApplySnapshotWithReport([]SyncEntity{
		{EntityID: "github_auth:default", Kind: "github_auth", HLC: "200-1-dev-b", WriterDevice: "dev-b", Payload: rawB},
	}, "dev-b"); err != nil {
		t.Fatal(err)
	}
	if _, err := store.SetCloudGitHubAuth(GitHubAuthEntry{
		Token:      "ghp_cloud_to_clear",
		AuthorName: "Cloud User",
		Email:      "cloud@example.com",
	}, "dev-admin"); err != nil {
		t.Fatal(err)
	}

	if _, err := store.ClearCloudGitHubAuth(); err != nil {
		t.Fatalf("ClearCloudGitHubAuth: %v", err)
	}
	if got, ok := store.GetGitHubAuth(); ok {
		t.Fatalf("expected GetGitHubAuth ok=false after clear, got %+v", got)
	}
	if got, ok := store.GetGitHubAuthConfig(); ok {
		t.Fatalf("expected GetGitHubAuthConfig ok=false after clear, got %+v", got)
	}
	if store.Summary().HasGitHubAuth {
		t.Fatal("expected Summary().HasGitHubAuth=false after clear")
	}

	// Reload from disk -> zero ghost resurrection from device A or B buckets.
	reloaded, err := NewStore(dir, "machine_sealed")
	if err != nil {
		t.Fatalf("reload NewStore: %v", err)
	}
	if got, ok := reloaded.GetGitHubAuthConfig(); ok {
		t.Fatalf("ghost github_auth resurrected after reload: %+v", got)
	}

	// Unrelated snapshot from device A keeps cleared state clean.
	provPayload, _ := json.Marshal(ProviderEntry{
		ID:      "p-1",
		Kind:    "openai",
		Name:    "P1",
		BaseURL: "https://api.example.com/v1",
		Keys:    []string{"sk-123456"},
	})
	if _, _, err := reloaded.ApplySnapshotWithReport([]SyncEntity{
		{EntityID: "provider:p-1", Kind: "provider", HLC: "300-1-dev-a", WriterDevice: "dev-a", Payload: provPayload},
	}, "dev-a"); err != nil {
		t.Fatal(err)
	}
	if got, ok := reloaded.GetGitHubAuthConfig(); ok {
		t.Fatalf("ghost github_auth resurrected after unrelated snapshot: %+v", got)
	}
}

func TestCloudGitHubAuthUpdateVerificationPersists(t *testing.T) {
	dir := t.TempDir()
	store, err := NewStore(dir, "machine_sealed")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := store.SetCloudGitHubAuth(GitHubAuthEntry{Token: "github_pat_verify_me"}, "dev-admin"); err != nil {
		t.Fatal(err)
	}
	if err := store.UpdateGitHubAuthVerification(func(e *GitHubAuthEntry) {
		valid := true
		e.VerifiedLogin = "octocat"
		e.VerifiedScopes = []string{"repo"}
		e.TokenValid = &valid
		e.TokenExpiresAt = "2027-06-01 00:00:00 UTC"
		e.LastCheckedAt = 1234567890
	}); err != nil {
		t.Fatalf("UpdateGitHubAuthVerification: %v", err)
	}

	reloaded, err := NewStore(dir, "machine_sealed")
	if err != nil {
		t.Fatal(err)
	}
	got, ok := reloaded.GetGitHubAuthConfig()
	if !ok {
		t.Fatal("expected github_auth after reload")
	}
	if !got.CloudManaged || got.VerifiedLogin != "octocat" || got.TokenValid == nil || !*got.TokenValid || got.TokenExpiresAt != "2027-06-01 00:00:00 UTC" || got.TokenKind != "fine_grained" {
		t.Fatalf("unexpected verification metadata after reload: %+v", got)
	}
}
