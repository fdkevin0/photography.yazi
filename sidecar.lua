-- Declarative sidecar discovery and linked target-path mapping for photography assets.
-- Driven by `cfg.rename.sidecar_defs` (built-in: NKSC_PARAM/*.nksc, *.xmp, *.dop; user-extensible).
local util = require(".util")

local M = {}

-- Build a lowercase filename index; mark case-colliding duplicates in the same directory as `false`.
function M.index_names(names)
	local by_ci = {}
	for _, n in ipairs(names or {}) do
		local lower = n:lower()
		local prev = by_ci[lower]
		if prev == nil then
			by_ci[lower] = n
		elseif prev ~= n then
			by_ci[lower] = false
		end
	end
	return by_ci
end

-- Resolve active declarative sidecar rules from config.
-- Returns ordered array of { name = string, subdir = string?, ext = string, mode = "full"|"stem"|"both" }.
function M.active_rules(cfg)
	local rename_cfg = (cfg and cfg.rename) or {}
	local defs = rename_cfg.sidecar_defs or {}
	local rules, seen = {}, {}
	for _, key in ipairs(rename_cfg.sidecars or {}) do
		local lower_key = type(key) == "string" and key:lower() or nil
		local def = lower_key and (defs[key] or defs[lower_key])
		if def and def.ext and not seen[lower_key] then
			seen[lower_key] = true
			rules[#rules + 1] = {
				name = lower_key,
				subdir = (type(def.subdir) == "string" and def.subdir ~= "") and def.subdir or nil,
				ext = def.ext:lower(),
				mode = def.mode or "full",
			}
		end
	end
	return rules
end

-- Match sidecar `<base>.<ext>` inside `index`; refuse case-colliding sidecars in the same directory.
local function match_sidecar(found, kind, primary_dir, subdir, index, key, use_full_primary)
	if type(index) ~= "table" then
		return nil
	end
	local actual = index[key]
	if actual == nil then
		return nil
	end

	local from_dir = subdir and util.join_path(primary_dir, subdir) or primary_dir
	local mode = use_full_primary and "full" or "stem"
	if actual == false then
		found[#found + 1] = {
			kind = kind,
			mode = mode,
			from = util.join_path(from_dir, key),
			ambiguous = true,
			reason = "case-colliding sidecars in directory: " .. key,
		}
		return false
	end

	local _, sc_ext = util.split_ext(actual)
	found[#found + 1] = {
		kind = kind,
		mode = mode,
		from = util.join_path(from_dir, actual),
		target = function(new_stem, new_ext, new_primary_dir)
			local base_dir = new_primary_dir or primary_dir
			local dest_dir = subdir and util.join_path(base_dir, subdir) or base_dir
			local target_base = use_full_primary and util.with_ext(new_stem, new_ext) or new_stem
			return util.join_path(dest_dir, target_base .. "." .. sc_ext)
		end,
	}
	return actual
end

-- Discover all sidecars belonging to `filename` in `dir` according to declarative `rules`.
-- Parameters:
--   dir:            primary file directory
--   filename:       primary filename (e.g. "DSC_0001.NEF")
--   rules:          array returned by M.active_rules(cfg)
--   dir_index:      index returned by M.index_names for `dir`
--   subdir_indices: map of subdir_name -> index returned by M.index_names (or false when absent)
function M.discover(dir, filename, rules, dir_index, subdir_indices)
	local found = {}
	local stem = util.split_ext(filename)
	local lower_file = filename:lower()
	local lower_stem = stem:lower()

	for _, rule in ipairs(rules or {}) do
		local index
		if rule.subdir then
			index = subdir_indices and subdir_indices[rule.subdir] or nil
		else
			index = dir_index
		end
		local suffix = "." .. rule.ext

		local full_hit
		if rule.mode ~= "stem" then
			full_hit = match_sidecar(found, rule.name, dir, rule.subdir, index, lower_file .. suffix, true)
		end
		if rule.mode ~= "full" then
			local stem_key = lower_stem .. suffix
			local same_as_full = full_hit ~= nil and stem_key == (lower_file .. suffix)
			if not same_as_full then
				match_sidecar(found, rule.name, dir, rule.subdir, index, stem_key, false)
			end
		end
	end

	return found
end

-- Build a directory + configured sidecar-subdirectory index without leaking `rule.subdir` internals to callers.
-- Returns `(index_table, nil)` or `(nil, err)` when a sidecar subdirectory exists but cannot be read.
function M.build_dir_index(dir, rules, read_dir_fn, on_files)
	local files, names_or_err = read_dir_fn(dir)
	if not files and names_or_err ~= nil then
		return nil, names_or_err
	end
	if on_files and files then
		on_files(files)
	end
	local subdir_indices = {}
	for _, rule in ipairs(rules or {}) do
		if rule.subdir and subdir_indices[rule.subdir] == nil then
			local sub_path = util.join_path(dir, rule.subdir)
			local sub_files, sub_names_or_err = read_dir_fn(sub_path)
			if sub_files then
				subdir_indices[rule.subdir] = M.index_names(sub_names_or_err)
				if on_files then
					on_files(sub_files)
				end
			elseif sub_names_or_err ~= nil then
				return nil, string.format("Failed to read sidecar directory %s: %s", sub_path, tostring(sub_names_or_err))
			else
				subdir_indices[rule.subdir] = false
			end
		end
	end
	return { dir_idx = M.index_names(files and names_or_err or {}), subdir_indices = subdir_indices }, nil
end

return M
