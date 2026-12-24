-- Previewer, Preloader, and Spotter logic with EXIF formatting, responsive layout, and unified zoom rendering.
local config = require(".config")
local cache = require(".cache")
local zoom = require(".zoom")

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

function M.format_field(meta, key, placeholder)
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
			value = spec.get(meta)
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

local function build_rows(meta, fields, zoom_scale, placeholder)
	local rows = {}
	for _, key in ipairs(fields or {}) do
		local label, val = M.format_field(meta, key, placeholder)
		rows[#rows + 1] = { label = label, value = val }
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

-- Split preview area into image rect and optional EXIF rect; auto-hides EXIF on short panes.
local function split_area(area, cfg, row_count)
	if not cfg.preview.show_exif or row_count <= 0 then
		return area, nil
	end
	if area.h < cfg.preview.min_image_height + row_count then
		return area, nil
	end
	local rects = ui.Layout()
		:direction(ui.Layout.VERTICAL)
		:constraints({ ui.Constraint.Min(0), ui.Constraint.Length(row_count) })
		:split(area)
	return rects[1], rects[2]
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

local function render_view(job, img_url, img_rect, rows, meta_rect, cfg)
	local _, err = ya.image_show(img_url, img_rect)
	if err then
		return ya.preview_widget(job, err)
	end
	if meta_rect then
		ya.preview_widget(job, meta_widget(rows, cfg, meta_rect):area(meta_rect))
	else
		ya.preview_widget(job, {})
	end
end

function M.peek(job, cfg, zoom_level)
	local placeholder = cfg.preview.placeholder
	local start = os.clock()
	local cache_url = cache.file_cache_for(job.file)
	if not cache_url then
		return
	end

	local ok, err, meta = cache.ensure_preview(job, cache_url, cfg)
	if not ok then
		return ya.preview_widget(job, err or Err("Failed to generate preview"))
	end

	local has_meta = M.has_displayable_meta(meta)

	local function layout_for(scale)
		local rows
		if has_meta then
			rows = build_rows(meta, cfg.preview.fields, scale, placeholder)
		elseif scale then
			rows = { { label = "Zoom", value = string.format("%.1fx", scale) } }
		else
			rows = {}
		end
		local img_rect, meta_rect = split_area(job.area, cfg, #rows)
		return rows, img_rect, meta_rect
	end

	-- Active zoom skips image_delay for snappy +/- focus inspection and renders through the same pipeline.
	if zoom_level and zoom_level ~= 0 then
		local zoom_rows, zoom_rect, zoom_meta_rect = layout_for(zoom.scale_for(zoom_level, cfg.zoom.step))
		local zoom_url, zoom_err = zoom.prepare(job.file, cache_url, zoom_rect, zoom_level, cfg)
		if zoom_url then
			return render_view(job, zoom_url, zoom_rect, zoom_rows, zoom_meta_rect, cfg)
		end
		ya.notify { title = "Photography Zoom", content = tostring(zoom_err or "Zoom failed"), level = "error", timeout = 4 }
	else
		ya.sleep(math.max(0, rt.preview.image_delay / 1000 + start - os.clock()))
	end

	local rows, img_rect, meta_rect = layout_for(nil)
	render_view(job, cache_url, img_rect, rows, meta_rect, cfg)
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
	local meta = cache.ensure_meta(job.file, cache_url, cfg)

	if not M.has_displayable_meta(meta) then
		return {}
	end

	local rows = { ui.Row({ "Photography" }):style(ui.Style():fg("green")) }
	for _, key in ipairs(cfg.spot.fields) do
		local label, val = M.format_field(meta, key, placeholder)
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
