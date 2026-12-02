package main

import "core:crypto/hash"
import "core:fmt"
import path "core:path/slashpath"
import "core:slice"
import "core:strconv"
import "core:strings"

STATE_MAGIC :: "WEBOSST2"
STATE_FORMAT :: 2
MAX_STATE_BYTES :: 64 * 1024 * 1024
MAX_USERS_SNAPSHOT_BYTES :: 4 * 1024 * 1024
VFS_MAGIC :: "WEBOSVFS1"
USER_MAGIC :: "WEBOSUSR1"

Reader :: struct {
	data: []byte,
	pos: int,
}

read_line :: proc(r: ^Reader) -> (string, bool) {
	if r.pos >= len(r.data) {
		return "", false
	}
	start := r.pos
	for r.pos < len(r.data) && r.data[r.pos] != '\n' {
		r.pos += 1
	}
	if r.pos == len(r.data) {
		return "", false
	}
	line := string(r.data[start:r.pos])
	r.pos += 1
	return line, true
}

read_int :: proc(r: ^Reader) -> (value: int, ok: bool) {
	line := read_line(r) or_return
	return strconv.parse_int(line)
}

read_bytes_field :: proc(r: ^Reader) -> (value: []byte, ok: bool) {
	n := read_int(r) or_return
	// Subtraction avoids signed overflow on a hostile length.
	if n < 0 || r.pos > len(r.data) || n >= len(r.data) - r.pos {
		return nil, false
	}
	end := r.pos + n
	if r.data[end] != '\n' {
		return nil, false
	}
	data := r.data[r.pos:end]
	r.pos = end + 1
	return data, true
}

write_bytes_field :: proc(b: ^strings.Builder, data: []byte) {
	fmt.sbprintf(b, "%d\n", len(data))
	strings.write_bytes(b, data)
	strings.write_byte(b, '\n')
}

