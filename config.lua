-- Default configuration and pure-Lua config resolver (Sendable-safe).
-- Single source of truth for all user-configurable policies (extensions, EXIF fields,
-- sidecar definitions, rename rules, and zoom parameters).
local M = {}

M.DEFAULTS = {
	exiftool = "exiftool",
	magick = "magick",

	-- Embedded JPEG preview tag search order for RAW files.
	preview_order_default = { "JpgFromRaw", "PreviewImage", "ThumbnailImage" },
	preview_order_by_ext = {
		rw2 = { "JpgFromRaw2", "JpgFromRaw", "ThumbnailImage" },
	},

	-- Extensions decoded directly by Yazi's image precacher without RAW extraction.
	direct_image_exts = {
		jpg = true,
		jpeg = true,
		jpe = true,
	},

	preview = {
		show_exif = true,
		min_image_height = 6,
		label_width = 10,
		placeholder = "—",
		gps_format = "%+.5f",
		fields = {
			"rating",
			"label",
			"make",
			"model",
			"lens",
			"shutter",
			"aperture",
			"iso",
			"focal",
			"size",
			"date",
			"gps",
		},
	},

	spot = {
		width = 64,
		height = 24,
		fields = {
			"rating",
			"label",
			"make",
			"model",
			"lens",
			"shutter",
			"aperture",
			"iso",
			"focal",
			"ev",
			"program",
			"metering",
			"wb",
			"color_space",
			"size",
			"shutter_count",
			"date",
			"gps",
		},
	},

	zoom = {
		step = 0.2,
		min_level = -5,
		max_level = 10,
	},

	lightbox = {
		hud_mode = "compact", -- "compact" | "full" | "clean"
		fullscreen_ratio = { 0, 0, 1 },
		filmstrip_ratio = { 0, 1, 5 },
		reset_zoom_on_exit = true,
	},

	nksc = {
		-- Nikon NX Studio default color label names for slots 1-9 (0 = none).
		labels = {
			"Red",
			"Orange",
			"Yellow",
			"Green",
			"Cyan",
			"Blue",
			"Purple",
			"Magenta",
			"Pink",
		},
	},

	rename = {
		date_format = "%Y-%m-%d_%H%M%S",
		suffix_sep = "_",
		collision_sep = "-",
		batch_chunk_size = 200,
		photo_exts = {
			"nef",
			"nrw",
			"arw",
			"rw2",
			"dng",
			"cr2",
			"cr3",
			"raf",
			"orf",
			"pef",
			"jpg",
			"jpeg",
			"jpe",
			"hif",
			"heic",
		},
		video_exts = { "mov", "mp4" },
		-- Enabled sidecar keys (resolved against `sidecar_defs` below).
		sidecars = { "nksc", "xmp" },
		-- Declarative sidecar definitions (extensible via setup() for Capture One, RawTherapee, etc.):
		--   subdir: optional subdirectory relative to primary file (e.g. "NKSC_PARAM")
		--   ext:    sidecar file extension without leading dot
		--   mode:   "full" (<file>.<ext>), "stem" (<stem>.<ext>), or "both"
		sidecar_defs = {
			nksc = { subdir = "NKSC_PARAM", ext = "nksc", mode = "full" },
			xmp = { ext = "xmp", mode = "both" },
			dop = { ext = "dop", mode = "full" },
		},
		-- Keep same-shot RAW+JPG pairs aligned with the same base stem and collision suffix.
		pair_raw_jpg = true,
		-- Default suffix strategy ("subsec" | "shutter_count" | "none") and per-brand overrides.
		default_suffix = "subsec",
		brand_suffix = {
			sony = "shutter_count",
		},
		-- Optional date-folder grouping (e.g. "%Y-%m-%d" or "%Y/%Y-%m-%d").
		group_by_date = false,
		folder_format = "%Y-%m-%d",
		lowercase_ext = false,
		confirm_preview_limit = 12,
		confirm_width = 74,
	},
}

local function deep_copy(v)
	if type(v) ~= "table" then
		return v
	end
	local out = {}
	for k, val in pairs(v) do
		out[k] = deep_copy(val)
	end
	return out
end

local function is_nonempty_array(t)
	if type(t) ~= "table" then
		return false
	end
	local n = #t
	if n == 0 then
		return false
	end
	local count = 0
	for k in pairs(t) do
		if type(k) ~= "number" or k < 1 or k > n or math.floor(k) ~= k then
			return false
		end
		count = count + 1
	end
	return count == n
end

local function deep_merge(base, override)
	if type(override) ~= "table" then
		return override
	end
	if type(base) ~= "table" or is_nonempty_array(override) then
		return deep_copy(override)
	end
	if next(override) == nil then
		return is_nonempty_array(base) and {} or deep_copy(base)
	end
	local out = deep_copy(base)
	for k, v in pairs(override) do
		if type(v) == "table" and type(out[k]) == "table" then
			out[k] = deep_merge(out[k], v)
		else
			out[k] = deep_copy(v)
		end
	end
	return out
end

function M.to_set(list)
	local set = {}
	if type(list) ~= "table" then
		return set
	end
	for k, v in pairs(list) do
		if type(k) == "number" and type(v) == "string" then
			set[v:lower()] = true
		elseif type(k) == "string" and v then
			set[k:lower()] = true
		end
	end
	return set
end

function M.resolve(opts)
	local resolved = type(opts) == "table" and deep_merge(M.DEFAULTS, opts) or deep_copy(M.DEFAULTS)
	resolved.direct_image_exts = M.to_set(resolved.direct_image_exts)
	return resolved
end

return M
