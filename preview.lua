-- Previewer, Preloader, and Spotter logic with EXIF/NKSC formatting, responsive layout, and unified zoom rendering.
local config = require(".config")
local cache = require(".cache")
local exif = require(".exif")
local zoom = require(".zoom")
local util = require(".util")
local nksc = require(".nksc")

local M = {}

local function format_size(m)
	local w = tonumber(m.ExifImageWidth) or tonumber(m.ImageWidth)
	local h = tonumber(m.ExifImageHeight) or tonumber(m.ImageHeight)
	if not (w and h) then
		return nil
	end
	local orient = tonumber(m.Orientation) or 1
	if orient >= 5 and orient <= 8 and w > h then
		w, h = h, w
	end
	return string.format("%dx%d", math.floor(w), math.floor(h))
end

local function format_gps(m)
	if m.GPSLatitude ~= nil and m.GPSLongitude ~= nil then
		return tostring(m.GPSLatitude) .. ", " .. tostring(m.GPSLongitude)
	end
	return nil
end

local function format_focal(m)
	local f = m.FocalLength
	if f == nil or f == "" then
		return nil
	end
	local s = tostring(f)
	if m.FocalLengthIn35mmFormat ~= nil and tostring(m.FocalLengthIn35mmFormat) ~= "" then
		local eq_s = tostring(m.FocalLengthIn35mmFormat)
		local n1 = tonumber(s:match("[%d%.]+"))
		local n2 = tonumber(eq_s:match("[%d%.]+"))
		local same = (n1 and n2 and math.abs(n1 - n2) < 0.5) or (eq_s == s)
		if not same then
			return string.format("%s (%s eq)", s, eq_s)
		end
	end
	return s
end

-- Declarative field registry: maps Sendable config keys to display labels and tag/formatter specs.
M.FIELD_SPECS = {
	rating = {
		label = "Rating",
		omit_empty = true,
		get = function(m) return nksc.format_rating(m.NKSC_Rating) end,
	},
	label = {
		label = "Label",
		omit_empty = true,
		get = function(m, cfg) return nksc.format_label(m.NKSC_Label, cfg, m.NKSC_LabelName) end,
	},
	make = { label = "Make", tag = "Make" },
	model = { label = "Model", tag = "Model" },
	lens = { label = "Lens", get = function(m) return m.LensModel or m.LensID or m.Lens end },
	shutter = { label = "Shutter", tag = "ExposureTime", suffix = "s" },
	aperture = { label = "Aperture", tag = "FNumber", prefix = "f/" },
	iso = { label = "ISO", tag = "ISO" },
	focal = { label = "Focal", get = format_focal },
	size = { label = "Size", get = format_size },
	date = { label = "Date", get = function(m) return m.DateTimeOriginal or m.CreateDate end },
	gps = { label = "GPS", get = format_gps },
	shutter_count = { label = "Count", tag = "ShutterCount" },
	ev = { label = "EV", tag = "ExposureCompensation", suffix = " EV" },
	wb = { label = "WB", tag = "WhiteBalance" },
	metering = { label = "Metering", tag = "MeteringMode" },
	program = { label = "Program", tag = "ExposureProgram" },
	color_space = { label = "Color", tag = "ColorSpace" },
}