snapshot_digest :: proc(data: string) -> string {
	digest := hash.hash(.SHA256, transmute([]byte)data, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	for v in digest {
		fmt.sbprintf(&b, "%02x", v)
	}
	return strings.to_string(b)
}

// Both locks are held by the checkpoint coordinator: users first, then VFS.
snapshot_encode_vfs :: proc(vfs: ^VFS) -> string {
	capacity := 32 + vfs.total_bytes
	for p, e in vfs.entries { capacity += len(p) + len(e.owner) + 128 }
	b := strings.builder_make(0, capacity, context.temp_allocator)
	fmt.sbprintf(&b, "%s\n%d\n", VFS_MAGIC, len(vfs.entries))
	for p, e in vfs.entries {
		fmt.sbprintf(&b, "%d %d %d %d\n", int(e.type), int(e.perm), e.created, e.modified)
		write_bytes_field(&b, transmute([]byte)p)
		write_bytes_field(&b, transmute([]byte)e.owner)
		write_bytes_field(&b, transmute([]byte)e.content)
	}
	return strings.to_string(b)
}

snapshot_encode_users :: proc(users: map[string]User) -> string {
	capacity := 32
	for _, u in users { capacity += len(u.name) + len(u.display) + len(u.salt) + len(u.hash) + 128 }
	b := strings.builder_make(0, capacity, context.temp_allocator)
	fmt.sbprintf(&b, "%s\n%d\n", USER_MAGIC, len(users))
	for _, u in users {
		fmt.sbprintf(&b, "%d %d %d\n", u.created, u.last_login, u.login_count)
		write_bytes_field(&b, transmute([]byte)u.name)
		write_bytes_field(&b, transmute([]byte)u.display)
		write_bytes_field(&b, u.salt)
		write_bytes_field(&b, u.hash)
	}
	return strings.to_string(b)
}

snapshot_bundle :: proc(vfs, users: string) -> string {
	// Reserve once and fill the digest in place, avoiding multiple full-size
	// copies/growth buffers inside the service's 512 MiB memory boundary.
	b := strings.builder_make(0, len(vfs) + len(users) + 256, context.temp_allocator)
	strings.write_string(&b, STATE_MAGIC + "\n")
	strings.write_string(&b, "0000000000000000000000000000000000000000000000000000000000000000\n")
	payload_start := len(strings.to_string(b))
	write_bytes_field(&b, transmute([]byte)vfs)
	write_bytes_field(&b, transmute([]byte)users)
	data := transmute([]byte)strings.to_string(b)
	digest := snapshot_digest(string(data[payload_start:]))
	copy(data[len(STATE_MAGIC) + 1:payload_start - 1], transmute([]byte)digest)
	return string(data)
}

snapshot_unbundle :: proc(data: []byte) -> (vfs, users: []byte, ok: bool) {
	if len(data) > MAX_STATE_BYTES {
		return
	}
	r := Reader{data = data}
	magic, m_ok := read_line(&r)
	digest, d_ok := read_line(&r)
	if !m_ok || !d_ok || magic != STATE_MAGIC || len(digest) != 64 {
		return
	}
	if snapshot_digest(string(data[r.pos:])) != digest {
		return
	}
	vfs, m_ok = read_bytes_field(&r)
	users, d_ok = read_bytes_field(&r)
	ok = m_ok && d_ok && r.pos == len(data) && len(users) <= MAX_USERS_SNAPSHOT_BYTES
	return
}

snapshot_free_users :: proc(users: map[string]User) {
	for key, u in users {
		delete(key)
		delete(u.name)
		delete(u.display)
		delete(u.salt)
		delete(u.hash)
	}
	delete(users)
}

snapshot_decode_users :: proc(data: []byte) -> (users: map[string]User, ok: bool) {
	users = make(map[string]User)
	defer {
		if !ok {
			snapshot_free_users(users)
			users = nil
		}
	}
	if len(data) > MAX_USERS_SNAPSHOT_BYTES {
		return
	}
	r := Reader{data = data}
	magic, valid := read_line(&r)
	if !valid || magic != USER_MAGIC {
		return
	}
	n, count_ok := read_int(&r)
	if !count_ok || n < 0 || n > MAX_USERS {
		return
	}
	for _ in 0 ..< n {
		line, l_ok := read_line(&r)
		if !l_ok {
			return
		}
		fields := strings.fields(line, context.temp_allocator)
		if len(fields) != 3 {
			return
		}
		created, a := strconv.parse_i64(fields[0])
		last_login, b := strconv.parse_i64(fields[1])
		login_count, c := strconv.parse_int(fields[2])
		if !a || !b || !c || created < 0 || last_login < 0 || login_count < 0 {
			return
		}
		name_b, d := read_bytes_field(&r)
		display_b, e := read_bytes_field(&r)
		salt, f := read_bytes_field(&r)
		digest, g := read_bytes_field(&r)
		if !d || !e || !f || !g {
			return
		}
		name, display := string(name_b), string(display_b)
		if valid_name, _ := validate_username(name); !valid_name {
			return
		}
		if valid_name, _ := validate_username(display); !valid_name {
			return
		}
		if name != auth_canonical(name, context.temp_allocator) || name != auth_canonical(display, context.temp_allocator) {
			return
		}
		if name in users || len(salt) != ARGON2_SALT_BYTES || len(digest) != ARGON2_TAG_BYTES {
			return
		}
		users[strings.clone(name)] = User{name = strings.clone(name), display = strings.clone(display), salt = slice.clone(salt), hash = slice.clone(digest), created = created, last_login = last_login, login_count = login_count}
	}
	ok = r.pos == len(data)
	return
}

snapshot_decode_vfs :: proc(data: []byte) -> (vfs: VFS, ok: bool) {
	vfs.entries = make(map[string]VFS_Entry)
	vfs.per_user = make(map[string]VFS_Owner_Usage)
	defer {
		if !ok {
			vfs_destroy(&vfs)
		}
	}
	if len(data) > MAX_STATE_BYTES {
		return
	}
	r := Reader{data = data}
	magic, valid := read_line(&r)
	if !valid || magic != VFS_MAGIC {
		return
	}
	n, count_ok := read_int(&r)
	if !count_ok || n < 1 || n > VFS_MAX_ENTRIES {
		return
	}
	for _ in 0 ..< n {
		line, l_ok := read_line(&r)
		if !l_ok {
			return
		}
		fields := strings.fields(line, context.temp_allocator)
		if len(fields) != 4 {
			return
		}
		type_i, a := strconv.parse_int(fields[0])
		perm_i, b := strconv.parse_int(fields[1])
		created, c := strconv.parse_i64(fields[2])
		modified, d := strconv.parse_i64(fields[3])
		if !a || !b || !c || !d || type_i < 0 || type_i > int(max(VFS_Entry_Type)) || perm_i < 0 || perm_i > int(max(VFS_Perm)) || created < 0 || modified < 0 {
			return
		}
		p_b, e := read_bytes_field(&r)
		owner_b, f := read_bytes_field(&r)
		content, g := read_bytes_field(&r)
		if !e || !f || !g {
			return
		}
		p, owner := string(p_b), string(owner_b)
		if p in vfs.entries || vfs_validate_path(p) != .None || path.clean(p, context.temp_allocator) != p || len(content) > VFS_MAX_FILE_SIZE {
			return
		}
		if len(owner) > 0 {
			if valid_name, _ := validate_username(owner); !valid_name {
				return
			}
			if auth_canonical(owner, context.temp_allocator) != owner {
				return
			}
		}
		if type_i == int(VFS_Entry_Type.Directory) && len(content) != 0 {
			return
		}
		if len(content) > VFS_MAX_TOTAL_BYTES - vfs.total_bytes {
			return
		}
		usage := vfs.per_user[owner]
		max_entries, max_bytes := VFS_MAX_PER_USER_ENTRIES, VFS_MAX_PER_USER_BYTES
		if len(owner) == 0 {
			max_entries, max_bytes = VFS_GUEST_MAX_ENTRIES, VFS_GUEST_MAX_BYTES
		}
		if usage.entries >= max_entries || len(content) > max_bytes - usage.bytes {
			return
		}
		vfs.entries[strings.clone(p)] = VFS_Entry{type = VFS_Entry_Type(type_i), perm = VFS_Perm(perm_i), owner = strings.clone(owner), content = strings.clone(string(content)), created = created, modified = modified}
		usage_add(&vfs, owner, 1, len(content))
		vfs.total_bytes += len(content)
	}
	if r.pos != len(data) {
		return
	}
	root, found := vfs.entries["/"]
	if !found || root.type != .Directory || len(root.owner) != 0 || root.perm != .Owner_Only {
		return
	}
	for p in vfs.entries {
		if p == "/" {
			continue
		}
		parent, exists := vfs.entries[path.dir(p, context.temp_allocator)]
		if !exists || parent.type != .Directory {
			return
		}
	}
	ok = true
	return
}

snapshot_pair_valid :: proc(vfs: ^VFS, users: map[string]User) -> bool {
	for _, e in vfs.entries {
		if len(e.owner) > 0 && e.owner not_in users {
			return false
		}
	}
	return true
}
