package main

import "base:intrinsics"
import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:sys/posix"
import "core:time"

SNAPSHOT_PERM :: os.Permissions{.Read_User, .Write_User, .Read_Group}
g_checkpoint_lock: sync.Mutex
g_checkpoint_failed: bool

state_path :: proc(allocator := context.temp_allocator) -> string {
	return concat_path(g_data_dir, "state.db", allocator)
}

state_format_path :: proc() -> string {
	return concat_path(g_data_dir, "state-format", context.temp_allocator)
}

persist_mark_format :: proc() -> bool {
	info, err := os.lstat(state_format_path(), context.temp_allocator)
	if err != .Not_Exist {
		if err != nil || info.type != .Regular { return false }
		data, ok := read_snapshot_file(state_format_path(), 16)
		return ok && string(data) == "2\n"
	}
	return write_atomic(state_format_path(), transmute([]byte)string("2\n"), SNAPSHOT_PERM)
}

// All writes happen to a new inode. Sync file data before rename and the parent
// directory afterward. Random exclusive temporary names tolerate crash debris
// without truncating or following any pre-existing file.
write_atomic :: proc(file_path: string, data: []byte, perm: os.Permissions) -> bool {
	nonce: [16]byte
	crypto.rand_bytes(nonce[:])
	tmp := fmt.tprintf("%s.tmp.%s", file_path, snapshot_digest(string(nonce[:]))[:24])
	f, err := os.open(tmp, os.O_WRONLY | os.O_CREATE | os.O_EXCL, perm)
	if err != nil {
		return false
	}
	defer os.remove(tmp)
	// The service umask is 0077; explicitly grant the read-only backup group.
	if os.fchmod(f, perm) != nil {
		os.close(f)
		return false
	}
	n, write_err := os.write(f, data)
	success := write_err == nil && n == len(data)
	if success {
		success = os.sync(f) == nil
	}
	if close_err := os.close(f); close_err != nil {
		success = false
	}
	if !success || os.rename(tmp, file_path) != nil {
		return false
	}
	directory, dir_err := os.open(g_data_dir, os.O_RDONLY)
	if dir_err != nil {
		return false
	}
	defer os.close(directory)
	return os.sync(directory) == nil
}

// A size/type check on the opened inode precedes allocation. Errors including
// permission denial and damaged data are not interpreted as an empty install.
read_snapshot_file :: proc(file_path: string, limit: int) -> (data: []byte, ok: bool) {
	f, err := os.open(file_path, os.O_RDONLY)
	if err != nil {
		return
	}
	defer os.close(f)
	info, stat_err := os.fstat(f, context.temp_allocator)
	if stat_err != nil || info.type != .Regular || info.size < 0 || info.size > i64(limit) {
		return
	}
	data = make([]byte, int(info.size), context.temp_allocator)
	pos := 0
	for pos < len(data) {
		n, read_err := os.read(f, data[pos:])
		if read_err != nil || n <= 0 {
			return
		}
		pos += n
	}
	extra: [1]byte
	n, _ := os.read(f, extra[:])
	ok = n == 0
	return
}

persist_load :: proc() -> bool {
	vfs_data, user_data: []byte
	migrated := false
	marker_info, marker_err := os.lstat(state_format_path(), context.temp_allocator)
	if marker_err != .Not_Exist {
		if marker_err != nil || marker_info.type != .Regular { return false }
		marker, ok := read_snapshot_file(state_format_path(), 16)
		if !ok || string(marker) != "2\n" { return false }
		migrated = true
	}
	state_info, state_err := os.lstat(state_path(), context.temp_allocator)
	if state_err != .Not_Exist {
		if state_err != nil || state_info.type != .Regular {
			return false
		}
		data, ok := read_snapshot_file(state_path(), MAX_STATE_BYTES)
		if !ok {
			return false
		}
		vfs_data, user_data, ok = snapshot_unbundle(data)
		if !ok {
			return false
		}
	} else {
		// A deleted checkpoint is data loss, not an instruction to import stale
		// legacy files or create a fresh installation after migration.
		if migrated { return false }
		// lstat distinguishes absence from unreadable files and rejects symlinks.
		vfs_info, vfs_err := os.lstat(vfs_snapshot_path(), context.temp_allocator)
		users_info, users_err := os.lstat(user_db_path(), context.temp_allocator)
		if vfs_err == .Not_Exist && users_err == .Not_Exist {
			return os.get_env("WEBOS_REQUIRE_STATE", context.temp_allocator) != "1"
		}
		if vfs_err != nil || vfs_info.type != .Regular {
			return false
		}
		ok: bool
		vfs_data, ok = read_snapshot_file(vfs_snapshot_path(), MAX_STATE_BYTES)
		if !ok {
			return false
		}
		if users_err == .Not_Exist {
			user_data = transmute([]byte)string("WEBOSUSR1\n0\n")
		} else {
			if users_err != nil || users_info.type != .Regular {
				return false
			}
			user_data, ok = read_snapshot_file(user_db_path(), MAX_USERS_SNAPSHOT_BYTES)
			if !ok {
				return false
			}
		}
	}
	loaded, vfs_ok := snapshot_decode_vfs(vfs_data)
	if !vfs_ok {
		return false
	}
	users, users_ok := snapshot_decode_users(user_data)
	if !users_ok {
		vfs_destroy(&loaded)
		return false
	}
	if !snapshot_pair_valid(&loaded, users) {
		vfs_destroy(&loaded)
		snapshot_free_users(users)
		return false
	}
	// Startup only: no threads or clients can observe a partially adopted pair.
	vfs_destroy(&g_vfs)
	auth_destroy(&g_users)
	g_vfs = loaded
	// Preserve the already initialized hashing semaphore; initializing it twice
	// would incorrectly raise the concurrent password hashing limit.
	g_users.users = users
	fmt.printfln("restored VFS: %d entries, %d bytes", len(g_vfs.entries), g_vfs.total_bytes)
	fmt.printfln("restored %d user account(s)", len(g_users.users))
	return true
}