function M.format_field(meta, key, placeholder, cfg)
	placeholder = placeholder or config.DEFAULTS.preview.placeholder
	local spec = M.FIELD_SPECS[key]
	if not spec then
		return tostring(key), placeholder
	end

	local value
	if meta then
		if spec.tag then
			value = meta[spec.tag]
		elseif spec.get then
			value = spec.get(meta, cfg)
		end
	end

	if value == nil or tostring(value) == "" then
		return spec.label, placeholder
	end

	local text = tostring(value)
	if spec.prefix then
		text = spec.prefix .. text
	end
	if spec.suffix then
		local unit = spec.suffix:match("^%s*(.-)%s*$")
		if text:sub(-#unit) ~= unit then
			text = text .. spec.suffix
		end
	end
	return spec.label, text
end

local function build_rows(meta, fields, zoom_scale, placeholder, cfg, skip_all_empty)
	local rows = {}
	for _, key in ipairs(fields or {}) do
		local spec = M.FIELD_SPECS[key]
		local label, val = M.format_field(meta, key, placeholder, cfg)
		local omit = val == placeholder and (skip_all_empty or (spec and spec.omit_empty))
		if not omit then
			rows[#rows + 1] = { label = label, value = val }
		end
	end
	if zoom_scale and math.abs(zoom_scale - 1.0) > 0.01 then
		rows[#rows + 1] = { label = "Zoom", value = string.format("%.1fx", zoom_scale) }
	end
	return rows
end

function M.has_displayable_meta(meta)
	if type(meta) ~= "table" then
		return false
	end
	for k, v in pairs(meta) do
		if type(k) == "string" and k:sub(1, 1) ~= "_" and v ~= nil and v ~= "" then
			return true
		end
	end
	return false
end

local function attach_nksc(meta, file_url, cfg)
	local local_path = util.local_path(file_url)
	local mark = local_path and nksc.read(local_path, cfg) or nil
	if not mark then
		return meta
	end
	local has_rating = mark.rating ~= nil and mark.rating ~= 0
	local has_label = (mark.label ~= nil and mark.label > 0) or (mark.label_name ~= nil and mark.label_name ~= "")
	if not (has_rating or has_label) then
		return meta
	end
	local merged = {}
	for k, v in pairs(meta or {}) do
		merged[k] = v
	end
	if has_rating then
		merged.NKSC_Rating = mark.rating
	end
	if has_label then
		merged.NKSC_Label = mark.label
		merged.NKSC_LabelName = mark.label_name
	end
	return merged
end

local HUD_COMPACT_FIELDS = { "model", "focal", "aperture", "shutter", "iso" }

function M.format_hud_top(meta, view_state, filename, zoom_scale, placeholder, cfg)
	view_state = view_state or {}
	placeholder = placeholder or config.DEFAULTS.preview.placeholder
	local left = {}
	if view_state.total and view_state.total > 0 then
		left[#left + 1] = string.format("[%d/%d]", view_state.pos or 1, view_state.total)
	end
	if view_state.selected then
		left[#left + 1] = "●"
	end
	if filename and filename ~= "" then
		left[#left + 1] = filename
	end

	local parts = {}
	if #left > 0 then
		parts[#parts + 1] = table.concat(left, " ")
	end

	if type(meta) == "table" then
		local rating_text = nksc.format_rating(meta.NKSC_Rating)
		if rating_text then
			parts[#parts + 1] = rating_text
		end
		local label_text = nksc.format_label(meta.NKSC_Label, cfg, meta.NKSC_LabelName)
		if label_text then
			parts[#parts + 1] = label_text
		end
	end

	if M.has_displayable_meta(meta) then
		for _, key in ipairs(HUD_COMPACT_FIELDS) do
			local _, val = M.format_field(meta, key, placeholder, cfg)
			if val ~= placeholder then
				parts[#parts + 1] = key == "iso" and ("ISO " .. val) or val
			end
		end
	end

	if zoom_scale and math.abs(zoom_scale - 1.0) > 0.01 then
		parts[#parts + 1] = string.format("%.1fx", zoom_scale)
	end
	return table.concat(parts, "  ·  ")
end

function M.format_hud_hints(view_state)
	local layout_hint = (view_state and view_state.filmstrip) and "f Fullscreen" or "f Filmstrip"
	return "j/k Nav  1-5/0/x Rate  c Label  +/- Zoom  Space Select  i HUD  " .. layout_hint .. "  ? Help  q Exit"
end

local function vsplit(area, constraints)
	return ui.Layout():direction(ui.Layout.VERTICAL):constraints(constraints):split(area)
end

-- Split preview area for standard 3-pane mode or Lightbox HUD modes ("compact" | "full" | "clean").
local function split_layout(area, cfg, view_state, row_count)
	if not (view_state and view_state.lightbox) then
		if not cfg.preview.show_exif or row_count <= 0 or area.h < cfg.preview.min_image_height + row_count then
			return { img = area }
		end
		local rects = vsplit(area, { ui.Constraint.Min(0), ui.Constraint.Length(row_count) })
		return { img = rects[1], meta = rects[2] }
	end

	local hud_mode = view_state.hud_mode or cfg.lightbox.hud_mode
	if hud_mode == "clean" or area.h < cfg.preview.min_image_height + 2 then
		return { img = area }
	end

	if hud_mode == "full" and row_count > 0 and area.h >= cfg.preview.min_image_height + row_count + 2 then
		local rects = vsplit(area, {
			ui.Constraint.Length(1),
			ui.Constraint.Min(0),
			ui.Constraint.Length(row_count),
			ui.Constraint.Length(1),
		})
		return { top = rects[1], img = rects[2], meta = rects[3], bottom = rects[4] }
	end

	local rects = vsplit(area, { ui.Constraint.Length(1), ui.Constraint.Min(0), ui.Constraint.Length(1) })
	return { top = rects[1], img = rects[2], bottom = rects[3] }
end

local function meta_widget(rows, cfg, area)
	local label_w = cfg.preview.label_width
	local val_w = math.max(1, area.w - label_w)
	local fmt = "%-" .. tostring(label_w) .. "s"
	local lines = {}
	for i, r in ipairs(rows) do
		lines[i] = ui.Line {
			ui.Span(string.format(fmt, r.label)):dim(),
			ui.Span(ui.truncate(r.value, { max = val_w })),
		}
	end
	return ui.Text(lines)
end

local function render_view(job, img_url, layout, meta, rows, view_state, zoom_scale, cfg)
	local _, err = ya.image_show(img_url, layout.img)
	if err then
		return ya.preview_widget(job, err)
	end

	local widgets = {}
	if layout.top then
		local filename = job.file.name or tostring(job.file.url):match("[^/\\]+$") or ""
		local top_text = M.format_hud_top(meta, view_state, filename, zoom_scale, cfg.preview.placeholder, cfg)
		widgets[#widgets + 1] = ui.Line({ ui.Span(ui.truncate(top_text, { max = layout.top.w })) }):area(layout.top)
	end
	if layout.meta then
		widgets[#widgets + 1] = meta_widget(rows, cfg, layout.meta):area(layout.meta)
	end
	if layout.bottom then
		local hint_text = M.format_hud_hints(view_state)
		widgets[#widgets + 1] = ui.Line({ ui.Span(ui.truncate(hint_text, { max = layout.bottom.w })):dim() })
			:area(layout.bottom)
	end

	ya.preview_widget(job, widgets)
end

function M.peek(job, cfg, view_state)
	local placeholder = cfg.preview.placeholder
	local start = os.clock()
	local cache_url = cache.file_cache_for(job.file)
	local img_url, meta
	if cache_url then
		local ok, err
		ok, err, meta = cache.ensure_preview(job, cache_url, cfg)
		if not ok then
			return ya.preview_widget(job, err or Err("Failed to generate preview"))
		end
		img_url = cache_url
	else
		local local_path = util.local_path(job.file.url)
		if not (local_path and exif.is_direct_image(local_path, cfg)) then
			return ya.preview_widget(job, Err("Preview cache unavailable for this file"))
		end
		img_url = Url(local_path)
	end

	local has_exif = M.has_displayable_meta(meta)
	meta = attach_nksc(meta, job.file.url, cfg)
	local has_meta = has_exif or M.has_displayable_meta(meta)
	local zoom_level = (view_state and view_state.zoom_level) or 0
	local is_lightbox = view_state and view_state.lightbox == true

	local function layout_for(scale)
		local rows
		if has_meta then
			rows = build_rows(meta, cfg.preview.fields, scale, placeholder, cfg, not has_exif)
		elseif scale then
			rows = { { label = "Zoom", value = string.format("%.1fx", scale) } }
		else
			rows = {}
		end
		return rows, split_layout(job.area, cfg, view_state, #rows)
	end

	-- Active zoom and Lightbox browsing skip image_delay for snappy inspection.
	if zoom_level ~= 0 and cache_url then
		local scale = zoom.scale_for(zoom_level, cfg.zoom.step)
		local zoom_rows, zoom_layout = layout_for(scale)
		local zoom_url, zoom_err = zoom.prepare(job.file, cache_url, zoom_layout.img, zoom_level, cfg)
		if zoom_url then
			return render_view(job, zoom_url, zoom_layout, meta, zoom_rows, view_state, scale, cfg)
		end
		ya.notify { title = "Photography Zoom", content = tostring(zoom_err or "Zoom failed"), level = "error", timeout = 4 }
	elseif not is_lightbox then
		ya.sleep(math.max(0, rt.preview.image_delay / 1000 + start - os.clock()))
	end

	local rows, layout = layout_for(nil)
	render_view(job, img_url, layout, meta, rows, view_state, nil, cfg)
end

function M.preload(job, cfg)
	local cache_url = cache.file_cache_for(job.file)
	if not cache_url then
		return true
	end
	local _, err = cache.ensure_preview(job, cache_url, cfg)
	return true, err
end

local function spot_base(job, cfg)
	local placeholder = cfg.preview.placeholder
	local cache_url = cache.file_cache_for(job.file)
	local meta = attach_nksc(cache.ensure_meta(job.file, cache_url, cfg), job.file.url, cfg)

	if not M.has_displayable_meta(meta) then
		return {}
	end

	local rows = { ui.Row({ "Photography" }):style(ui.Style():fg("green")) }
	for _, key in ipairs(cfg.spot.fields) do
		local label, val = M.format_field(meta, key, placeholder, cfg)
		if val ~= placeholder then
			rows[#rows + 1] = ui.Row { "  " .. label .. ":", val }
		end
	end
	return rows
end

function M.spot(job, cfg)
	local rows = spot_base(job, cfg)
	if #rows > 0 then
		rows[#rows + 1] = ui.Row {}
	end

	for _, r in ipairs(require("file"):spot_base(job)) do
		rows[#rows + 1] = r
	end

	ya.spot_table(
		job,
		ui.Table(rows)
			:area(ui.Pos { "center", w = cfg.spot.width, h = cfg.spot.height })
			:row(1)
			:col(1)
			:col_style(th.spot.tbl_col)
			:cell_style(th.spot.tbl_cell)
			:widths { ui.Constraint.Length(16), ui.Constraint.Fill(1) }
	)
end

return M
