-- Concurrency-safe cache management for preview images, full-res zoom JPEGs, and versioned EXIF metadata.
local util = require(".util")
local exif = require(".exif")

local M = {}

local SCHEMA_VERSION = 2

local function meta_url(cache_url) return Url(tostring(cache_url) .. ".meta") end

local function full_jpeg_url(cache_url) return Url(tostring(cache_url) .. ".full.jpg") end

local function zoom_url(cache_url) return Url(tostring(cache_url) .. ".zoom.webp") end

-- Always compute cache key with skip = 0 so preview, preload, spotter scrolling, and zoom share one entry.
function M.file_cache_for(file) return file and ya.file_cache { file = file, skip = 0 } or nil end

local function read_meta(cache_url)
	-- Yazi 26.9.1 exposes fs.write but not fs.read; read the small cached JSON via io.open.
	local f = io.open(tostring(meta_url(cache_url)), "r")
	if not f then
		return nil
	end
	local raw = f:read("*a")
	f:close()
	if not raw or raw == "" then
		return nil
	end

	local decoded = ya.json_decode(raw)
	if type(decoded) ~= "table" or decoded.v ~= SCHEMA_VERSION or type(decoded.exif) ~= "table" then
		return nil
	end
	return decoded.exif
end

local function commit_temp(tmp, target)
	local ok, err = fs.rename(tmp, target)
	if not ok then
		fs.remove("file", tmp)
		return false, err
	end
	return true, nil
end

-- Atomically produce and commit `target` via a unique sibling temp file, cleaning up on any failure.
local function atomic_replace(target, tmp_hint, producer)
	local tmp, err = fs.unique("file", Url(tmp_hint))
	if not tmp then
		return false, "Failed to allocate temp file: " .. tostring(err)
	end
	local ok, prod_err = producer(tmp)
	if not ok then
		fs.remove("file", tmp)
		return false, prod_err
	end
	return commit_temp(tmp, target)
end

-- Atomically write versioned metadata JSON using a unique temp file + fs.rename.
local function write_meta(cache_url, meta)
	local payload, err = ya.json_encode({ v = SCHEMA_VERSION, exif = meta or {} })
	if not payload then
		ya.err("photography: json_encode failed: " .. tostring(err))
		return false, err
	end
	local target = meta_url(cache_url)
	local ok, write_err = atomic_replace(
		target,
		tostring(target) .. ".tmp",
		function(tmp) return fs.write(tmp, payload .. "\n") end
	)
	if not ok then
		ya.err("photography: write meta failed: " .. tostring(write_err))
	end
	return ok, write_err
end

-- Read cached EXIF metadata or probe via ExifTool and persist atomically to `.meta`.
function M.ensure_meta(file, cache_url, cfg)
	local meta = cache_url and read_meta(cache_url) or nil
	if meta then
		return meta, nil
	end
	local path = file and util.local_path(file.url)
	if not path then
		return nil, "Unsupported non-local file URL"
	end
	local probed, err = exif.probe(path, cfg)
	if probed and cache_url then
		write_meta(cache_url, probed)
	end
	return probed, err
end

-- Extract embedded RAW JPEG to a unique temp file and apply orientation fix only when needed.
-- Uses Yazi's native Rust `ya.image_info(tmp).ori` with zero extra ExifTool invocations.
local function extract_raw_to_temp(path, cache_url, cfg, meta)
	local preferred_tag = meta and meta._preview_tag
	local jpeg, err = exif.extract_preview(path, cfg, preferred_tag)
	if not jpeg then
		return nil, err
	end

	local tmp, uniq_err = fs.unique("file", Url(tostring(cache_url) .. ".raw.jpg"))
	if not tmp then
		return nil, "Failed to allocate temp preview file: " .. tostring(uniq_err)
	end

	local ok, write_err = fs.write(tmp, jpeg)
	if not ok then
		fs.remove("file", tmp)
		return nil, "Failed to write temp preview file: " .. tostring(write_err)
	end

	-- Fix orientation only if needed; degrade gracefully on failure instead of aborting preview.
	local orient = meta and tonumber(meta.Orientation) or 1
	if orient >= 2 and orient <= 8 then
		local info = ya.image_info(tmp)
		if exif.needs_orientation_fix(orient, info, info and info.ori) then
			local fix_ok, fix_err = exif.write_orientation(tostring(tmp), orient, cfg)
			if not fix_ok then
				ya.err("photography: orientation fix skipped: " .. tostring(fix_err))
			end
		end
	end

	return tmp, nil
end

-- Ensure preview image cache and (best-effort) EXIF metadata cache exist.
-- Decouples image availability from EXIF availability so missing/broken EXIF never blocks viewing.
-- Returns (ok: boolean, err: Error?, meta: table?)
function M.ensure_preview(job, cache_url, cfg)
	local path = util.local_path(job.file.url)
	if not path then
		return false, Err("Unsupported non-local file URL")
	end

	local need_image = not fs.cha(cache_url)
	local cached_meta = read_meta(cache_url)
	if not need_image and cached_meta ~= nil then
		return true, nil, cached_meta
	end

	local is_direct = exif.is_direct_image(path, cfg)
	local meta, probe_err = cached_meta, nil
	if meta == nil then
		meta, probe_err = M.ensure_meta(job.file, cache_url, cfg)
		if not meta and is_direct and probe_err then
			ya.err("photography: EXIF read degraded for " .. path .. ": " .. probe_err)
		end
	end

	if not need_image then
		return true, nil, meta
	end

	if is_direct then
		local ok, err = ya.image_precache(Url(path), cache_url)
		if not ok then
			return false, Err("Failed to precache image: %s", tostring(err))
		end
		return true, nil, meta
	end

	local tmp, err = extract_raw_to_temp(path, cache_url, cfg, meta)
	if not tmp then
		return false, Err("photography: %s", err or probe_err or "No embedded preview available")
	end

	local ok, precache_err = ya.image_precache(tmp, cache_url)
	fs.remove("file", tmp)
	if not ok then
		return false, Err("Failed to precache RAW preview: %s", tostring(precache_err))
	end

	return true, nil, meta
end

-- Ensure a full-resolution JPEG exists for RAW zoom inspection (reused across zoom +/- steps).
-- Reuses cached metadata (_preview_tag + Orientation) to avoid re-probing ExifTool.
function M.ensure_full_jpeg(file, cache_url, cfg)
	local path = util.local_path(file.url)
	if not path then
		return nil, "Zoom is only supported for local files"
	end

	if exif.is_direct_image(path, cfg) then
		return path, nil
	end

	local full = full_jpeg_url(cache_url)
	if fs.cha(full) then
		return tostring(full), nil
	end

	local meta = M.ensure_meta(file, cache_url, cfg)
	local tmp, err = extract_raw_to_temp(path, cache_url, cfg, meta)
	if not tmp then
		return nil, err or "No embedded JPEG preview found"
	end

	local ok, commit_err = commit_temp(tmp, full)
	if not ok then
		return nil, "Failed to persist full-res preview: " .. tostring(commit_err)
	end

	return tostring(full), nil
end

-- Atomically write a zoomed preview image into the persistent `<cache_url>.zoom.webp` slot.
function M.write_zoom(cache_url, producer)
	local zoom_slot = zoom_url(cache_url)
	local ok, err = atomic_replace(zoom_slot, tostring(cache_url) .. ".zoom.tmp.webp", producer)
	return ok and zoom_slot or nil, err
end

return M
