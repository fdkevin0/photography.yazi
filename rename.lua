-- Transactional batch rename engine for photography workflows.
-- Pipeline: Collect -> Chunked Scan -> Pure Plan & Cycle Resolution -> Confirm -> Atomic Commit/Rollback.
local util = require(".util")
local config = require(".config")
local exif = require(".exif")
local sidecar = require(".sidecar")

local M = {}

local MAX_COLLISIONS = 9999
local RENAME_DEFAULTS = config.DEFAULTS.rename
local DAYS_IN_MONTH = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }

local function escape_lua_pat(s) return (s:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")) end

local function is_valid_calendar(y, mo, d, h, mi, s)
	if y < 1 or mo < 1 or mo > 12 or d < 1 or h < 0 or h > 23 or mi < 0 or mi > 59 or s < 0 or s > 59 then
		return false
	end
	local max_d = DAYS_IN_MONTH[mo]
	if mo == 2 and ((y % 4 == 0 and y % 100 ~= 0) or (y % 400 == 0)) then
		max_d = 29
	end
	return d <= max_d
end

-- Parse ExifTool timestamps ("2026:05:12 18:11:59", "+09:00", ".42Z"). Validates calendar & clock ranges.
local function parse_timestamp(raw)
	if type(raw) ~= "string" then
		return nil
	end
	local y, mo, d, h, mi, s, frac = raw:match("^(%d%d%d%d):(%d%d):(%d%d)%s+(%d%d):(%d%d):(%d%d)%.?(%d*)")
	if not y then
		return nil
	end
	if not is_valid_calendar(tonumber(y), tonumber(mo), tonumber(d), tonumber(h), tonumber(mi), tonumber(s)) then
		return nil
	end
	return { Y = y, m = mo, d = d, H = h, M = mi, S = s, frac = (frac and frac ~= "") and frac or nil }
end

local function format_timestamp(ts, fmt)
	return ((fmt or RENAME_DEFAULTS.date_format):gsub("%%([YmdHMS])", function(k) return ts[k] or ("%" .. k) end))
end

local function clean_token(val)
	if val == nil then
		return nil
	end
	local cleaned = tostring(val):gsub("[^%w]", "")
	return cleaned ~= "" and cleaned or nil
end

local function brand_strategy(make, cfg)
	local rename_cfg = (cfg and cfg.rename) or {}
	local default_strat = rename_cfg.default_suffix or RENAME_DEFAULTS.default_suffix
	if type(make) ~= "string" then
		return default_strat
	end
	local lower = make:lower()
	for brand, strat in pairs(rename_cfg.brand_suffix or {}) do
		if lower:find(brand:lower(), 1, true) then
			return strat
		end
	end
	return default_strat
end

local function dir_key(dir) return util.clean_path(dir):gsub("/+$", "") end

local function dir_ci_key(dir) return util.norm_path(dir):gsub("/+$", "") end

-- Validate a relative date subfolder template statically (timestamp tokens expand to digits only).
function M.validate_folder_format(folder_fmt)
	if type(folder_fmt) ~= "string" or folder_fmt == "" then
		return false, "folder_format must be a non-empty string"
	end
	if folder_fmt:find("[%z\1-\31]") or folder_fmt:find("\\", 1, true) then
		return false, "folder_format contains illegal characters"
	end
	if folder_fmt:sub(1, 1) == "/" or folder_fmt:sub(-1) == "/" or folder_fmt:find("//", 1, true) then
		return false, "folder_format must be a clean relative path"
	end
	for seg in folder_fmt:gmatch("[^/]+") do
		if seg == "." or seg == ".." or seg:match("^%s*$") then
			return false, "folder_format cannot contain '.' or '..' segments"
		end
	end
	return true, nil
end

local function active_folder_format(cfg)
	local rename_cfg = (cfg and cfg.rename) or {}
	if rename_cfg.group_by_date then
		if rename_cfg.folder_format == nil then
			return RENAME_DEFAULTS.folder_format
		end
		return rename_cfg.folder_format
	end
	return nil
end

-- Resolve target directory for a date subpath while preventing double-nesting when already inside that folder.
local function resolve_target_dir(source_dir, subpath)
	if not subpath or subpath == "" then
		return source_dir
	end
	local norm_dir = dir_ci_key(source_dir)
	local norm_sub = util.norm_path(subpath):gsub("^/+", ""):gsub("/+$", "")
	if norm_dir == norm_sub or (#norm_dir > #norm_sub and norm_dir:sub(-(#norm_sub + 1)) == "/" .. norm_sub) then
		return source_dir
	end
	return util.join_path(source_dir, subpath)
end

local function display_rel(base_dir, full_path)
	local clean_base = dir_key(base_dir)
	local clean_full = util.clean_path(full_path)
	if clean_base ~= "" and clean_full:sub(1, #clean_base + 1) == clean_base .. "/" then
		return clean_full:sub(#clean_base + 2)
	end
	if base_dir == "/" and clean_full:sub(1, 1) == "/" then
		return clean_full:sub(2)
	end
	local _, name = util.split_dir_name(full_path)
	return name
end

local function parse_asset_timestamp(asset, meta)
	if type(meta) ~= "table" then
		return nil, "no metadata"
	end
	if asset.kind == "video" then
		local ts = parse_timestamp(meta.CreationDate)
			or parse_timestamp(meta.DateTimeOriginal)
			or parse_timestamp(meta.MediaCreateDate)
			or parse_timestamp(meta.CreateDate)
		if not ts then
			return nil, "missing video creation timestamp"
		end
		return ts, nil
	end
	local ts = parse_timestamp(meta.DateTimeOriginal) or parse_timestamp(meta.CreateDate)
	if not ts then
		return nil, "missing DateTimeOriginal"
	end
	return ts, nil
end

local function compute_asset_target(asset, meta, cfg, folder_fmt)
	local ts, skip_reason = parse_asset_timestamp(asset, meta)
	if not ts then
		return nil, skip_reason
	end

	local rename_cfg = (cfg and cfg.rename) or {}
	local date_fmt = rename_cfg.date_format or RENAME_DEFAULTS.date_format
	local suffix_sep = rename_cfg.suffix_sep or RENAME_DEFAULTS.suffix_sep
	local dt = format_timestamp(ts, date_fmt)
	local target_dir = folder_fmt and resolve_target_dir(asset.dir, format_timestamp(ts, folder_fmt)) or asset.dir

	local suffix
	if asset.kind ~= "video" then
		local strat = brand_strategy(meta.Make, cfg)
		if strat == "shutter_count" then
			suffix = clean_token(meta.ShutterCount)
				or clean_token(meta.ImageCount)
				or clean_token(meta.SubSecTimeOriginal)
				or ts.frac
		elseif strat == "subsec" then
			suffix = clean_token(meta.SubSecTimeOriginal) or ts.frac
		end
	end

	return {
		base_stem = suffix and (dt .. suffix_sep .. suffix) or dt,
		dt = dt,
		has_suffix = suffix ~= nil,
		target_dir = target_dir,
	},
		nil
end

local function index_meta_by_ci(meta_by_path)
	local by_ci = {}
	for k, v in pairs(meta_by_path or {}) do
		by_ci[util.norm_path(k)] = v
	end
	return by_ci
end

-- Build case-folded existence index and record any case-colliding duplicates (e.g. A.NEF + a.NEF in same dir).
local function build_existing_index(assets, existing_set)
	local existing_ci, first_exact, collisions = {}, {}, {}
	local function record(p)
		local ek, ck = util.clean_path(p), util.norm_path(p)
		existing_ci[ck] = true
		if first_exact[ck] and first_exact[ck] ~= ek then
			collisions[ck] = true
		else
			first_exact[ck] = ek
		end
	end
	for k, v in pairs(existing_set or {}) do
		if v then
			record(k)
		end
	end
	for _, asset in ipairs(assets) do
		record(asset.path)
		for _, item in ipairs(asset.sidecars or {}) do
			if not item.ambiguous then
				record(item.from)
			end
		end
	end
	return existing_ci, collisions
end

-- Iron law: refuse any asset touching case-colliding files or sidecars in the same directory.
local function filter_case_collisions(assets, collisions)
	local clean, conflicts = {}, {}
	for _, asset in ipairs(assets) do
		local reason
		if collisions[util.norm_path(asset.path)] then
			reason = "case-colliding files in directory"
		else
			for _, item in ipairs(asset.sidecars or {}) do
				if item.ambiguous then
					reason = item.reason or "ambiguous sidecar"
					break
				elseif collisions[util.norm_path(item.from)] then
					reason = "case-colliding sidecars in directory"
					break
				end
			end
		end
		if reason then
			conflicts[#conflicts + 1] = { path = asset.path, reason = reason }
		else
			clean[#clean + 1] = asset
		end
	end
	return clean, conflicts
end

-- Stage 3a: Group same-shot RAW+JPG pairs by (dir, orig_stem, dt), preferring RAW's richer suffix.
local function build_groups(assets, meta_by_ci, cfg)
	local rename_cfg = cfg.rename or {}
	local pair_raw_jpg = rename_cfg.pair_raw_jpg ~= false
	local lowercase_ext = rename_cfg.lowercase_ext == true
	local folder_fmt = active_folder_format(cfg)
	local format_err
	if folder_fmt ~= nil then
		local valid
		valid, format_err = M.validate_folder_format(folder_fmt)
		if not valid then
			folder_fmt = nil
		end
	end

	local sorted = {}
	for i, asset in ipairs(assets) do
		sorted[i] = asset
	end
	table.sort(sorted, function(a, b) return a.path < b.path end)

	local groups, group_by_key, skipped, asset_to_group = {}, {}, {}, {}
	for _, asset in ipairs(sorted) do
		local target, reason
		if format_err then
			reason = format_err
		else
			target, reason = compute_asset_target(asset, meta_by_ci[util.norm_path(asset.path)], cfg, folder_fmt)
		end

		if not target then
			skipped[#skipped + 1] = { path = asset.path, reason = reason or "skipped" }
		else
			local is_raw = asset.kind == "photo" and not exif.is_direct_image(asset.name, cfg)
			local priority = (is_raw and 2 or 0) + (target.has_suffix and 1 or 0)
			local entry = {
				asset = asset,
				target_ext = lowercase_ext and asset.ext:lower() or asset.ext,
			}
			local group_key = (pair_raw_jpg and asset.kind == "photo")
					and (dir_key(asset.dir) .. "\0" .. asset.stem:lower() .. "\0" .. target.dt:lower())
				or util.norm_path(asset.path)

			local group = group_by_key[group_key]
			local lower_ext = asset.ext:lower()
			if not group or group.exts_seen[lower_ext] then
				group = {
					dir = asset.dir,
					target_dir = target.target_dir,
					base_stem = target.base_stem,
					best_priority = priority,
					exts_seen = {},
					entries = {},
				}
				if not group_by_key[group_key] then
					group_by_key[group_key] = group
				end
				groups[#groups + 1] = group
			elseif priority > group.best_priority then
				group.base_stem, group.best_priority = target.base_stem, priority
			end
			group.exts_seen[lower_ext] = true
			group.entries[#group.entries + 1] = entry
			asset_to_group[asset] = group
		end
	end
	return groups, skipped, asset_to_group
end

local function build_media_ext_set(cfg)
	local set = config.to_set(cfg and cfg.rename and cfg.rename.photo_exts or RENAME_DEFAULTS.photo_exts)
	for ext in pairs(config.to_set(cfg and cfg.rename and cfg.rename.video_exts or RENAME_DEFAULTS.video_exts)) do
		set[ext] = true
	end
	return set
end

-- Index unselected media files in `existing_ci` by (dir_key, lower_stem) for stem-sidecar sibling detection.
local function index_unselected_media(assets, existing_ci, cfg)
	local media_exts = build_media_ext_set(cfg)
	local asset_set = {}
	for _, asset in ipairs(assets) do
		asset_set[util.norm_path(asset.path)] = true
	end
	local by_stem = {}
	for path in pairs(existing_ci or {}) do
		if not asset_set[path] then
			local p_dir, p_name = util.split_dir_name(path)
			local p_stem, p_ext = util.split_ext(p_name)
			if media_exts[p_ext:lower()] then
				local key = dir_key(p_dir) .. "\0" .. p_stem:lower()
				by_stem[key] = by_stem[key] or {}
				by_stem[key][#by_stem[key] + 1] = p_name
			end
		end
	end
	return by_stem
end

-- Ensure shared sidecars (e.g. stem-based XMP) move only when every claiming media file is in the same shot group.
local function filter_ambiguous_sidecars(assets, groups, asset_to_group, existing_ci, cfg)
	local unselected_by_stem = index_unselected_media(assets, existing_ci, cfg)
	local claims = {}
	local function add_claim(sc_key, group, owner_name)
		local c = claims[sc_key]
		if not c then
			c = { groups = {}, group_count = 0, names = {}, seen = {}, external = false }
			claims[sc_key] = c
		end
		if not c.seen[owner_name] then
			c.seen[owner_name] = true
			c.names[#c.names + 1] = owner_name
		end
		if group then
			if not c.groups[group] then
				c.groups[group] = true
				c.group_count = c.group_count + 1
			end
		else
			c.external = true
		end
	end

	for _, asset in ipairs(assets) do
		local group = asset_to_group[asset]
		for _, item in ipairs(asset.sidecars or {}) do
			local sc_key = util.norm_path(item.from)
			add_claim(sc_key, group, asset.name)
			if item.mode == "stem" then
				local sib_key = dir_key(asset.dir) .. "\0" .. asset.stem:lower()
				for _, sib_name in ipairs(unselected_by_stem[sib_key] or {}) do
					add_claim(sc_key, nil, sib_name)
				end
			end
		end
	end

	local ambiguous_reason = {}
	for sc_path, c in pairs(claims) do
		if c.group_count > 1 or (c.group_count >= 1 and c.external) then
			table.sort(c.names)
			local _, sc_name = util.split_dir_name(sc_path)
			local reason = string.format("ambiguous shared sidecar %s (shared by %s)", sc_name, table.concat(c.names, ", "))
			for group in pairs(c.groups) do
				ambiguous_reason[group] = ambiguous_reason[group] or reason
			end
		end
	end

	local clean_groups, conflicts = {}, {}
	for _, group in ipairs(groups) do
		local reason = ambiguous_reason[group]
		if reason then
			for _, entry in ipairs(group.entries) do
				conflicts[#conflicts + 1] = { path = entry.asset.path, reason = reason }
			end
		else
			clean_groups[#clean_groups + 1] = group
		end
	end
	return clean_groups, conflicts
end

local function mark_group_sources(group, target_map, val)
	for _, entry in ipairs(group.entries) do
		target_map[util.norm_path(entry.asset.path)] = val
		for _, item in ipairs(entry.asset.sidecars or {}) do
			target_map[util.norm_path(item.from)] = val
		end
	end
end

-- Return the group's already-valid stem if it matches `<base_stem>` or `<base_stem><sep><N>` (N >= 1).
local function existing_valid_stem(group, sep)
	local first_stem = group.entries[1] and group.entries[1].asset.stem
	if not first_stem then
		return nil
	end
	if first_stem == group.base_stem then
		return first_stem
	end
	local prefix = escape_lua_pat(group.base_stem .. sep)
	if first_stem:match("^" .. prefix .. "[1-9]%d*$") then
		return first_stem
	end
	return nil
end

-- Stage 3b: Partition already-correctly-named groups (including valid burst `-N` suffixes) from pending groups.
local function partition_unchanged(groups, sep)
	local pending, reserved, moving = {}, {}, {}
	local unchanged = 0

	for _, group in ipairs(groups) do
		local cand_stem = existing_valid_stem(group, sep)
		local all_same = cand_stem ~= nil
		if all_same then
			for _, entry in ipairs(group.entries) do
				local expected = util.join_path(group.target_dir, util.with_ext(cand_stem, entry.target_ext))
				if util.clean_path(expected) ~= util.clean_path(entry.asset.path) then
					all_same = false
					break
				end
				for _, item in ipairs(entry.asset.sidecars or {}) do
					local expected_sc = item.target(cand_stem, entry.target_ext, group.target_dir)
					if util.clean_path(expected_sc) ~= util.clean_path(item.from) then
						all_same = false
						break
					end
				end
				if not all_same then
					break
				end
			end
		end

		if all_same then
			mark_group_sources(group, reserved, true)
			unchanged = unchanged + #group.entries
		else
			mark_group_sources(group, moving, true)
			pending[#pending + 1] = group
		end
	end

	return pending, reserved, moving, unchanged
end

-- Stage 3c: Find the lowest collision-free counter suffix for a shot group (primary + all sidecars).
local function find_group_targets(group, group_id, state, sep)
	local self_sources = {}
	mark_group_sources(group, self_sources, true)

	local function is_blocked(cand_path)
		local ck = util.norm_path(cand_path)
		if state.reserved[ck] then
			return true
		end
		return state.existing[ck] == true and not self_sources[ck] and not state.moving[ck]
	end

	for counter = 0, MAX_COLLISIONS do
		local cand_stem = counter == 0 and group.base_stem or (group.base_stem .. sep .. tostring(counter))
		local ok, local_seen, primary_targets, sidecar_ops, local_sidecar_from = true, {}, {}, {}, {}

		for i, entry in ipairs(group.entries) do
			local new_name = util.with_ext(cand_stem, entry.target_ext)
			local new_path = util.join_path(group.target_dir, new_name)
			local new_ci = util.norm_path(new_path)
			if local_seen[new_ci] or is_blocked(new_path) then
				ok = false
				break
			end
			local_seen[new_ci] = true
			primary_targets[i] = { new_name = new_name, new_path = new_path }

			for _, item in ipairs(entry.asset.sidecars or {}) do
				local from_ci = util.norm_path(item.from)
				if not state.seen_sidecars[from_ci] and not local_sidecar_from[from_ci] then
					local target_path = item.target(cand_stem, entry.target_ext, group.target_dir)
					local target_ci = util.norm_path(target_path)
					if local_seen[target_ci] or is_blocked(target_path) then
						ok = false
						break
					end
					local_seen[target_ci] = true
					local_sidecar_from[from_ci] = true
					sidecar_ops[#sidecar_ops + 1] = {
						from = item.from,
						to = target_path,
						kind = "sidecar:" .. item.kind,
						group_id = group_id,
					}
				end
			end
			if not ok then
				break
			end
		end

		if ok then
			return primary_targets, sidecar_ops
		end
	end

	return nil, nil
end

local function allocate_pending_groups(pending, base_reserved, moving, existing_ci, sep)
	while true do
		local reserved = {}
		for k, v in pairs(base_reserved) do
			reserved[k] = v
		end
		local state = { reserved = reserved, moving = moving, existing = existing_ci, seen_sidecars = {} }
		local raw_ops, conflicts, dest_folders, planned_targets = {}, {}, {}, {}
		local counts = { photos = 0, videos = 0, sidecars = 0, folders = 0, unchanged = 0, conflicts = 0 }
		local need_replan = false

		for group_id, group in ipairs(pending) do
			local primary_targets, sidecar_ops = find_group_targets(group, group_id, state, sep)
			if not primary_targets then
				for _, entry in ipairs(group.entries) do
					counts.conflicts = counts.conflicts + 1
					conflicts[#conflicts + 1] = { path = entry.asset.path, reason = "unable to resolve collision" }
					if planned_targets[util.norm_path(entry.asset.path)] then
						need_replan = true
					end
					for _, item in ipairs(entry.asset.sidecars or {}) do
						if planned_targets[util.norm_path(item.from)] then
							need_replan = true
						end
					end
				end
				if moving[util.norm_path(group.entries[1].asset.path)] then
					mark_group_sources(group, moving, nil)
				else
					need_replan = false
				end
				if need_replan then
					break
				end
			else
				local moved_dir = dir_key(group.target_dir) ~= dir_key(group.dir)
				for i, entry in ipairs(group.entries) do
					local target = primary_targets[i]
					local target_ci = util.norm_path(target.new_path)
					reserved[target_ci] = true
					planned_targets[target_ci] = true
					if util.clean_path(entry.asset.path) ~= util.clean_path(target.new_path) then
						if moved_dir then
							local folder_key = dir_key(group.target_dir)
							if not dest_folders[folder_key] then
								dest_folders[folder_key] = true
								counts.folders = counts.folders + 1
							end
						end
						raw_ops[#raw_ops + 1] = {
							from = entry.asset.path,
							to = target.new_path,
							kind = entry.asset.kind,
							group_id = group_id,
							old_name = display_rel(group.dir, entry.asset.path),
							new_name = display_rel(group.dir, target.new_path),
						}
						if entry.asset.kind == "video" then
							counts.videos = counts.videos + 1
						else
							counts.photos = counts.photos + 1
						end
					else
						counts.unchanged = counts.unchanged + 1
					end
				end

				for _, sidecar_op in ipairs(sidecar_ops) do
					state.seen_sidecars[util.norm_path(sidecar_op.from)] = true
					local target_ci = util.norm_path(sidecar_op.to)
					reserved[target_ci] = true
					planned_targets[target_ci] = true
					if util.clean_path(sidecar_op.from) ~= util.clean_path(sidecar_op.to) then
						sidecar_op.old_name = display_rel(group.dir, sidecar_op.from)
						sidecar_op.new_name = display_rel(group.dir, sidecar_op.to)
						raw_ops[#raw_ops + 1] = sidecar_op
						counts.sidecars = counts.sidecars + 1
					end
				end
			end
		end

		if not need_replan then
			return raw_ops, counts, conflicts
		end
	end
end

-- Pure deterministic rename planner.
function M.plan(assets, meta_by_path, existing_set, cfg)
	local sep = (cfg.rename and cfg.rename.collision_sep) or RENAME_DEFAULTS.collision_sep
	local existing_ci, case_collisions = build_existing_index(assets, existing_set)
	local safe_assets, collision_conflicts = filter_case_collisions(assets, case_collisions)

	local raw_groups, skipped, asset_to_group = build_groups(safe_assets, index_meta_by_ci(meta_by_path), cfg)
	local groups, ambiguous_conflicts =
		filter_ambiguous_sidecars(safe_assets, raw_groups, asset_to_group, existing_ci, cfg)
	local pending, reserved, moving, unchanged = partition_unchanged(groups, sep)
	local raw_ops, counts, plan_conflicts = allocate_pending_groups(pending, reserved, moving, existing_ci, sep)

	local conflicts = {}
	for _, list in ipairs({ collision_conflicts, ambiguous_conflicts, plan_conflicts }) do
		for _, c in ipairs(list) do
			conflicts[#conflicts + 1] = c
		end
	end

	local ordered, blocked = M.resolve_execution_order(raw_ops, existing_ci)
	for _, op in ipairs(blocked) do
		conflicts[#conflicts + 1] = { path = op.from, reason = "destination blocked by non-moving file" }
	end

	counts.unchanged = counts.unchanged + unchanged
	counts.skipped = #skipped
	counts.conflicts = #conflicts

	return {
		ops = ordered,
		logical_ops = raw_ops,
		counts = counts,
		skipped = skipped,
		conflicts = conflicts,
	}
end

-- Find an operation participating in a true cycle within `pending` (ignores ops blocked by non-moving files).
local function find_cycle_op(pending)
	local by_from = {}
	for _, op in ipairs(pending) do
		by_from[util.norm_path(op.from)] = op
	end
	local state = {} -- 1 = visiting, 2 = visited
	for _, start in ipairs(pending) do
		if not state[start] then
			local cur, path = start, {}
			while cur and not state[cur] do
				state[cur] = 1
				path[#path + 1] = cur
				cur = by_from[util.norm_path(cur.to)]
			end
			if cur and state[cur] == 1 then
				return cur
			end
			for _, node in ipairs(path) do
				state[node] = 2
			end
		end
	end
	return nil
end

-- Order operations to resolve dependency chains and cycles via temporary hops without ever overwriting targets.
-- Returns `(ordered_ops, blocked_ops)`.
function M.resolve_execution_order(raw_ops, existing_set)
	local pending, occupied = {}, {}
	for k, v in pairs(existing_set or {}) do
		if v then
			occupied[util.norm_path(k)] = true
		end
	end
	for i, op in ipairs(raw_ops) do
		pending[i] = {
			from = op.from,
			to = op.to,
			kind = op.kind,
			group_id = op.group_id,
			old_name = op.old_name,
			new_name = op.new_name,
		}
		occupied[util.norm_path(op.from)] = true
	end

	local ordered, tmp_seq = {}, 0
	local function next_temp_path(base_from)
		local tmp_path
		repeat
			tmp_seq = tmp_seq + 1
			tmp_path = base_from .. ".photography_tmp_" .. tostring(tmp_seq)
		until not occupied[util.norm_path(tmp_path)]
		return tmp_path
	end

	local max_steps = #raw_ops * 3 + 16
	local steps = 0
	while #pending > 0 and steps < max_steps do
		steps = steps + 1
		local progressed, i = false, 1
		while i <= #pending do
			local op = pending[i]
			local from_exact, to_exact = util.clean_path(op.from), util.clean_path(op.to)
			local from_ci, to_ci = util.norm_path(op.from), util.norm_path(op.to)
			if from_exact == to_exact then
				table.remove(pending, i)
				progressed = true
			elseif from_ci == to_ci then
				-- Route case-only self-renames through a temp hop so commit_ops enforces one universal no-overwrite rule.
				local tmp_path = next_temp_path(op.from)
				ordered[#ordered + 1] =
					{ from = op.from, to = tmp_path, kind = op.kind, group_id = op.group_id, is_temp = true }
				ordered[#ordered + 1] = {
					from = tmp_path,
					to = op.to,
					kind = op.kind,
					group_id = op.group_id,
					old_name = op.old_name,
					new_name = op.new_name,
				}
				table.remove(pending, i)
				progressed = true
			elseif not occupied[to_ci] then
				ordered[#ordered + 1] = op
				occupied[from_ci] = nil
				occupied[to_ci] = true
				table.remove(pending, i)
				progressed = true
			else
				i = i + 1
			end
		end

		if not progressed then
			local cycle_op = find_cycle_op(pending)
			if not cycle_op then
				break
			end
			local tmp_path = next_temp_path(cycle_op.from)
			ordered[#ordered + 1] = {
				from = cycle_op.from,
				to = tmp_path,
				kind = cycle_op.kind,
				group_id = cycle_op.group_id,
				is_temp = true,
			}
			occupied[util.norm_path(cycle_op.from)] = nil
			occupied[util.norm_path(tmp_path)] = true
			cycle_op.from = tmp_path
		end
	end

	return ordered, pending
end

local function rollback_dirs(created_dirs, rmdir)
	if not rmdir then
		return 0
	end
	local failed = 0
	for i = #created_dirs, 1, -1 do
		if not rmdir(created_dirs[i]) then
			failed = failed + 1
		end
	end
	return failed
end

local function dir_error_result(path, msg, created_dirs, rmdir)
	return {
		ok = false,
		failed_index = 0,
		failed_op = { from = path, to = path, old_name = path, new_name = path },
		err = msg,
		rolled_back = 0,
		rollback_failed = rollback_dirs(created_dirs, rmdir),
		unrecovered = {},
	}
end

-- Create missing destination parent directories shallowest-first, rejecting file collisions and stat errors upfront.
local function ensure_target_dirs(ops, io_ops)
	if not io_ops.mkdir then
		return {}, nil
	end
	local created_dirs, ensured = {}, {}
	for _, op in ipairs(ops) do
		local parent = util.split_dir_name(op.to)
		local parent_key = dir_key(parent)
		if parent ~= "" and parent ~= "." and parent ~= "/" and not ensured[parent_key] then
			local chain = {}
			local cur = parent
			while cur ~= "" and cur ~= "." and cur ~= "/" and not ensured[dir_key(cur)] do
				local kind, stat_err = io_ops.stat(cur)
				if stat_err then
					return nil,
						dir_error_result(
							cur,
							"cannot inspect destination directory: " .. tostring(stat_err),
							created_dirs,
							io_ops.rmdir
						)
				end
				if kind == "dir" then
					break
				elseif kind ~= nil then
					return nil,
						dir_error_result(cur, "destination directory path is an existing file", created_dirs, io_ops.rmdir)
				end
				chain[#chain + 1] = cur
				local up = util.split_dir_name(cur)
				if up == cur then
					break
				end
				cur = up
			end
			for i = #chain, 1, -1 do
				local dir_path = chain[i]
				local ok, mkdir_err = io_ops.mkdir(dir_path)
				if not ok then
					return nil,
						dir_error_result(
							dir_path,
							"mkdir failed: " .. tostring(mkdir_err or "unable to create directory"),
							created_dirs,
							io_ops.rmdir
						)
				end
				created_dirs[#created_dirs + 1] = dir_path
				ensured[dir_key(dir_path)] = true
			end
			ensured[parent_key] = true
		end
	end
	return created_dirs, nil
end

-- Best-effort removal of emptied source sidecar subdirectories (never touches primary source directories).
local function cleanup_empty_sidecar_dirs(ops, rmdir)
	if not rmdir then
		return
	end
	local primary_src_dirs = {}
	for _, op in ipairs(ops) do
		if not op.is_temp and not (op.kind and op.kind:match("^sidecar:")) then
			local src_dir = util.split_dir_name(op.from)
			primary_src_dirs[dir_key(src_dir)] = true
		end
	end

	local seen, candidates = {}, {}
	for _, op in ipairs(ops) do
		if not op.is_temp and op.kind and op.kind:match("^sidecar:") then
			local src_dir = util.split_dir_name(op.from)
			local dst_dir = util.split_dir_name(op.to)
			local src_key = dir_key(src_dir)
			if src_key ~= dir_key(dst_dir) and not primary_src_dirs[src_key] and not seen[src_key] then
				seen[src_key] = true
				candidates[#candidates + 1] = src_dir
			end
		end
	end

	table.sort(candidates, function(a, b) return #a > #b end)
	for _, dir_path in ipairs(candidates) do
		rmdir(dir_path)
	end
end

-- Universal no-overwrite move used by BOTH forward commit and rollback.
local function safe_move(from, to, io_ops)
	local kind, stat_err = io_ops.stat(to)
	if stat_err then
		return false, "cannot verify target state: " .. tostring(stat_err)
	end
	if kind ~= nil then
		return false, "target already exists on disk (TOCTOU conflict)"
	end
	local ok, err = io_ops.rename(from, to)
	if not ok then
		return false, tostring(err or "rename failed")
	end
	return true, nil
end

-- Execute ordered operations with transactional mkdir, universal no-overwrite guard, and safe reverse rollback.
function M.commit_ops(ops, io_ops)
	local created_dirs, dir_err = ensure_target_dirs(ops, io_ops)
	if not created_dirs then
		return dir_err
	end

	local completed, logical_done = {}, 0
	for idx, op in ipairs(ops) do
		local ok, err_msg = safe_move(op.from, op.to, io_ops)
		if not ok then
			local rolled_back, rollback_failed, unrecovered = 0, 0, {}
			for r = #completed, 1, -1 do
				local prev = completed[r]
				local rb_ok, rb_err = safe_move(prev.to, prev.from, io_ops)
				if rb_ok then
					rolled_back = rolled_back + 1
				else
					rollback_failed = rollback_failed + 1
					unrecovered[#unrecovered + 1] = { from = prev.to, to = prev.from, reason = rb_err }
				end
			end
			rollback_failed = rollback_failed + rollback_dirs(created_dirs, io_ops.rmdir)
			return {
				ok = false,
				failed_index = idx,
				failed_op = op,
				err = err_msg,
				rolled_back = rolled_back,
				rollback_failed = rollback_failed,
				unrecovered = unrecovered,
			}
		end

		completed[#completed + 1] = op
		if not op.is_temp then
			logical_done = logical_done + 1
		end
	end

	cleanup_empty_sidecar_dirs(ops, io_ops.rmdir)
	return {
		ok = true,
		done = logical_done,
		created_dirs = #created_dirs,
		rolled_back = 0,
		rollback_failed = 0,
		unrecovered = {},
	}
end

function M.format_summary(plan, cfg, dry_run)
	local c = plan.counts
	local counts_line = string.format("  Photos: %d  |  Videos: %d  |  Sidecars: %d", c.photos, c.videos, c.sidecars)
	if (c.folders or 0) > 0 then
		counts_line = counts_line .. string.format("  |  Folders: %d", c.folders)
	end
	local lines = {
		dry_run and "[Dry Run] Rename Plan:" or "Rename Plan:",
		counts_line,
		string.format("  Unchanged: %d  |  Skipped: %d  |  Conflicts: %d", c.unchanged, c.skipped, c.conflicts),
	}

	local limit = (cfg.rename and cfg.rename.confirm_preview_limit) or RENAME_DEFAULTS.confirm_preview_limit
	if #plan.logical_ops > 0 then
		lines[#lines + 1] = ""
		lines[#lines + 1] = "Preview:"
		local shown = math.min(limit, #plan.logical_ops)
		for i = 1, shown do
			local op = plan.logical_ops[i]
			lines[#lines + 1] = string.format("  %s  ->  %s", op.old_name or op.from, op.new_name or op.to)
		end
		if #plan.logical_ops > shown then
			lines[#lines + 1] = string.format("  ... and %d more", #plan.logical_ops - shown)
		end
	end
	return table.concat(lines, "\n")
end

-- Stage 1 helper: list regular local entries via Yazi fs.read_dir.
-- Returns `(files, names)` on success, `(nil, nil)` on NotFound, or `(nil, err)` on real read errors.
local function list_dir_entries(dir_path)
	local entries, err = fs.read_dir(Url(dir_path), {})
	if not entries then
		if err == nil or util.is_not_found_err(err) then
			return nil, nil
		end
		return nil, err
	end
	local files, names = {}, {}
	for _, f in ipairs(entries) do
		if not f.cha.is_dir then
			local full = util.local_path(f.url)
			if full then
				local _, name = util.split_dir_name(full)
				names[#names + 1] = name
				files[#files + 1] = { path = full, name = name }
			end
		end
	end
	return files, names
end

-- Stage 1: Resolve local candidate paths, dynamically index configured sidecar subdirs, and discover sidecars.
-- Returns ({ assets, scan_paths, existing_set, index_dir }?, err_string?)
local function collect_assets(scope, flags, cfg)
	local raw_dir_cache = {}
	local function read_dir_cached(dir)
		local key = dir_key(dir)
		local cached = raw_dir_cache[key]
		if cached ~= nil then
			if cached == false then
				return nil, nil
			end
			if cached.err ~= nil then
				return nil, cached.err
			end
			return cached.files, cached.names
		end
		local files, names_or_err = list_dir_entries(dir)
		if not files then
			raw_dir_cache[key] = names_or_err ~= nil and { err = names_or_err } or false
			return nil, names_or_err
		end
		raw_dir_cache[key] = { files = files, names = names_or_err }
		return files, names_or_err
	end

	local raw_paths
	local has_selected = scope.has_selected or #scope.selected > 0 or scope.skipped_nonlocal > 0
	if has_selected then
		raw_paths = scope.selected
	else
		if not scope.cwd then
			return nil, "Batch rename is only supported for local filesystem directories."
		end
		local files, err = read_dir_cached(scope.cwd)
		if not files then
			return nil, "Failed to read directory: " .. tostring(err or "directory not found")
		end
		raw_paths = {}
		for i, f in ipairs(files) do
			raw_paths[i] = f.path
		end
	end

	local photo_exts = config.to_set(cfg.rename.photo_exts)
	local video_exts = config.to_set(cfg.rename.video_exts)
	local sidecar_rules = sidecar.active_rules(cfg)
	local dir_cache, existing_set = {}, {}

	local function record_existing(files)
		for _, f in ipairs(files) do
			existing_set[util.clean_path(f.path)] = true
		end
	end

	local function index_dir(dir)
		local key = dir_key(dir)
		if not dir_cache[key] then
			local built, idx_err = sidecar.build_dir_index(dir, sidecar_rules, read_dir_cached, record_existing)
			if not built then
				return nil, idx_err
			end
			dir_cache[key] = built
		end
		return dir_cache[key], nil
	end

	local assets, scan_paths = {}, {}
	for _, full_path in ipairs(raw_paths) do
		local dir, name = util.split_dir_name(full_path)
		local stem, ext = util.split_ext(name)
		local lower_ext = ext:lower()
		local kind
		if photo_exts[lower_ext] and not flags.only_videos then
			kind = "photo"
		elseif video_exts[lower_ext] and not flags.only_photos then
			kind = "video"
		end

		if kind then
			local idx, idx_err = index_dir(dir)
			if not idx then
				return nil, idx_err
			end
			assets[#assets + 1] = {
				path = full_path,
				dir = dir,
				name = name,
				stem = stem,
				ext = ext,
				kind = kind,
				sidecars = sidecar.discover(dir, name, sidecar_rules, idx.dir_idx, idx.subdir_indices),
			}
			scan_paths[#scan_paths + 1] = full_path
		end
	end

	return { assets = assets, scan_paths = scan_paths, existing_set = existing_set, index_dir = index_dir }, nil
end

local function effective_cfg(cfg, flags)
	local has_override_fmt = flags.folder_format ~= nil
	if not flags.group and not flags.no_group and not has_override_fmt then
		return cfg
	end
	local eff, eff_rename = {}, {}
	for k, v in pairs(cfg) do
		eff[k] = v
	end
	for k, v in pairs(cfg.rename or {}) do
		eff_rename[k] = v
	end
	if flags.no_group then
		eff_rename.group_by_date = false
	elseif has_override_fmt then
		eff_rename.group_by_date = true
		eff_rename.folder_format = flags.folder_format
	elseif flags.group then
		eff_rename.group_by_date = true
	end
	eff.rename = eff_rename
	return eff
end

-- Stage 2.5: Pre-scan existing destination date folders (and their sidecar subdirs) to prevent collisions.
local function prescan_target_dirs(assets, meta_by_ci, index_dir, folder_fmt)
	if not folder_fmt then
		return true, nil
	end
	for _, asset in ipairs(assets) do
		local ts = parse_asset_timestamp(asset, meta_by_ci[util.norm_path(asset.path)])
		if ts then
			local _, idx_err = index_dir(resolve_target_dir(asset.dir, format_timestamp(ts, folder_fmt)))
			if idx_err then
				return false, idx_err
			end
		end
	end
	return true, nil
end

local function notify(content, level)
	ya.notify { title = "Photography Rename", content = content, level = level or "info", timeout = 6 }
end

local function parse_run_flags(args)
	local a = args or {}
	return {
		dry_run = a["dry-run"] == true,
		only_photos = a.photos == true,
		only_videos = a.videos == true,
		group = a.group == true,
		no_group = a["no-group"] == true,
		folder_format = a["folder-format"],
	}
end

local function confirm_plan(plan, scope, run_cfg, dry_run)
	local summary = M.format_summary(plan, run_cfg, dry_run)
	if scope.skipped_nonlocal > 0 then
		summary = summary .. string.format("\n\nNote: %d non-local selected item(s) were ignored.", scope.skipped_nonlocal)
	end
	local dialog_h = math.min(26, math.max(12, 8 + math.min(#plan.logical_ops, run_cfg.rename.confirm_preview_limit)))

	local title = "Confirm Batch Rename"
	local body_text = summary
	if dry_run then
		title = "Photography Rename (Dry Run)"
		body_text = summary .. "\n\n(Dry run: no files will be modified.)"
		dialog_h = dialog_h + 2
	end

	local confirmed = ya.confirm {
		pos = { "center", w = run_cfg.rename.confirm_width, h = dialog_h },
		title = title,
		body = ui.Text(body_text):wrap(ui.Wrap.YES),
	}
	if dry_run then
		return false
	end
	if not confirmed then
		notify("Cancelled.")
		return false
	end
	return true
end

local function report_commit_result(res, plan, scope)
	if not res.ok then
		ya.err(
			string.format(
				"photography rename aborted at %s -> %s (%s); rolled back %d ops (%d rollback errors)",
				res.failed_op.from,
				res.failed_op.to,
				res.err,
				res.rolled_back,
				res.rollback_failed
			)
		)
		local unrecovered = res.unrecovered or {}
		local unrec_note = ""
		if #unrecovered > 0 then
			local list = {}
			for _, u in ipairs(unrecovered) do
				ya.err(string.format("photography rename unrecovered: %s -> %s (%s)", u.from, u.to, tostring(u.reason)))
				list[#list + 1] = select(2, util.split_dir_name(u.from)) .. " -> " .. select(2, util.split_dir_name(u.to))
			end
			unrec_note = " Unrecovered: " .. table.concat(list, ", ")
		end
		local rb_note = res.rollback_failed > 0 and string.format(" (%d rollback failures!)", res.rollback_failed) or ""
		return notify(
			string.format(
				"Aborted: %s -> %s (%s). Rolled back %d step(s)%s.%s",
				res.failed_op.old_name or res.failed_op.from,
				res.failed_op.new_name or res.failed_op.to,
				res.err,
				res.rolled_back,
				rb_note,
				unrec_note
			),
			"error"
		)
	end

	if #scope.selected > 0 then
		ya.emit("escape", { visual = true, select = true })
	end

	local folder_suffix = plan.counts.folders > 0 and string.format(" into %d date folder(s)", plan.counts.folders) or ""
	notify(
		string.format(
			"Renamed %d files (%d photos, %d videos, %d sidecars)%s.",
			res.done,
			plan.counts.photos,
			plan.counts.videos,
			plan.counts.sidecars,
			folder_suffix
		)
	)
end

-- Interactive entry point inside Yazi.
function M.run(args, cfg, get_scope)
	local flags = parse_run_flags(args)
	local run_cfg = effective_cfg(cfg, flags)
	local folder_fmt = active_folder_format(run_cfg)
	if folder_fmt ~= nil then
		local valid, format_err = M.validate_folder_format(folder_fmt)
		if not valid then
			return notify("Invalid folder_format: " .. tostring(format_err), "error")
		end
	end

	local scope = get_scope()
	if not scope then
		return notify("Cannot determine current directory", "error")
	end

	local collected, err = collect_assets(scope, flags, run_cfg)
	if not collected then
		return notify(err, "error")
	end
	if #collected.assets == 0 then
		local extra = scope.skipped_nonlocal > 0
				and string.format(" (%d non-local item(s) ignored)", scope.skipped_nonlocal)
			or ""
		return notify("No matching local photo or video files found." .. extra, "warn")
	end

	local records, scan_err = exif.batch_read_rename_meta(collected.scan_paths, run_cfg)
	if not records then
		return notify(tostring(scan_err), "error")
	end

	local meta_by_path = {}
	for _, rec in ipairs(records) do
		if type(rec) == "table" and rec.SourceFile then
			meta_by_path[rec.SourceFile] = rec
		end
	end

	local meta_by_ci = index_meta_by_ci(meta_by_path)
	local prescan_ok, prescan_err = prescan_target_dirs(collected.assets, meta_by_ci, collected.index_dir, folder_fmt)
	if not prescan_ok then
		return notify(tostring(prescan_err), "error")
	end

	local plan = M.plan(collected.assets, meta_by_path, collected.existing_set, run_cfg)
	if #plan.ops == 0 then
		local conflict_note = ""
		if #plan.conflicts > 0 then
			conflict_note = " First conflict: " .. tostring(plan.conflicts[1].reason)
		end
		return notify(
			string.format(
				"Nothing to rename (unchanged: %d, skipped: %d, conflicts: %d).%s",
				plan.counts.unchanged,
				plan.counts.skipped,
				plan.counts.conflicts,
				conflict_note
			),
			plan.counts.conflicts > 0 and "warn" or "info"
		)
	end

	if not confirm_plan(plan, scope, run_cfg, flags.dry_run) then
		return
	end

	local res = M.commit_ops(plan.ops, {
		stat = function(p)
			local cha, cha_err = fs.cha(Url(p))
			if cha then
				return cha.is_dir and "dir" or "file", nil
			end
			if cha_err ~= nil and not util.is_not_found_err(cha_err) then
				return nil, cha_err
			end
			return nil, nil
		end,
		rename = function(a, b) return fs.rename(Url(a), Url(b)) end,
		mkdir = function(d) return fs.create("dir", Url(d)) end,
		rmdir = function(d) return fs.remove("dir", Url(d)) end,
	})
	report_commit_result(res, plan, scope)
end

return M
