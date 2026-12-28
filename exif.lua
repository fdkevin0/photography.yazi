-- ExifTool integration: single-pass probing, chunked batch scan, preview extraction,
-- and safe orientation handling (preventing double-rotation).
local util = require(".util")
local config = require(".config")

local M = {}

M.PREVIEW_META_TAGS = {
	"Make",
	"Model",
	"LensModel",
	"LensID",
	"Lens",
	"ExposureTime",
	"FNumber",
	"ISO",
	"FocalLength",
	"FocalLengthIn35mmFormat",
	"ExposureCompensation",
	"ExposureProgram",
	"MeteringMode",
	"WhiteBalance",
	"ColorSpace",
	"ShutterCount",
	"DateTimeOriginal",
	"CreateDate",
	"GPSLatitude",
	"GPSLongitude",
	"Orientation",
	"ExifImageWidth",
	"ExifImageHeight",
	"ImageWidth",
	"ImageHeight",
}

M.RENAME_META_TAGS = {
	"Make",
	"Model",
	"DateTimeOriginal",
	"SubSecTimeOriginal",
	"ShutterCount",
	"ImageCount",
	"CreationDate",
	"MediaCreateDate",
	"CreateDate",
}

function M.is_direct_image(path_or_url, cfg)
	local ext = util.file_ext(path_or_url)
	local direct = cfg and cfg.direct_image_exts
	return direct ~= nil and direct[ext] == true
end

function M.preview_order(path_or_url, cfg)
	local ext = util.file_ext(path_or_url)
	return cfg.preview_order_by_ext[ext] or cfg.preview_order_default
end

