package main

import "base:intrinsics"
import "core:os"
import "core:testing"

// Only this test touches the checkpoint globals; command/parser tests use
// local VFS instances. Every path is inside a fresh disposable directory.
@(test)
test_checkpoint_failure_rearms_dirty_and_retries :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "webos-checkpoint-test-", context.temp_allocator)
	testing.expect(t, err == nil)
	if err != nil {
		return
	}
	defer os.remove_all(dir)
	previous_dir := g_data_dir
	g_data_dir = dir
	defer {
		g_data_dir = previous_dir
	}
	vfs_init(&g_vfs)
	auth_init(&g_users)
	defer vfs_destroy(&g_vfs)
	defer auth_destroy(&g_users)
	defer intrinsics.atomic_store(&g_checkpoint_failed, false)
	testing.expect(t, persist_save_if_dirty(true), "initial checkpoint succeeds")
	saved := concat_path(dir, "saved.db", context.temp_allocator)
	testing.expect(t, os.rename(state_path(), saved) == nil)
	testing.expect(t, os.make_directory(state_path()) == nil)
	g_vfs.dirty = true
	testing.expect(t, !persist_save_if_dirty(), "failed rename is reported")
	testing.expect(t, g_vfs.dirty && g_users.dirty, "both halves remain pending")
	testing.expect(t, intrinsics.atomic_load(&g_checkpoint_failed), "health records failure")
	testing.expect(t, os.remove(state_path()) == nil)
	testing.expect(t, persist_save_if_dirty(), "next attempt retries without new mutations")
	testing.expect(t, !g_vfs.dirty && !g_users.dirty, "successful checkpoint clears pending state")
	testing.expect(t, !intrinsics.atomic_load(&g_checkpoint_failed), "health recovers")
	data, read_ok := read_snapshot_file(state_path(), MAX_STATE_BYTES)
	_, _, valid := snapshot_unbundle(data)
	testing.expect(t, read_ok && valid, "retry produces a complete coherent checkpoint")
}
