-- Declarative sidecar discovery and linked target-path mapping for photography assets.
-- Driven by `cfg.rename.sidecar_defs` (built-in: NKSC_PARAM/*.nksc, *.xmp, *.dop; user-extensible).
local util = require(".util")

local M = {}

-- Build a deterministic filename index preserving exact spelling AND sorted case-folded candidate lists.
function M.index_names(names)
	local exact, by_ci = {}, {}
	for _, n in ipairs(names or {}) do
		if not exact[n] then
			exact[n] = true
			local lower = n:lower()
			local list = by_ci[lower]
			if not list then
				by_ci[lower] = { n }
			else
				list[#list + 1] = n
			end
		end
	end
	for _, list in pairs(by_ci) do
		if #list > 1 then
			table.sort(list)
		end
	end
	return { exact = exact, by_ci = by_ci }
end

-- Resolve active declarative sidecar rules from config.
-- Returns ordered array of { name = string, subdir = string?, ext = string, mode = "full"|"stem"|"both" }.
function M.active_rules(cfg)
	local rename_cfg = (cfg and cfg.rename) or {}
	local defs = rename_cfg.sidecar_defs or {}
	local rules = {}
	local seen = {}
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

local function dir_has_exact_stem(dir_index, cand_stem, ignore_name)
	if type(dir_index) ~= "table" or type(dir_index.exact) ~= "table" then
		return false
	end
	for name in pairs(dir_index.exact) do
		if name ~= ignore_name and util.split_ext(name) == cand_stem then
			return true
		end
	end
	return false
end

local function dir_has_folded_primary_sibling(dir_index, filename, stem, use_full_primary, ignore_name)
	if type(dir_index) ~= "table" then
		return false
	end
	if use_full_primary then
		local list = dir_index.by_ci and dir_index.by_ci[filename:lower()]
		return list ~= nil and #list > 1
	end
	local lower_stem = stem:lower()
	local distinct_stems = {}
	for name in pairs(dir_index.exact or {}) do
		if name ~= ignore_name then
			local s = util.split_ext(name)
			if s:lower() == lower_stem then
				distinct_stems[s] = true
			end
		end
	end
	local count = 0
	for _ in pairs(distinct_stems) do
		count = count + 1
	end
	return count > 1
end

local function resolve_candidate(candidates, base, dir_index, filename, use_full_primary, subdir)
	local exact_matches = {}
	for _, cand in ipairs(candidates) do
		if util.split_ext(cand) == base then
			exact_matches[#exact_matches + 1] = cand
		end
	end
	if #exact_matches == 1 then
		return exact_matches[1], nil
	end
	if #exact_matches > 1 then
		return exact_matches[1], "ambiguous sidecars: " .. table.concat(exact_matches, ", ")
	end
	if #candidates > 1 then
		return candidates[1], "ambiguous sidecars: " .. table.concat(candidates, ", ")
	end
	local cand = candidates[1]
	local cand_base = util.split_ext(cand)
	local ignore_name = subdir == nil and cand or nil
	-- Never steal a folded sidecar whose exact base belongs to another primary in the directory.
	if use_full_primary and dir_index and dir_index.exact and dir_index.exact[cand_base] then
		return nil, nil
	end
	if not use_full_primary and dir_has_exact_stem(dir_index, cand_base, ignore_name) then
		return nil, nil
	end
	if dir_has_folded_primary_sibling(dir_index, filename, base, use_full_primary, ignore_name) then
		return cand, "ambiguous folded sidecar: " .. cand
	end
	return cand, nil
end

-- Match sidecar `<base>.<ext>` inside `index`: exact base casing first, folded fallback only when unique on both sides.
local function match_sidecar(found, kind, primary_dir, subdir, dir_index, index, filename, base, key, use_full_primary)
	if type(index) ~= "table" or type(index.by_ci) ~= "table" then
		return nil
	end
	local candidates = index.by_ci[key]
	if not candidates or #candidates == 0 then
		return nil
	end

	local actual, ambig_reason = resolve_candidate(candidates, base, dir_index, filename, use_full_primary, subdir)
	if not actual then
		return nil
	end

	local from_dir = subdir and util.join_path(primary_dir, subdir) or primary_dir
	local mode = use_full_primary and "full" or "stem"
	if ambig_reason then
		found[#found + 1] = {
			kind = kind,
			mode = mode,
			from = util.join_path(from_dir, actual),
			ambiguous = true,
			reason = ambig_reason,
		}
		return actual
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
			full_hit = match_sidecar(
				found,
				rule.name,
				dir,
				rule.subdir,
				dir_index,
				index,
				filename,
				filename,
				lower_file .. suffix,
				true
			)
		end
		if rule.mode ~= "full" then
			local stem_key = lower_stem .. suffix
			local same_as_full = full_hit and (lower_stem .. suffix) == (lower_file .. suffix)
			if not same_as_full then
				match_sidecar(found, rule.name, dir, rule.subdir, dir_index, index, filename, stem, stem_key, false)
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