function M.build_probe_args(path_or_url, cfg)
	local gps_fmt = (cfg.preview and cfg.preview.gps_format) or config.DEFAULTS.preview.gps_format
	local args = { "-j", "-c", gps_fmt, "-Orientation#" }
	for _, tag in ipairs(M.PREVIEW_META_TAGS) do
		if tag ~= "Orientation" then
			args[#args + 1] = "-" .. tag
		end
	end
	if not M.is_direct_image(path_or_url, cfg) then
		for _, tag in ipairs(M.preview_order(path_or_url, cfg)) do
			args[#args + 1] = "-" .. tag
		end
	end
	return args
end

-- Pick the highest-priority embedded preview tag reported present by ExifTool JSON output.
function M.pick_preview_tag(raw_meta, path_or_url, cfg)
	if type(raw_meta) ~= "table" then
		return nil
	end
	for _, tag in ipairs(M.preview_order(path_or_url, cfg)) do
		local v = raw_meta[tag]
		if v ~= nil and v ~= "" then
			local bytes = type(v) == "string" and tonumber(v:match("(%d+)%s+bytes"))
			if bytes == nil or bytes > 0 then
				return tag
			end
		end
	end
	return nil
end

function M.normalize_meta(raw_meta, path_or_url, cfg)
	if type(raw_meta) ~= "table" then
		return nil
	end

	local meta = {}
	for _, tag in ipairs(M.PREVIEW_META_TAGS) do
		local v = raw_meta[tag]
		if v ~= nil and v ~= "" then
			meta[tag] = v
		end
	end

	if not meta.LensModel then
		meta.LensModel = meta.LensID or meta.Lens
	end
	if meta.Orientation ~= nil then
		meta.Orientation = tonumber(meta.Orientation)
	end
	-- Record explicit `false` when probed RAW has no embedded preview tag so extraction short-circuits.
	if path_or_url and cfg and not M.is_direct_image(path_or_url, cfg) then
		meta._preview_tag = M.pick_preview_tag(raw_meta, path_or_url, cfg) or false
	end

	return meta
end

-- Determine whether an extracted embedded JPEG actually needs its Orientation tag written.
function M.needs_orientation_fix(raw_orient, img_info, jpeg_orient)
	local orient = tonumber(raw_orient) or 1
	if orient < 2 or orient > 8 then
		return false
	end

	local embedded_orient = tonumber(jpeg_orient)
	if embedded_orient and embedded_orient >= 2 and embedded_orient <= 8 then
		return false
	end

	-- Orientations 5..8 rotate 90°/270°; if extracted pixels are already portrait, skip rewriting.
	if img_info and img_info.w and img_info.h and orient >= 5 and orient <= 8 and img_info.h > img_info.w then
		return false
	end

	return true
end

local function run_exif_json(cfg, args, allow_nonzero)
	local output, err = util.run_cmd(cfg.exiftool, args, allow_nonzero)
	if not output then
		return nil, err
	end
	if output.stdout == "" then
		return nil, string.format("`%s` returned empty output", cfg.exiftool)
	end
	local parsed, decode_err = ya.json_decode(output.stdout)
	if type(parsed) ~= "table" then
		return nil, string.format("Failed to parse ExifTool JSON: %s", tostring(decode_err))
	end
	return parsed, nil
end

-- Single-pass metadata + preview-tag probe. Returns (normalized_meta?, err_string?).
function M.probe(path, cfg)
	local args = M.build_probe_args(path, cfg)
	args[#args + 1] = "--"
	args[#args + 1] = path

	local parsed, err = run_exif_json(cfg, args, false)
	if not parsed then
		return nil, err
	end
	if type(parsed[1]) ~= "table" then
		return nil, "Failed to parse ExifTool JSON: missing record"
	end
	return M.normalize_meta(parsed[1], path, cfg), nil
end

-- Extract embedded JPEG preview, trying `preferred_tag` first and falling back through `preview_order`.
-- If preferred_tag == false, probe already proved no embedded preview exists; short-circuit immediately.
function M.extract_preview(path, cfg, preferred_tag)
	if preferred_tag == false then
		return nil, "No embedded JPEG preview found"
	end
	local tags, seen = {}, {}
	if type(preferred_tag) == "string" and preferred_tag ~= "" then
		tags[1] = preferred_tag
		seen[preferred_tag] = true
	end
	for _, tag in ipairs(M.preview_order(path, cfg)) do
		if not seen[tag] then
			seen[tag] = true
			tags[#tags + 1] = tag
		end
	end
	for _, tag in ipairs(tags) do
		local output, err, spawn_failed = util.run_cmd(cfg.exiftool, { "-b", "-" .. tag, "--", path })
		if output and output.stdout ~= "" then
			return output.stdout, nil
		end
		if spawn_failed then
			return nil, err
		end
	end
	return nil, "No embedded JPEG preview found"
end

function M.write_orientation(path, orient, cfg)
	orient = tonumber(orient) or 1
	if orient < 2 or orient > 8 then
		return true, nil
	end
	local output, err =
		util.run_cmd(cfg.exiftool, { "-overwrite_original", "-Orientation#=" .. tostring(orient), "--", path })
	return output ~= nil, err
end

function M.build_batch_rename_args(paths)
	local args = { "-j", "-q", "-q", "-api", "QuickTimeUTC", "-charset", "filename=UTF8" }
	for _, tag in ipairs(M.RENAME_META_TAGS) do
		args[#args + 1] = (tag == "ShutterCount" or tag == "ImageCount") and ("-" .. tag .. "#") or ("-" .. tag)
	end
	args[#args + 1] = "--"
	for _, p in ipairs(paths) do
		args[#args + 1] = p
	end
	return args
end

-- Chunked batch metadata scan for smart rename.
function M.batch_read_rename_meta(paths, cfg)
	if #paths == 0 then
		return {}, nil
	end

	local chunk_size = (cfg and cfg.rename and cfg.rename.batch_chunk_size) or config.DEFAULTS.rename.batch_chunk_size
	local all_records = {}

	for start_idx = 1, #paths, chunk_size do
		local chunk = {}
		local end_idx = math.min(#paths, start_idx + chunk_size - 1)
		for i = start_idx, end_idx do
			chunk[#chunk + 1] = paths[i]
		end

		local parsed, err = run_exif_json(cfg, M.build_batch_rename_args(chunk), true)
		if not parsed then
			return nil, err
		end
		for _, rec in ipairs(parsed) do
			all_records[#all_records + 1] = rec
		end
	end

	return all_records, nil
end

return M