persist_save_if_dirty :: proc(force := false, exiting := false) -> bool {
	sync.mutex_lock(&g_checkpoint_lock)
	defer sync.mutex_unlock(&g_checkpoint_lock)
	sync.mutex_lock(&g_users.lock)
	sync.mutex_lock(&g_vfs.lock)
	if !force && !g_users.dirty && !g_vfs.dirty {
		sync.mutex_unlock(&g_vfs.lock)
		sync.mutex_unlock(&g_users.lock)
		return !intrinsics.atomic_load(&g_checkpoint_failed)
	}
	// Clear before I/O, then re-arm on failure. Mutations during the disk write
	// independently set dirty and are never cleared by a later successful write.
	vfs_data := snapshot_encode_vfs(&g_vfs)
	user_data := snapshot_encode_users(g_users.users)
	g_vfs.dirty = false
	g_users.dirty = false
	// The final flush retains both locks until os.exit: no acknowledged write
	// can slip between the last snapshot and process termination.
	if !exiting {
		sync.mutex_unlock(&g_vfs.lock)
		sync.mutex_unlock(&g_users.lock)
	}
	bundled := snapshot_bundle(vfs_data, user_data)
	success := len(bundled) <= MAX_STATE_BYTES
	if success {
		if !os.exists(g_data_dir) {
			success = os.make_directory(g_data_dir) == nil
		}
	}
	if success {
		success = write_atomic(state_path(), transmute([]byte)bundled, SNAPSHOT_PERM)
	}
	intrinsics.atomic_store(&g_checkpoint_failed, !success)
	if !success {
		if !exiting {
			sync.mutex_lock(&g_users.lock)
			sync.mutex_lock(&g_vfs.lock)
		}
		g_users.dirty = true
		g_vfs.dirty = true
		if !exiting {
			sync.mutex_unlock(&g_vfs.lock)
			sync.mutex_unlock(&g_users.lock)
		}
		metric_inc(&g_metrics.checkpoint_failures)
		log_info("checkpoint_failed", "disk checkpoint failed; retry pending")
	} else {
		metric_inc(&g_metrics.checkpoints)
	}
	return success
}

// ---------------------------------------------------------------------------
// Shutdown
//
// Without this, `systemctl restart` threw away up to a full snapshot interval
// of everything anyone had created — which, during a deploy, is exactly the
// window in which people are told to reload the page.
// ---------------------------------------------------------------------------

@(private = "file")
g_shutdown: bool

// Signal handler. Sets a flag and returns, and does nothing else on purpose:
// a handler runs on whatever thread was interrupted, so allocating, taking a
// lock or writing a file here can deadlock against the very thread it
// interrupted. All the real work happens in the worker below.
@(private = "file")
handle_shutdown_signal :: proc "c" (sig: posix.Signal) {
	intrinsics.atomic_store(&g_shutdown, true)
}

install_signal_handlers :: proc() {
	posix.signal(.SIGTERM, handle_shutdown_signal)
	posix.signal(.SIGINT, handle_shutdown_signal)
	posix.signal(.SIGHUP, handle_shutdown_signal)
}

// How often the worker wakes to check the shutdown flag. Short enough that a
// restart is not visibly delayed, long enough to be free when idle.
@(private = "file")
SHUTDOWN_POLL :: 250 * time.Millisecond

// How often /tmp is checked for expired entries.
@(private = "file")
TMP_SWEEP_INTERVAL :: 10 * time.Minute

@(private = "file")
shutdown_now :: proc() {
	// Tell anyone still connected why their session is about to end, rather
	// than dropping the socket and letting the page show "connection lost".
	broadcast_notice("\x1b[33m*\x1b[0m server restarting, back in a moment\r\n", -1)

	// Give the writer threads a chance to drain that notice before the process
	// disappears underneath them.
	time.sleep(200 * time.Millisecond)

	if !persist_save_if_dirty(true, true) {
		fmt.eprintln("shutdown: checkpoint failed; disk durability not confirmed")
		os.exit(1)
	}
	fmt.println("shutdown: state flushed")
	os.exit(0)
}

// Periodically flushes dirty state, and handles shutdown.
//
// Polling for a dirty flag rather than snapshotting on a timer means an idle
// server does no disk I/O at all, and a busy one loses at most one interval of
// work to a crash.
persist_worker :: proc() {
	defer runtime.default_temp_allocator_destroy(&runtime.global_default_temp_allocator_data)

	since_snapshot := time.Duration(0)
	since_sweep := time.Duration(0)

	for {
		time.sleep(SHUTDOWN_POLL)
		free_all(context.temp_allocator)

		if intrinsics.atomic_load(&g_shutdown) {
			shutdown_now()
			return
		}

		since_sweep += SHUTDOWN_POLL
		if since_sweep >= TMP_SWEEP_INTERVAL {
			since_sweep = 0
			if n := vfs_sweep_tmp(&g_vfs, unix_now()); n > 0 {
				log_info("tmp_sweep", fmt.tprintf("removed=%d", n))
			}
		}

		since_snapshot += SHUTDOWN_POLL
		if since_snapshot >= SNAPSHOT_INTERVAL {
			since_snapshot = 0
			_ = persist_save_if_dirty()
		}
	}
}
