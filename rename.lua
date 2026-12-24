-- Transactional batch rename engine for photography workflows.
-- Pipeline: Collect -> Chunked Scan -> Pure Plan & Cycle Resolution -> Confirm -> Atomic Commit/Rollback.
local util = require(".util")
local config = require(".config")
local exif = require(".exif")
local sidecar = require(".sidecar")

local M = {}

local MAX_COLLISIONS = 9999
local RENAME_DEFAULTS = config.DEFAULTS.rename

-- Parse ExifTool timestamps ("2026:05:12 18:11:59", "+09:00", ".42Z"). Rejects zeroed dates.
function M.parse_timestamp(raw)
	if type(raw) ~= "string" then
		return nil
	end
	local y, mo, d, h, mi, s, frac = raw:match("^(%d%d%d%d):(%d%d):(%d%d)%s+(%d%d):(%d%d):(%d%d)%.?(%d*)")
	if not y or y == "0000" or mo == "00" or d == "00" then
		return nil
	end
	return { Y = y, m = mo, d = d, H = h, M = mi, S = s, frac = (frac and frac ~= "") and frac or nil }
end

function M.format_timestamp(ts, fmt)
	return ((fmt or RENAME_DEFAULTS.date_format):gsub("%%([YmdHMS])", function(k) return ts[k] or ("%" .. k) end))
end

local function clean_token(val)
	if val == nil then
		return nil
	end
	local cleaned = tostring(val):gsub("[^%w]", "")
	return cleaned ~= "" and cleaned or nil
end

function M.brand_strategy(make, cfg)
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

-- Compute target stem (without extension or collision suffix) for one media asset.
-- Returns (base_stem?, skip_reason?, dt_part?, has_suffix?)
function M.compute_base_stem(asset, meta, cfg)
	if type(meta) ~= "table" then
		return nil, "no metadata", nil, false
	end

	local rename_cfg = (cfg and cfg.rename) or {}
	local date_fmt = rename_cfg.date_format or RENAME_DEFAULTS.date_format
	local suffix_sep = rename_cfg.suffix_sep or RENAME_DEFAULTS.suffix_sep

	if asset.kind == "video" then
		local ts = M.parse_timestamp(meta.CreationDate)
			or M.parse_timestamp(meta.DateTimeOriginal)
			or M.parse_timestamp(meta.MediaCreateDate)
			or M.parse_timestamp(meta.CreateDate)
		if not ts then
			return nil, "missing video creation timestamp", nil, false
		end
		local dt = M.format_timestamp(ts, date_fmt)
		return dt, nil, dt, false
	end

	local ts = M.parse_timestamp(meta.DateTimeOriginal) or M.parse_timestamp(meta.CreateDate)
	if not ts then
		return nil, "missing DateTimeOriginal", nil, false
	end

	local dt = M.format_timestamp(ts, date_fmt)
	local strat = M.brand_strategy(meta.Make, cfg)
	local suffix

	if strat == "shutter_count" then
		suffix = clean_token(meta.ShutterCount)
			or clean_token(meta.ImageCount)
			or clean_token(meta.SubSecTimeOriginal)
			or ts.frac
	elseif strat == "subsec" then
		suffix = clean_token(meta.SubSecTimeOriginal) or ts.frac
	end

	if suffix then
		return dt .. suffix_sep .. suffix, nil, dt, true
	end
	return dt, nil, dt, false
end

