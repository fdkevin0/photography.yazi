-- RAW-aware focus-check zoom generator (pure geometry + ImageMagick render to persistent cache slot).
-- UI rendering and EXIF overlay stay unified inside preview.lua to avoid duplication and circular deps.
local util = require(".util")
local config = require(".config")
local cache = require(".cache")

local M = {}

function M.scale_for(level, step) return math.max(0.1, 1.0 + level * (step or config.DEFAULTS.zoom.step)) end

-- Return post-`-auto-orient` pixel dimensions for an image with EXIF orientation `ori` (1..8).
-- `ya.image_info` returns pre-orientation dimensions, while `magick -auto-orient` rotates before `-crop`.
function M.oriented_dimensions(w, h, ori)
	local o = tonumber(ori) or 1
	if o >= 5 and o <= 8 then
		return h, w
	end
	return w, h
end

-- Compute ImageMagick center-crop / resize geometry for a given zoom level (post-orientation dimensions).
function M.compute_geometry(img_w, img_h, canvas_w, canvas_h, level, step)
	local scale = M.scale_for(level, step)
	if level == 0 then
		return { mode = "reset", scale = 1.0 }
	end
	if level > 0 then
		return {
			mode = "crop",
			scale = scale,
			crop_w = math.max(1, math.floor(img_w / scale)),
			crop_h = math.max(1, math.floor(img_h / scale)),
			out_w = canvas_w,
			out_h = canvas_h,
		}
	end
	return {
		mode = "shrink",
		scale = scale,
		out_w = math.max(1, math.floor(math.min(img_w, canvas_w) * scale)),
		out_h = math.max(1, math.floor(math.min(img_h, canvas_h) * scale)),
	}
end

local function canvas_pixels(area)
	local cw, ch = rt.term.cell_size()
	if not cw then
		return rt.preview.max_width, rt.preview.max_height
	end
	return math.min(rt.preview.max_width, math.floor(area.w * cw)),
		math.min(rt.preview.max_height, math.floor(area.h * ch))
end

local function push(t, ...)
	for i = 1, select("#", ...) do
		t[#t + 1] = select(i, ...)
	end
end

-- Build ImageMagick resource limit flags aligned with Yazi's built-in magick previewer.
local function append_magick_limits(args)
	push(args, "-limit", "thread", "1")
	if rt.tasks.image_alloc > 0 then
		push(args, "-limit", "memory", tostring(rt.tasks.image_alloc), "-limit", "disk", "1MiB")
	end
	if rt.tasks.image_bound[1] > 0 then
		push(args, "-limit", "width", tostring(rt.tasks.image_bound[1]))
	end
	if rt.tasks.image_bound[2] > 0 then
		push(args, "-limit", "height", tostring(rt.tasks.image_bound[2]))
	end
end

-- Generate zoomed image atomically into persistent `<cache_url>.zoom.webp` slot.
-- Returns (zoom_slot_url?, err_msg?)
function M.prepare(file, cache_url, img_rect, level, cfg)
	local src_path, err = cache.ensure_full_jpeg(file, cache_url, cfg)
	if not src_path then
		return nil, err or "Cannot extract preview image for zoom"
	end

	local info, info_err = ya.image_info(Url(src_path))
	if not info then
		return nil, "Failed to inspect image: " .. tostring(info_err)
	end

	-- Match post-`-auto-orient` dimensions before calculating center-crop box.
	local img_w, img_h = M.oriented_dimensions(info.w, info.h, info.ori)
	local cw, ch = canvas_pixels(img_rect)
	local geom = M.compute_geometry(img_w, img_h, cw, ch, level, cfg.zoom.step)

	-- Persist atomically via cache.write_zoom so async drivers (Ueberzug++) never race deletion.
	return cache.write_zoom(cache_url, function(tmp)
		local args = {}
		append_magick_limits(args)
		push(args, "-define", "filename:literal=true", src_path, "-auto-orient", "-strip")
		if geom.mode == "crop" then
			push(
				args,
				"-gravity",
				"center",
				"-crop",
				string.format("%dx%d+0+0", geom.crop_w, geom.crop_h),
				"+repage",
				"-resize",
				string.format("%dx%d", geom.out_w, geom.out_h)
			)
		else
			push(args, "-sample", string.format("%dx%d", geom.out_w, geom.out_h))
		end
		push(args, "-quality", tostring(rt.preview.image_quality), "WEBP:" .. tostring(tmp))
		local output, run_err = util.run_cmd(cfg.magick, args)
		return output ~= nil, run_err
	end)
end

return M