-- Stage 3a: Group same-shot RAW+JPG pairs by (dir, orig_stem, dt), preferring RAW's richer suffix.
local function build_groups(assets, norm_meta, cfg)
	local rename_cfg = cfg.rename or {}
	local pair_raw_jpg = rename_cfg.pair_raw_jpg ~= false
	local lowercase_ext = rename_cfg.lowercase_ext == true

	local sorted = {}
	for i, asset in ipairs(assets) do
		sorted[i] = asset
	end
	table.sort(sorted, function(a, b) return a.path < b.path end)

	local groups, group_by_key, skipped = {}, {}, {}
	for _, asset in ipairs(sorted) do
		local meta = norm_meta[util.norm_path(asset.path)]
		local base_stem, reason, dt, has_suffix = M.compute_base_stem(asset, meta, cfg)
		if not base_stem then
			skipped[#skipped + 1] = { path = asset.path, reason = reason or "skipped" }
		else
			local is_raw = asset.kind == "photo" and not exif.is_direct_image(asset.name, cfg)
			local priority = (is_raw and 2 or 0) + (has_suffix and 1 or 0)
			local entry = {
				asset = asset,
				target_ext = lowercase_ext and asset.ext:lower() or asset.ext,
			}
			local group_key = (pair_raw_jpg and asset.kind == "photo")
					and (util.norm_path(asset.dir) .. "\0" .. asset.stem:lower() .. "\0" .. (dt or base_stem):lower())
				or util.norm_path(asset.path)

			local group = group_by_key[group_key]
			if not group then
				group = { dir = asset.dir, base_stem = base_stem, best_priority = priority, entries = {} }
				group_by_key[group_key] = group
				groups[#groups + 1] = group
			elseif priority > group.best_priority then
				group.base_stem, group.best_priority = base_stem, priority
			end
			group.entries[#group.entries + 1] = entry
		end
	end
	return groups, skipped
end

local function mark_group_sources(group, map, val)
	for _, entry in ipairs(group.entries) do
		map[util.norm_path(entry.asset.path)] = val
		for _, item in ipairs(entry.asset.sidecars or {}) do
			map[util.norm_path(item.from)] = val
		end
	end
end

local function norm_set(t)
	local out = {}
	for k, v in pairs(t or {}) do
		if v then
			out[util.norm_path(k)] = true
		end
	end
	return out
end

-- Stage 3b: Partition already-correctly-named groups (idempotent) from groups needing rename.
local function partition_unchanged(groups)
	local pending, reserved, moving = {}, {}, {}
	local unchanged = 0

	for _, group in ipairs(groups) do
		local all_same = true
		for _, entry in ipairs(group.entries) do
			if util.join_path(group.dir, util.with_ext(group.base_stem, entry.target_ext)) ~= entry.asset.path then
				all_same = false
				break
			end
			for _, item in ipairs(entry.asset.sidecars or {}) do
				if item.target(group.base_stem, entry.target_ext) ~= item.from then
					all_same = false
					break
				end
			end
			if not all_same then
				break
			end
		end

		mark_group_sources(group, all_same and reserved or moving, true)
		if all_same then
			unchanged = unchanged + #group.entries
		else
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
		local norm_key = util.norm_path(cand_path)
		if state.reserved[norm_key] then
			return true
		end
		return state.existing[norm_key] and not self_sources[norm_key] and not state.moving[norm_key]
	end

	for counter = 0, MAX_COLLISIONS do
		local cand_stem = counter == 0 and group.base_stem or (group.base_stem .. sep .. tostring(counter))
		local ok, local_seen, primary_targets, sidecar_ops, local_sidecar_from = true, {}, {}, {}, {}

		for i, entry in ipairs(group.entries) do
			local new_name = util.with_ext(cand_stem, entry.target_ext)
			local new_path = util.join_path(group.dir, new_name)
			local norm_key = util.norm_path(new_path)
			if local_seen[norm_key] or is_blocked(new_path) then
				ok = false
				break
			end
			local_seen[norm_key] = true
			primary_targets[i] = { new_name = new_name, new_path = new_path }

			for _, item in ipairs(entry.asset.sidecars or {}) do
				local from_key = util.norm_path(item.from)
				if not state.seen_sidecars[from_key] and not local_sidecar_from[from_key] then
					local target_path = item.target(cand_stem, entry.target_ext)
					local target_key = util.norm_path(target_path)
					if local_seen[target_key] or is_blocked(target_path) then
						ok = false
						break
					end
					local_seen[target_key] = true
					local_sidecar_from[from_key] = true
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

-- Pure deterministic rename planner.
function M.plan(assets, meta_by_path, existing_set, cfg)
	local sep = (cfg.rename and cfg.rename.collision_sep) or RENAME_DEFAULTS.collision_sep

	local norm_meta = {}
	for k, v in pairs(meta_by_path or {}) do
		norm_meta[util.norm_path(k)] = v
	end
	local norm_existing = norm_set(existing_set)

	local groups, skipped = build_groups(assets, norm_meta, cfg)
	local pending, reserved, moving, unchanged = partition_unchanged(groups)

	local counts = { photos = 0, videos = 0, sidecars = 0, unchanged = unchanged, skipped = #skipped, conflicts = 0 }
	local state = { reserved = reserved, moving = moving, existing = norm_existing, seen_sidecars = {} }
	local raw_ops, conflicts = {}, {}

	for group_id, group in ipairs(pending) do
		local primary_targets, sidecar_ops = find_group_targets(group, group_id, state, sep)
		if not primary_targets then
			for _, entry in ipairs(group.entries) do
				counts.conflicts = counts.conflicts + 1
				conflicts[#conflicts + 1] = { path = entry.asset.path, reason = "unable to resolve collision" }
			end
			mark_group_sources(group, moving, nil)
		else
			for i, entry in ipairs(group.entries) do
				local target = primary_targets[i]
				reserved[util.norm_path(target.new_path)] = true
				if entry.asset.path ~= target.new_path then
					raw_ops[#raw_ops + 1] = {
						from = entry.asset.path,
						to = target.new_path,
						kind = entry.asset.kind,
						group_id = group_id,
						old_name = entry.asset.name,
						new_name = target.new_name,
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
				reserved[util.norm_path(sidecar_op.to)] = true
				if sidecar_op.from ~= sidecar_op.to then
					local _, old_name = util.split_dir_name(sidecar_op.from)
					local _, new_name = util.split_dir_name(sidecar_op.to)
					sidecar_op.old_name, sidecar_op.new_name = old_name, new_name
					raw_ops[#raw_ops + 1] = sidecar_op
					counts.sidecars = counts.sidecars + 1
				end
			end
		end
	end

	return {
		ops = M.resolve_execution_order(raw_ops, norm_existing),
		logical_ops = raw_ops,
		counts = counts,
		skipped = skipped,
		conflicts = conflicts,
	}
end

-- Order operations so chains (A->B, B->C) never overwrite and cycles (A->B, B->A) break via temp names.
function M.resolve_execution_order(raw_ops, existing_set)
	local pending = {}
	local occupied = norm_set(existing_set)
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
	while #pending > 0 do
		local progressed, i = false, 1
		while i <= #pending do
			local op = pending[i]
			local to_key = util.norm_path(op.to)
			if not occupied[to_key] or util.norm_path(op.from) == to_key then
				ordered[#ordered + 1] = op
				occupied[util.norm_path(op.from)] = nil
				occupied[to_key] = true
				table.remove(pending, i)
				progressed = true
			else
				i = i + 1
			end
		end

		if not progressed then
			local op = pending[1]
			local tmp_path
			repeat
				tmp_seq = tmp_seq + 1
				tmp_path = op.from .. ".photography_tmp_" .. tostring(tmp_seq)
			until not occupied[util.norm_path(tmp_path)]

			ordered[#ordered + 1] = { from = op.from, to = tmp_path, kind = op.kind, group_id = op.group_id, is_temp = true }
			occupied[util.norm_path(op.from)] = nil
			occupied[util.norm_path(tmp_path)] = true
			op.from = tmp_path
		end
	end

	return ordered
end

-- Execute ordered operations with TOCTOU overwrite check and full reverse rollback on any failure.
function M.commit_ops(ops, io_ops)
	local completed, logical_done = {}, 0

	for idx, op in ipairs(ops) do
		local same_target_ci = util.norm_path(op.from) == util.norm_path(op.to)
		local err_msg
		if not same_target_ci and io_ops.exists(op.to) then
			err_msg = "target already exists on disk (TOCTOU conflict)"
		else
			local ok, err = io_ops.rename(op.from, op.to)
			if not ok then
				err_msg = tostring(err or "rename failed")
			end
		end

		if err_msg then
			local rolled_back, rollback_failed = 0, 0
			for r = #completed, 1, -1 do
				local prev = completed[r]
				if io_ops.rename(prev.to, prev.from) then
					rolled_back = rolled_back + 1
				else
					rollback_failed = rollback_failed + 1
				end
			end
			return {
				ok = false,
				failed_index = idx,
				failed_op = op,
				err = err_msg,
				rolled_back = rolled_back,
				rollback_failed = rollback_failed,
			}
		end

		completed[#completed + 1] = op
		if not op.is_temp then
			logical_done = logical_done + 1
		end
	end

	return { ok = true, done = logical_done, rolled_back = 0, rollback_failed = 0 }
end

function M.format_summary(plan, cfg, dry_run)
	local c = plan.counts
	local lines = {
		dry_run and "[Dry Run] Rename Plan:" or "Rename Plan:",
		string.format("  Photos: %d  |  Videos: %d  |  Sidecars: %d", c.photos, c.videos, c.sidecars),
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
local function list_dir_entries(dir_path)
	local entries, err = fs.read_dir(Url(dir_path), {})
	if not entries then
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
-- Returns ({ assets, scan_paths, existing_set }?, err_string?)
local function collect_assets(scope, flags, cfg)
	local function dir_key(dir) return util.norm_path(dir):gsub("/+$", "") end

	local raw_dir_cache = {}
	local function read_dir_cached(dir)
		local key = dir_key(dir)
		local cached = raw_dir_cache[key]
		if cached ~= nil then
			if cached == false then
				return nil, nil
			end
			return cached.files, cached.names
		end
		local files, names_or_err = list_dir_entries(dir)
		if not files then
			raw_dir_cache[key] = false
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
			return nil, "Failed to read directory: " .. tostring(err)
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
			existing_set[util.norm_path(f.path)] = true
		end
	end

	local function index_dir(dir)
		local key = dir_key(dir)
		if not dir_cache[key] then
			dir_cache[key] = sidecar.build_dir_index(dir, sidecar_rules, read_dir_cached, record_existing)
		end
		return dir_cache[key]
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
			local idx = index_dir(dir)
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

	return { assets = assets, scan_paths = scan_paths, existing_set = existing_set }, nil
end

local function notify(content, level)
	ya.notify { title = "Photography Rename", content = content, level = level or "info", timeout = 6 }
end

-- Interactive entry point inside Yazi.
function M.run(args, cfg, get_scope)
	local flags = {
		dry_run = args and (args["dry-run"] or args.dry_run) == true,
		only_photos = args and args.photos == true,
		only_videos = args and args.videos == true,
	}

	local scope = get_scope()
	if not scope then
		return notify("Cannot determine current directory", "error")
	end

	local collected, err = collect_assets(scope, flags, cfg)
	if not collected then
		return notify(err, "error")
	end
	if #collected.assets == 0 then
		local extra = scope.skipped_nonlocal > 0
				and string.format(" (%d non-local item(s) ignored)", scope.skipped_nonlocal)
			or ""
		return notify("No matching local photo or video files found." .. extra, "warn")
	end

	local records, scan_err = exif.batch_read_rename_meta(collected.scan_paths, cfg)
	if not records then
		return notify(tostring(scan_err), "error")
	end

	local meta_by_path = {}
	for _, rec in ipairs(records) do
		if type(rec) == "table" and rec.SourceFile then
			meta_by_path[rec.SourceFile] = rec
		end
	end

	local plan = M.plan(collected.assets, meta_by_path, collected.existing_set, cfg)
	if #plan.ops == 0 then
		return notify(
			string.format(
				"Nothing to rename (unchanged: %d, skipped: %d, conflicts: %d).",
				plan.counts.unchanged,
				plan.counts.skipped,
				plan.counts.conflicts
			)
		)
	end

	local summary = M.format_summary(plan, cfg, flags.dry_run)
	if scope.skipped_nonlocal > 0 then
		summary = summary .. string.format("\n\nNote: %d non-local selected item(s) were ignored.", scope.skipped_nonlocal)
	end
	local dialog_h = math.min(26, math.max(12, 8 + math.min(#plan.logical_ops, cfg.rename.confirm_preview_limit)))

	local title = "Confirm Batch Rename"
	local body_text = summary
	if flags.dry_run then
		title = "Photography Rename (Dry Run)"
		body_text = summary .. "\n\n(Dry run: no files will be modified.)"
		dialog_h = dialog_h + 2
	end

	local confirmed = ya.confirm {
		pos = { "center", w = cfg.rename.confirm_width, h = dialog_h },
		title = title,
		body = ui.Text(body_text):wrap(ui.Wrap.YES),
	}
	if flags.dry_run then
		return
	end
	if not confirmed then
		return notify("Cancelled.")
	end

	local res = M.commit_ops(plan.ops, {
		exists = function(p) return fs.cha(Url(p)) ~= nil end,
		rename = function(a, b) return fs.rename(Url(a), Url(b)) end,
	})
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
		return notify(
			string.format(
				"Aborted: %s -> %s (%s). Rolled back %d step(s)%s.",
				res.failed_op.old_name or res.failed_op.from,
				res.failed_op.new_name or res.failed_op.to,
				res.err,
				res.rolled_back,
				res.rollback_failed > 0 and string.format(" (%d rollback failures!)", res.rollback_failed) or ""
			),
			"error"
		)
	end

	if #scope.selected > 0 then
		ya.emit("escape", { visual = true, select = true })
	end

	notify(
		string.format(
			"Renamed %d files (%d photos, %d videos, %d sidecars).",
			res.done,
			plan.counts.photos,
			plan.counts.videos,
			plan.counts.sidecars
		)
	)
end

return M
