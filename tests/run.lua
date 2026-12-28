#!/usr/bin/env lua5.4
-- Standalone pure-Lua unit & strict Yazi 26.9.1 contract test suite for photography.yazi.
package.path = "./?.lua;" .. package.path

-- Mirror Yazi's native relative submodule resolution: require(".foo") -> ./foo.lua.
table.insert(package.searchers, 1, function(name)
	local rel = name:match("^%.(.+)$")
	if rel then
		local loader, err = loadfile("./" .. rel .. ".lua")
		if loader then
			return loader
		end
		return "\n\tno relative module './" .. rel .. ".lua': " .. tostring(err)
	end
end)

local util = require(".util")
local config = require(".config")
local exif = require(".exif")
local preview = require(".preview")
local zoom = require(".zoom")
local sidecar = require(".sidecar")
local rename = require(".rename")
local lightbox = require(".lightbox")
local nksc = require(".nksc")

local passed, failed = 0, 0

local function assert_eq(actual, expected, msg)
	if actual ~= expected then
		error(
			string.format(
				"%s\n  expected: %s\n  actual:   %s",
				msg or "assertion failed",
				tostring(expected),
				tostring(actual)
			),
			2
		)
	end
end

local function assert_true(val, msg)
	if not val then
		error(msg or "expected truthy value", 2)
	end
end

local function test(name, fn)
	local ok, err = pcall(fn)
	if ok then
		passed = passed + 1
		print("PASS  " .. name)
	else
		failed = failed + 1
		print("FAIL  " .. name .. "\n  " .. tostring(err))
	end
end

local function make_asset(dir, name, kind, dir_names, nksc_names, cfg_override)
	local cfg = config.resolve(cfg_override or { rename = { sidecars = { "nksc", "xmp", "dop" } } })
	local rules = sidecar.active_rules(cfg)
	local stem, ext = util.split_ext(name)
	local dir_idx = sidecar.index_names(dir_names or { name })
	local subdirs = nksc_names and { NKSC_PARAM = sidecar.index_names(nksc_names) } or nil
	return {
		path = util.join_path(dir, name),
		dir = dir,
		name = name,
		stem = stem,
		ext = ext,
		kind = kind or "photo",
		sidecars = sidecar.discover(dir, name, rules, dir_idx, subdirs),
	}
end

-- Shared in-memory filesystem used by rename unit tests AND strict Yazi 26.9.1 contract tests.
local function create_mock_fs(initial_files, initial_dirs)
	local files, dirs = {}, {}
	for p, content in pairs(initial_files or {}) do
		files[p] = content
	end
	for d, present in pairs(initial_dirs or {}) do
		if present then
			dirs[d] = true
		end
	end

	local function has_children(dir_path)
		local prefix = dir_path .. "/"
		for p in pairs(files) do
			if p:sub(1, #prefix) == prefix then
				return true
			end
		end
		for sub in pairs(dirs) do
			if sub ~= dir_path and sub:sub(1, #prefix) == prefix then
				return true
			end
		end
		return false
	end

	local mfs = { files = files, dirs = dirs }

	function mfs:stat(path)
		if files[path] ~= nil then
			return "file"
		end
		if dirs[path] then
			return "dir"
		end
		return nil
	end

	function mfs:mkdir(dir_path)
		if files[dir_path] ~= nil or dirs[dir_path] then
			return false, "EEXIST"
		end
		dirs[dir_path] = true
		return true
	end

	function mfs:rmdir(dir_path)
		if not dirs[dir_path] or has_children(dir_path) then
			return false, "ENOTEMPTY"
		end
		dirs[dir_path] = nil
		return true
	end

	function mfs:rename(from, to, require_parent_dir)
		if files[from] == nil then
			return false, "ENOENT source"
		end
		if require_parent_dir then
			local parent = util.split_dir_name(to)
			if not dirs[parent] then
				return false, "ENOENT parent"
			end
		end
		files[to] = files[from]
		files[from] = nil
		return true
	end

	function mfs:apply_ops(ops)
		for idx, op in ipairs(ops) do
			assert_true(files[op.from] ~= nil, string.format("step %d: missing source %s", idx, op.from))
			assert_true(
				files[op.to] == nil or op.from == op.to,
				string.format("step %d: overwrite detected at %s", idx, op.to)
			)
			files[op.to] = files[op.from]
			files[op.from] = nil
		end
		return files
	end

	function mfs:as_commit_io(opts)
		opts = opts or {}
		local rename_calls = 0
		return {
			stat = function(p) return self:stat(p) end,
			mkdir = opts.with_dirs and function(d) return self:mkdir(d) end or nil,
			rmdir = opts.with_dirs and function(d) return self:rmdir(d) end or nil,
			rename = function(a, b)
				rename_calls = rename_calls + 1
				if opts.fail_on_rename_call and rename_calls == opts.fail_on_rename_call then
					return false, "simulated EIO"
				end
				return self:rename(a, b, opts.with_dirs)
			end,
		}
	end

	function mfs:as_yazi_fs(make_url)
		return {
			cha = function(u)
				local kind = self:stat(tostring(u))
				return kind and { is_dir = kind == "dir" } or nil
			end,
			create = function(kind, u)
				assert_true(kind == "dir" or kind == "dir_all", "fs.create expects 'dir' or 'dir_all'")
				return self:mkdir(tostring(u))
			end,
			write = function(u, data)
				files[tostring(u)] = data
				return true
			end,
			rename = function(a, b) return self:rename(tostring(a), tostring(b), true) end,
			remove = function(kind, u)
				if kind == "file" then
					files[tostring(u)] = nil
					return true
				elseif kind == "dir" then
					return self:rmdir(tostring(u))
				end
				error("unexpected fs.remove kind: " .. tostring(kind))
			end,
			unique = function(kind, u)
				assert_eq(kind, "file", "fs.unique expects kind='file'")
				local s = tostring(u) .. ".u1"
				files[s] = ""
				return make_url(s)
			end,
			read_dir = function(dir_u)
				local prefix = tostring(dir_u) .. "/"
				local out = {}
				for p in pairs(files) do
					if p:sub(1, #prefix) == prefix then
						local rest = p:sub(#prefix + 1)
						if not rest:find("/") then
							out[#out + 1] = { url = make_url(p), cha = { is_dir = false } }
						end
					end
				end
				table.sort(out, function(a, b) return tostring(a.url) < tostring(b.url) end)
				return out, nil
			end,
		}
	end

	return mfs
end

-- Faithful Yazi 26.9.1 Url mock: has .path (non-nil even for sftp://!) and .spec.{is_regular, is_search}.
local function make_url(str, opts)
	opts = opts or {}
	local is_search = opts.is_search == true
	local is_reg = opts.is_regular
	if is_reg == nil then
		is_reg = (not is_search) and (not str:match("^[%a][%w%+%-%.]*://"))
	end
	local path_part = opts.path or str:gsub("^sftp://[^/]+/", ""):gsub("^search://[^/]+", "")
	return setmetatable({
		_s = str,
		path = path_part,
		spec = { is_regular = is_reg, is_search = is_search },
	}, {
		__tostring = function(self) return self._s end,
	})
end

local function make_widget(kind, payload)
	local w = { _kind = kind, _payload = payload }
	function w:area(a)
		self._area = a
		return self
	end
	function w:wrap(m)
		self._wrap = m
		return self
	end
	function w:dim() return self end
	function w:style() return self end
	function w:row() return self end
	function w:col() return self end
	function w:col_style() return self end
	function w:cell_style() return self end
	function w:widths() return self end
	return w
end

-- Isolated strict shipped Yazi 26.9.1 runtime contract harness (no ya.clone, exact fs/Url contracts).
local function with_yazi_env(opts, fn)
	opts = opts or {}
	local mfs = create_mock_fs(opts.files, opts.dirs or { ["/shoot"] = true, ["/cache"] = true })
	local env = {
		mfs = mfs,
		files = mfs.files,
		dirs = mfs.dirs,
		shown_images = {},
		preview_widgets = {},
		spotted_tables = {},
		notifications = {},
		emitted = {},
		which_calls = {},
		last_magick_args = nil,
		exif_probe_calls = 0,
		exif_batch_calls = 0,
		confirm_answer = opts.confirm_answer == nil and true or opts.confirm_answer,
		which_on = opts.which_on,
		which_seq = opts.which_seq,
	}

	local sync_state, json_store, json_seq = {}, {}, 0
	local function encode_token(val)
		json_seq = json_seq + 1
		local key = "@J:" .. tostring(json_seq)
		json_store[key] = val
		return key
	end
	local function decode_token(str)
		local key = type(str) == "string" and str:match("^%s*(.-)%s*$") or nil
		if key and json_store[key] ~= nil then
			return json_store[key], nil
		end
		return nil, "invalid json"
	end

	local old_globals = {}
	for _, k in ipairs({ "ya", "fs", "ui", "rt", "th", "cx", "Url", "Err", "Command" }) do
		old_globals[k] = _G[k]
	end
	local orig_io_open = io.open
	local plugin_ref

	local folder_files = opts.folder_files or (opts.hovered and { opts.hovered } or {})
	local selected_set = {}
	for _, f in ipairs(folder_files) do
		if not f.is_selected then
			f.is_selected = function(self) return selected_set[tostring(self.url)] == true end
		end
	end
	local init_ratio = opts.ratio or { 1, 4, 3 }

	_G.Url = function(u)
		if type(u) == "table" and u._s then
			return make_url(u._s, { path = u.path, is_regular = u.spec.is_regular, is_search = u.spec.is_search })
		end
		return make_url(tostring(u))
	end
	_G.Err = function(fmt, ...) return { _is_err = true, msg = string.format(fmt, ...) } end
	_G.rt = {
		mgr = { ratio = { init_ratio[1], init_ratio[2], init_ratio[3] } },
		preview = { image_delay = 0, max_width = 1600, max_height = 1200, image_quality = 75 },
		tasks = { image_alloc = 536870912, image_bound = { 5000, 5000 } },
		term = { cell_size = function() return 10, 20 end },
	}
	_G.th = { spot = { tbl_col = {}, tbl_cell = {} } }
	_G.cx = {
		active = {
			current = {
				cwd = make_url(opts.cwd or "/shoot"),
				hovered = opts.hovered or folder_files[1],
				cursor = opts.cursor or 0,
				files = folder_files,
			},
			selected = opts.selected or {},
		},
	}
	_G.ui = {
		Wrap = { YES = 1 },
		Constraint = {
			Min = function(n) return { min = n } end,
			Length = function(n) return { len = n } end,
			Fill = function(n) return { fill = n } end,
		},
		Layout = setmetatable({ VERTICAL = 1 }, {
			__call = function()
				local l = {}
				function l:direction() return self end
				function l:constraints(c)
					self._c = c
					return self
				end
				function l:split(area)
					local fixed = 0
					for _, item in ipairs(self._c) do
						if item.len then
							fixed = fixed + item.len
						end
					end
					local flex = math.max(0, area.h - fixed)
					local out, y = {}, area.y
					for i, item in ipairs(self._c) do
						local h = item.len or flex
						out[i] = { x = area.x, y = y, w = area.w, h = h }
						y = y + h
					end
					return out
				end
				return l
			end,
		}),
		Line = function(s) return make_widget("line", s) end,
		Span = function(s) return make_widget("span", s) end,
		Text = function(t) return make_widget("text", t) end,
		Row = function(r) return make_widget("row", r) end,
		Table = function(r) return make_widget("table", r) end,
		Pos = function(p) return p end,
		Style = function()
			return { fg = function(self) return self end }
		end,
		truncate = function(s, o) return s:sub(1, o.max) end,
	}
	_G.fs = mfs:as_yazi_fs(make_url)
	io.open = function(path, mode)
		if (mode == "r" or mode == "rb") and mfs.files[path] ~= nil then
			local content = mfs.files[path]
			return { read = function() return content end, close = function() end }
		end
		return orig_io_open(path, mode)
	end
	local which_pos = 0
	_G.ya = {
		sync = function(f)
			return function(...) return f(sync_state, ...) end
		end,
		clamp = function(lo, v, hi) return math.max(lo, math.min(hi, v)) end,
		sleep = function() end,
		err = function() end,
		notify = function(n) env.notifications[#env.notifications + 1] = n end,
		confirm = function()
			if type(env.confirm_answer) == "function" then
				return env.confirm_answer(env)
			end
			return env.confirm_answer
		end,
		which = function(spec)
			env.which_calls[#env.which_calls + 1] = { silent = spec.silent == true, count = #(spec.cands or {}) }
			local target = env.which_on
			if env.which_seq then
				which_pos = which_pos + 1
				target = env.which_seq[which_pos]
				if type(target) == "function" then
					target = target(env, spec)
				end
			end
			if not target then
				return nil
			end
			for i, cand in ipairs(spec.cands or {}) do
				if cand.on == target then
					return i
				end
			end
			return nil
		end,
		json_encode = encode_token,
		json_decode = decode_token,
		file_cache = function(t)
			local f = assert(t.file, "file_cache requires file")
			local c = f.cha or {}
			return make_url(
				string.format(
					"/cache/%s_len%s_mt%s_skip%d",
					tostring(f.url):gsub("/", "_"),
					tostring(c.len or 0),
					tostring(c.mtime or 0),
					t.skip or 0
				)
			)
		end,
		image_precache = function(src, dst)
			mfs.files[tostring(dst)] = "CACHED_IMG:" .. tostring(mfs.files[tostring(src)] or src)
			return true
		end,
		image_show = function(u, rect)
			env.shown_images[#env.shown_images + 1] = { url = tostring(u), rect = rect }
			return rect, nil
		end,
		image_info = function() return { w = 6000, h = 4000, ori = 6 } end,
		preview_widget = function(job, w)
			assert(job.sig ~= nil and job.scope ~= nil, "PreviewLock requires job.sig and job.scope")
			env.preview_widgets[#env.preview_widgets + 1] = w
		end,
		spot_table = function(_job, t) env.spotted_tables[#env.spotted_tables + 1] = t end,
		emit = function(action, args)
			env.emitted[#env.emitted + 1] = { action = action, args = args }
			local cur = _G.cx.active.current
			if action == "arrow" and #cur.files > 0 then
				cur.cursor = math.max(0, math.min(#cur.files - 1, cur.cursor + (args[1] or 0)))
				cur.hovered = cur.files[cur.cursor + 1]
				if plugin_ref and env.peek_job and cur.hovered then
					env.peek_job.file = cur.hovered
					plugin_ref:peek(env.peek_job)
				end
			elseif action == "toggle" and cur.hovered then
				local key = tostring(cur.hovered.url)
				selected_set[key] = not selected_set[key]
			elseif action == "peek" and args.force and plugin_ref and env.peek_job then
				if cur.hovered then
					env.peek_job.file = cur.hovered
				end
				plugin_ref:peek(env.peek_job)
			end
		end,
	}

	local exif_by_path = opts.exif_by_path or {}
	_G.Command = function(bin)
		local cmd = { _bin = bin, _args = {} }
		function cmd:arg(a)
			if type(a) == "table" then
				for _, x in ipairs(a) do
					self._args[#self._args + 1] = x
				end
			else
				self._args[#self._args + 1] = a
			end
			return self
		end
		function cmd:output()
			if self._bin == "exiftool" then
				if self._args[1] == "-j" and self._args[2] == "-q" then
					env.exif_batch_calls = env.exif_batch_calls + 1
					local records, after_sep = {}, false
					for _, a in ipairs(self._args) do
						if a == "--" then
							after_sep = true
						elseif after_sep then
							local rec = exif_by_path[a]
							if rec then
								records[#records + 1] = rec
							end
						end
					end
					return { status = { success = true, code = 0 }, stdout = encode_token(records), stderr = "" }
				elseif self._args[1] == "-j" then
					env.exif_probe_calls = env.exif_probe_calls + 1
					local rec = exif_by_path[self._args[#self._args]]
					if not rec then
						return { status = { success = false, code = 1 }, stdout = "", stderr = "exiftool error" }
					end
					return { status = { success = true, code = 0 }, stdout = encode_token({ rec }), stderr = "" }
				elseif self._args[1] == "-b" then
					return { status = { success = true, code = 0 }, stdout = "JPEG_BYTES", stderr = "" }
				end
			elseif self._bin == "magick" then
				env.last_magick_args = table.concat(self._args, " ")
				local out_path = self._args[#self._args]:match("^WEBP:(.+)$")
				if out_path then
					mfs.files[out_path] = "ZOOMED_WEBP"
				end
				return { status = { success = true, code = 0 }, stdout = "", stderr = "" }
			end
			return { status = { success = false, code = 1 }, stdout = "", stderr = "unknown cmd" }
		end
		return cmd
	end
	package.loaded["file"] = { spot_base = function() return { ui.Row { "Base" } } end }

	local ok, err = pcall(function()
		package.loaded["main"] = nil
		local plugin = require("main")
		plugin_ref = plugin
		plugin.setup(sync_state, opts.setup_opts or {})
		fn(plugin, env)
	end)

	io.open = orig_io_open
	package.loaded["file"] = nil
	for k, v in pairs(old_globals) do
		_G[k] = v
	end
	if not ok then
		error(err, 0)
	end
end

-- ---------------------------------------------------------------------------
-- 1. Config, EXIF, Preview, Zoom & Sidecar unit tests
-- ---------------------------------------------------------------------------
test("config.resolve merges nested tables, replaces arrays, and normalizes direct_image_exts", function()
	local cfg = config.resolve({
		preview = { show_exif = false, fields = { "model", "iso" } },
		rename = { sidecars = { "nksc" } },
	})
	assert_eq(cfg.preview.show_exif, false, "override bool")
	assert_eq(cfg.preview.min_image_height, 6, "preserve unset default")
	assert_eq(#cfg.preview.fields, 2, "array replaced rather than merged")
	assert_eq(cfg.rename.batch_chunk_size, 200, "batch_chunk_size default")
	assert_eq(cfg.rename.group_by_date, false, "group_by_date default")

	local cfg_arr = config.resolve({ direct_image_exts = { "JPG", "png" } })
	assert_eq(exif.is_direct_image("/a/x.PNG", cfg_arr), true, "array-style direct_image_exts")
	assert_eq(exif.is_direct_image("/a/x.jpeg", cfg_arr), false, "array replaces defaults")

	local cfg_map = config.resolve({ direct_image_exts = { png = true, jpg = false } })
	assert_eq(exif.is_direct_image("/a/x.png", cfg_map), true, "map adds ext")
	assert_eq(exif.is_direct_image("/a/x.jpg", cfg_map), false, "map disables ext")
	assert_eq(exif.is_direct_image("/a/x.jpeg", cfg_map), true, "map preserves sibling defaults")

	local cfg_empty = config.resolve({})
	assert_eq(cfg_empty.rename.folder_format, "%Y-%m-%d", "empty setup({}) preserves all defaults")
	assert_eq(#config.resolve({ rename = {} }).rename.sidecars, 2, "empty map override preserves defaults")
	assert_eq(#config.resolve({ rename = { sidecars = {} } }).rename.sidecars, 0, "empty array override clears array")
end)

test("exif preview tag selection, Lens fallback, orientation guard, and batch args", function()
	local cfg = config.resolve()
	assert_eq(
		exif.pick_preview_tag({
			JpgFromRaw2 = "(Binary data 0 bytes, use -b option to extract)",
			JpgFromRaw = "(Binary data 450120 bytes, use -b option to extract)",
		}, "/p/P1000001.RW2", cfg),
		"JpgFromRaw",
		"skips 0-byte JpgFromRaw2"
	)

	local m1 = exif.normalize_meta({ Make = "NIKON", LensID = "AF-S 50mm", Orientation = "6" }, "/a.nef", cfg)
	assert_eq(m1.LensModel, "AF-S 50mm", "LensID fallback")
	assert_eq(m1.Orientation, 6, "numeric Orientation")
	assert_eq(m1._preview_tag, false, "probed RAW with no preview short-circuits")
	assert_eq(select(1, exif.extract_preview("/a.nef", cfg, false)), nil, "short-circuit skips exiftool")

	assert_eq(exif.needs_orientation_fix(6, { w = 6000, h = 4000 }, 1), true, "landscape RAW needs portrait fix")
	assert_eq(exif.needs_orientation_fix(6, { w = 4000, h = 6000 }, 1), false, "already rotated portrait")
	assert_eq(exif.needs_orientation_fix(6, { w = 6000, h = 4000 }, 6), false, "jpeg already tagged")

	local joined = table.concat(exif.build_batch_rename_args({ "/a.mov", "/b.nef" }), " ")
	assert_true(joined:find("-api QuickTimeUTC", 1, true) ~= nil, "has QuickTimeUTC")
	assert_true(joined:find("-charset filename=UTF8", 1, true) ~= nil, "has UTF8 charset")
	assert_true(joined:find("-- /a.mov /b.nef", 1, true) ~= nil, "paths after --")
end)

test("preview.format_field and zoom orientation-aware geometry", function()
	local meta = {
		ExposureTime = "1/250",
		FNumber = 2.8,
		FocalLength = "35.0 mm",
		FocalLengthIn35mmFormat = "52 mm",
		ExifImageWidth = 6000,
		ExifImageHeight = 4000,
		Orientation = 6,
		ExposureCompensation = "-0.3",
		GPSLatitude = "+35.68950",
		GPSLongitude = "+139.69170",
	}
	assert_eq(select(2, preview.format_field(meta, "shutter")), "1/250s", "shutter")
	assert_eq(select(2, preview.format_field(meta, "aperture")), "f/2.8", "aperture")
	assert_eq(select(2, preview.format_field(meta, "size")), "4000x6000", "portrait size swapped")
	assert_eq(select(2, preview.format_field(meta, "focal")), "35.0 mm (52 mm eq)", "crop focal eq")
	assert_eq(select(2, preview.format_field(meta, "ev")), "-0.3 EV", "EV")
	assert_eq(
		select(2, preview.format_field({ FocalLength = "50.0 mm", FocalLengthIn35mmFormat = "50 mm" }, "focal")),
		"50.0 mm",
		"full-frame omits redundant eq"
	)
	assert_eq(preview.has_displayable_meta({ _preview_tag = "JpgFromRaw" }), false, "internal keys ignored")

	local pw, ph = zoom.oriented_dimensions(6000, 4000, 6)
	assert_eq(pw, 4000, "portrait width")
	assert_eq(ph, 6000, "portrait height")
	local r_in = zoom.compute_geometry(pw, ph, 1200, 800, 5, 0.2)
	assert_eq(r_in.mode, "crop", "positive zoom crops")
	assert_eq(r_in.crop_w, 2000, "portrait 2.0x crop_w")
	assert_eq(r_in.crop_h, 3000, "portrait 2.0x crop_h")
	local r_out = zoom.compute_geometry(6000, 4000, 1200, 800, -2, 0.2)
	assert_eq(r_out.out_w, 720, "negative zoom shrinks")
end)

test("sidecar.discover supports built-in NKSC/XMP/DOP and custom nested sidecar_defs", function()
	local cfg = config.resolve({
		rename = {
			sidecars = { "nksc", "xmp", "dop", "c1" },
			sidecar_defs = { c1 = { subdir = "CaptureOne/Settings", ext = "cos", mode = "full" } },
		},
	})
	local scs = sidecar.discover(
		"/shoot",
		"DSC_0001.JPG",
		sidecar.active_rules(cfg),
		sidecar.index_names({ "DSC_0001.JPG", "DSC_0001.xmp", "DSC_0001.JPG.dop" }),
		{
			NKSC_PARAM = sidecar.index_names({ "DSC_0001.JPG.nksc" }),
			["CaptureOne/Settings"] = sidecar.index_names({ "DSC_0001.JPG.cos" }),
		}
	)
	assert_eq(#scs, 4, "finds all 4 sidecars")
	local by_kind = {}
	for _, sc in ipairs(scs) do
		by_kind[sc.kind] = sc
	end
	assert_eq(by_kind.nksc.target("2026-05-12_181159", "JPG"), "/shoot/NKSC_PARAM/2026-05-12_181159.JPG.nksc", "nksc")
	assert_eq(by_kind.xmp.target("2026-05-12_181159", "JPG"), "/shoot/2026-05-12_181159.xmp", "xmp")
	assert_eq(by_kind.dop.target("2026-05-12_181159", "JPG"), "/shoot/2026-05-12_181159.JPG.dop", "dop")
	assert_eq(
		by_kind.c1.target("2026-05-12_181159", "JPG"),
		"/shoot/CaptureOne/Settings/2026-05-12_181159.JPG.cos",
		"custom Capture One"
	)
end)

-- ---------------------------------------------------------------------------
-- 2. Transactional Rename Planner, Date Grouping & Rollback unit tests
-- ---------------------------------------------------------------------------
test("rename.plan locks NKSC_PARAM to its burst NEF without drift", function()
	local dir = "/shoot"
	local dir_names, nksc_names = { "DSC_0001.NEF", "DSC_0002.NEF" }, { "DSC_0002.NEF.nksc" }
	local assets = {
		make_asset(dir, "DSC_0001.NEF", "photo", dir_names, nksc_names),
		make_asset(dir, "DSC_0002.NEF", "photo", dir_names, nksc_names),
	}
	local meta = {
		["/shoot/DSC_0001.NEF"] = { Make = "NIKON", DateTimeOriginal = "2026:05:12 18:11:59", SubSecTimeOriginal = "42" },
		["/shoot/DSC_0002.NEF"] = { Make = "NIKON", DateTimeOriginal = "2026:05:12 18:11:59", SubSecTimeOriginal = "42" },
	}
	local existing = {
		["/shoot/DSC_0001.NEF"] = true,
		["/shoot/DSC_0002.NEF"] = true,
		["/shoot/NKSC_PARAM/DSC_0002.NEF.nksc"] = true,
	}

	local plan = rename.plan(assets, meta, existing, config.resolve())
	local files = create_mock_fs({
		["/shoot/DSC_0001.NEF"] = "RAW_1",
		["/shoot/DSC_0002.NEF"] = "RAW_2",
		["/shoot/NKSC_PARAM/DSC_0002.NEF.nksc"] = "EDIT_2",
	}):apply_ops(plan.ops)

	assert_eq(files["/shoot/2026-05-12_181159_42.NEF"], "RAW_1", "1st shot gets base name")
	assert_eq(files["/shoot/2026-05-12_181159_42-1.NEF"], "RAW_2", "2nd shot gets -1")
	assert_eq(files["/shoot/NKSC_PARAM/2026-05-12_181159_42-1.NEF.nksc"], "EDIT_2", "NKSC stays locked to RAW_2")
end)

test(
	"rename.plan pairs Sony ARW+JPG, handles Panasonic/video fallbacks, skips zero dates, and supports Windows paths",
	function()
		local dir = "/trip"
		local dir_names = { "DSC00001.ARW", "DSC00001.JPG", "DSC00001.xmp", "P1000001.RW2", "C0001.MP4", "BAD.MOV" }
		local assets = {
			make_asset(dir, "DSC00001.ARW", "photo", dir_names),
			make_asset(dir, "DSC00001.JPG", "photo", dir_names),
			make_asset(dir, "P1000001.RW2", "photo", dir_names),
			make_asset(dir, "C0001.MP4", "video", dir_names),
			make_asset(dir, "BAD.MOV", "video", dir_names),
		}
		local meta = {
			["/trip/DSC00001.ARW"] = { Make = "SONY", DateTimeOriginal = "2026:06:01 09:30:15", ShutterCount = 9999 },
			["/trip/DSC00001.JPG"] = { Make = "SONY", DateTimeOriginal = "2026:06:01 09:30:15" },
			["/trip/P1000001.RW2"] = { Make = "Panasonic", DateTimeOriginal = "2026:06:01 09:31:00" },
			["/trip/C0001.MP4"] = { CreationDate = "2026:06:01 09:32:10+09:00" },
			["/trip/BAD.MOV"] = { CreateDate = "0000:00:00 00:00:00" },
		}
		local existing = {}
		for _, n in ipairs(dir_names) do
			existing["/trip/" .. n] = true
		end

		local plan = rename.plan(assets, meta, existing, config.resolve())
		assert_eq(plan.counts.skipped, 1, "zero-date video skipped")
		local files = create_mock_fs({
			["/trip/DSC00001.ARW"] = "ARW",
			["/trip/DSC00001.JPG"] = "JPG",
			["/trip/DSC00001.xmp"] = "XMP",
			["/trip/P1000001.RW2"] = "RW2",
			["/trip/C0001.MP4"] = "VID",
			["/trip/BAD.MOV"] = "BAD",
		}):apply_ops(plan.ops)

		assert_eq(files["/trip/2026-06-01_093015_9999.ARW"], "ARW", "Sony uses ShutterCount")
		assert_eq(files["/trip/2026-06-01_093015_9999.JPG"], "JPG", "paired JPG inherits RAW ShutterCount")
		assert_eq(files["/trip/2026-06-01_093015_9999.xmp"], "XMP", "XMP synced")
		assert_eq(files["/trip/2026-06-01_093100.RW2"], "RW2", "Panasonic omits missing subsec")
		assert_eq(files["/trip/2026-06-01_093210.MP4"], "VID", "video uses CreationDate")
		assert_eq(files["/trip/BAD.MOV"], "BAD", "zero timestamp untouched")

		-- Windows backslash paths + default_suffix='none' + custom suffix_sep
		local win_cfg = config.resolve({ rename = { default_suffix = "none", suffix_sep = "." } })
		local win_plan = rename.plan({
			{
				path = "C:\\Shoot\\DSC_0001.NEF",
				dir = "C:\\Shoot",
				name = "DSC_0001.NEF",
				stem = "DSC_0001",
				ext = "NEF",
				kind = "photo",
				sidecars = {},
			},
			{
				path = "C:\\Shoot\\DSC00001.ARW",
				dir = "C:\\Shoot",
				name = "DSC00001.ARW",
				stem = "DSC00001",
				ext = "ARW",
				kind = "photo",
				sidecars = {},
			},
		}, {
			["C:/Shoot/DSC_0001.NEF"] = {
				Make = "NIKON",
				DateTimeOriginal = "2026:05:12 18:11:59",
				SubSecTimeOriginal = "11",
			},
			["C:/Shoot/DSC00001.ARW"] = { Make = "SONY", DateTimeOriginal = "2026:05:12 18:12:00", ShutterCount = 777 },
		}, { ["C:\\Shoot\\DSC_0001.NEF"] = true, ["C:\\Shoot\\DSC00001.ARW"] = true }, win_cfg)
		local by_old = {}
		for _, op in ipairs(win_plan.logical_ops) do
			by_old[op.old_name] = op.new_name
		end
		assert_eq(by_old["DSC_0001.NEF"], "2026-05-12_181159.NEF", "default_suffix='none'")
		assert_eq(by_old["DSC00001.ARW"], "2026-05-12_181200.777.ARW", "custom suffix_sep on Windows path")
	end
)

test("rename.plan is idempotent, resolves cycles/chains, and commit_ops rolls back mid-cycle failures", function()
	local dir = "/done"
	local assets = {
		make_asset(
			dir,
			"2026-05-12_181159_42.NEF",
			"photo",
			{ "2026-05-12_181159_42.NEF" },
			{ "2026-05-12_181159_42.NEF.nksc" }
		),
	}
	local meta = {
		["/done/2026-05-12_181159_42.NEF"] = {
			Make = "NIKON",
			DateTimeOriginal = "2026:05:12 18:11:59",
			SubSecTimeOriginal = "42",
		},
	}
	local idem = rename.plan(assets, meta, {
		["/done/2026-05-12_181159_42.NEF"] = true,
		["/done/NKSC_PARAM/2026-05-12_181159_42.NEF.nksc"] = true,
	}, config.resolve())
	assert_eq(#idem.ops, 0, "idempotent plan emits 0 ops")
	assert_eq(idem.counts.unchanged, 1, "counted as unchanged")

	local ordered = rename.resolve_execution_order({
		{ from = "/d/A.NEF", to = "/d/B.NEF", kind = "photo" },
		{ from = "/d/B.NEF", to = "/d/A.NEF", kind = "photo" },
		{ from = "/d/C.NEF", to = "/d/D.NEF", kind = "photo" },
		{ from = "/d/D.NEF", to = "/d/E.NEF", kind = "photo" },
	}, { ["/d/A.NEF"] = true, ["/d/B.NEF"] = true, ["/d/C.NEF"] = true, ["/d/D.NEF"] = true })
	local swapped = create_mock_fs({
		["/d/A.NEF"] = "A",
		["/d/B.NEF"] = "B",
		["/d/C.NEF"] = "C",
		["/d/D.NEF"] = "D",
	}):apply_ops(ordered)
	assert_eq(swapped["/d/B.NEF"], "A", "A->B")
	assert_eq(swapped["/d/A.NEF"], "B", "B->A")
	assert_eq(swapped["/d/D.NEF"], "C", "C->D")
	assert_eq(swapped["/d/E.NEF"], "D", "D->E")

	local mfs = create_mock_fs({ ["/d/A.NEF"] = "A", ["/d/B.NEF"] = "B" })
	local swap_ops = rename.resolve_execution_order({
		{ from = "/d/A.NEF", to = "/d/B.NEF", kind = "photo" },
		{ from = "/d/B.NEF", to = "/d/A.NEF", kind = "photo" },
	}, { ["/d/A.NEF"] = true, ["/d/B.NEF"] = true })
	local res = rename.commit_ops(swap_ops, mfs:as_commit_io({ fail_on_rename_call = 3 }))
	assert_eq(res.ok, false, "aborts on failure")
	assert_eq(res.rolled_back, 2, "rolled back prior steps")
	assert_eq(mfs.files["/d/A.NEF"], "A", "A restored")
	assert_eq(mfs.files["/d/B.NEF"], "B", "B restored")
end)

test(
	"rename date-folder grouping: validation, collision avoidance, sidecar relocation, and anti-double-nesting",
	function()
		for _, case in ipairs({
			{ "%Y-%m-%d", true },
			{ "%Y/%Y-%m-%d", true },
			{ "../%Y-%m-%d", false },
			{ "/%Y-%m-%d", false },
			{ "%Y//%m", false },
			{ "%Y\\%m", false },
			{ ".", false },
		}) do
			assert_eq(select(1, rename.validate_folder_format(case[1])), case[2], "folder_format: " .. case[1])
		end

		local cfg = config.resolve({
			rename = { group_by_date = true, folder_format = "%Y/%Y-%m-%d", sidecars = { "nksc", "xmp" } },
		})
		local dir = "/shoot"
		local dir_names = { "DSC_0001.NEF", "DSC_0001.JPG", "DSC_0001.xmp", "CLIP_01.MP4" }
		local nksc_names = { "DSC_0001.NEF.nksc" }
		local plan = rename.plan({
			make_asset(dir, "DSC_0001.NEF", "photo", dir_names, nksc_names),
			make_asset(dir, "DSC_0001.JPG", "photo", dir_names, nksc_names),
			make_asset(dir, "CLIP_01.MP4", "video", dir_names, nksc_names),
		}, {
			["/shoot/DSC_0001.NEF"] = { Make = "NIKON", DateTimeOriginal = "2026:05:12 18:11:59", SubSecTimeOriginal = "42" },
			["/shoot/DSC_0001.JPG"] = { Make = "NIKON", DateTimeOriginal = "2026:05:12 18:11:59" },
			["/shoot/CLIP_01.MP4"] = { CreationDate = "2026:05:13 09:00:00+09:00" },
		}, {
			["/shoot/DSC_0001.NEF"] = true,
			["/shoot/DSC_0001.JPG"] = true,
			["/shoot/DSC_0001.xmp"] = true,
			["/shoot/CLIP_01.MP4"] = true,
			["/shoot/NKSC_PARAM/DSC_0001.NEF.nksc"] = true,
			["/shoot/2026/2026-05-12/2026-05-12_181159_42.NEF"] = true,
		}, cfg)

		assert_eq(plan.counts.folders, 2, "2 distinct destination folders")
		assert_true(rename.format_summary(plan, cfg, false):find("Folders: 2", 1, true) ~= nil, "summary shows folders")

		local files = create_mock_fs({
			["/shoot/DSC_0001.NEF"] = "RAW",
			["/shoot/DSC_0001.JPG"] = "JPG",
			["/shoot/DSC_0001.xmp"] = "XMP",
			["/shoot/NKSC_PARAM/DSC_0001.NEF.nksc"] = "NKSC",
			["/shoot/CLIP_01.MP4"] = "VID",
			["/shoot/2026/2026-05-12/2026-05-12_181159_42.NEF"] = "EXISTING",
		}):apply_ops(plan.ops)

		assert_eq(files["/shoot/2026/2026-05-12/2026-05-12_181159_42.NEF"], "EXISTING", "existing file untouched")
		assert_eq(files["/shoot/2026/2026-05-12/2026-05-12_181159_42-1.NEF"], "RAW", "RAW avoids collision")
		assert_eq(files["/shoot/2026/2026-05-12/2026-05-12_181159_42-1.JPG"], "JPG", "JPG stays paired")
		assert_eq(files["/shoot/2026/2026-05-12/2026-05-12_181159_42-1.xmp"], "XMP", "XMP relocated")
		assert_eq(files["/shoot/2026/2026-05-12/NKSC_PARAM/2026-05-12_181159_42-1.NEF.nksc"], "NKSC", "NKSC relocated")
		assert_eq(files["/shoot/2026/2026-05-13/2026-05-13_090000.MP4"], "VID", "video routed to its own date folder")

		-- Anti-double-nesting idempotency when already inside matching date directory
		local nested = "/archive/2026/2026-05-12"
		local nested_plan = rename.plan({
			make_asset(nested, "2026-05-12_181159_42.NEF", "photo", { "2026-05-12_181159_42.NEF", "DSC_0099.NEF" }),
			make_asset(nested, "DSC_0099.NEF", "photo", { "2026-05-12_181159_42.NEF", "DSC_0099.NEF" }),
		}, {
			[nested .. "/2026-05-12_181159_42.NEF"] = {
				Make = "NIKON",
				DateTimeOriginal = "2026:05:12 18:11:59",
				SubSecTimeOriginal = "42",
			},
			[nested .. "/DSC_0099.NEF"] = {
				Make = "NIKON",
				DateTimeOriginal = "2026:05:12 19:00:00",
				SubSecTimeOriginal = "10",
			},
		}, { [nested .. "/2026-05-12_181159_42.NEF"] = true, [nested .. "/DSC_0099.NEF"] = true }, cfg)
		assert_eq(nested_plan.counts.unchanged, 1, "already-renamed file stays unchanged")
		assert_eq(nested_plan.counts.folders, 0, "no nested folder created")
		assert_eq(nested_plan.logical_ops[1].to, nested .. "/2026-05-12_190000_10.NEF", "renames in place without nesting")
	end
)

test(
	"rename.commit_ops transactional mkdir/rollback, empty sidecar cleanup, and file-at-dir collision guard",
	function()
		local ops = {
			{ from = "/shoot/DSC_0001.NEF", to = "/shoot/2026/2026-05-12/2026-05-12_181159.NEF", kind = "photo" },
			{
				from = "/shoot/NKSC_PARAM/DSC_0001.NEF.nksc",
				to = "/shoot/2026/2026-05-12/NKSC_PARAM/2026-05-12_181159.NEF.nksc",
				kind = "sidecar:nksc",
			},
		}

		-- 1. Regular file occupying destination date folder path aborts upfront with zero files moved
		local conflict_fs = create_mock_fs({
			["/shoot/DSC_0001.NEF"] = "RAW_1",
			["/shoot/NKSC_PARAM/DSC_0001.NEF.nksc"] = "NKSC_1",
			["/shoot/2026/2026-05-12"] = "NOT_A_DIR",
		}, { ["/shoot"] = true, ["/shoot/NKSC_PARAM"] = true, ["/shoot/2026"] = true })
		local conflict_res = rename.commit_ops(ops, conflict_fs:as_commit_io({ with_dirs = true }))
		assert_eq(conflict_res.ok, false, "regular file at destination dir aborts")
		assert_eq(conflict_res.failed_index, 0, "aborted during mkdir phase before any rename")
		assert_eq(conflict_fs.files["/shoot/DSC_0001.NEF"], "RAW_1", "source photo untouched")

		-- 2. Mid-commit failure rolls back moved files AND newly created dirs while keeping pre-existing parent
		local mfs = create_mock_fs(
			{ ["/shoot/DSC_0001.NEF"] = "RAW_1", ["/shoot/NKSC_PARAM/DSC_0001.NEF.nksc"] = "NKSC_1" },
			{ ["/shoot"] = true, ["/shoot/NKSC_PARAM"] = true, ["/shoot/2026"] = true }
		)
		local fail_res = rename.commit_ops(ops, mfs:as_commit_io({ with_dirs = true, fail_on_rename_call = 2 }))
		assert_eq(fail_res.ok, false, "mid-commit error reported")
		assert_eq(fail_res.rolled_back, 1, "rolled back moved photo")
		assert_eq(mfs.dirs["/shoot/2026"], true, "pre-existing parent preserved")
		assert_eq(mfs.dirs["/shoot/2026/2026-05-12"], nil, "newly created date dir removed")

		-- 3. Success creates dirs, moves files, cleans emptied source NKSC_PARAM, leaves primary dir intact
		local ok_res = rename.commit_ops(ops, mfs:as_commit_io({ with_dirs = true }))
		assert_eq(ok_res.ok, true, "commit succeeds")
		assert_eq(mfs.files["/shoot/2026/2026-05-12/2026-05-12_181159.NEF"], "RAW_1", "photo moved")
		assert_eq(mfs.files["/shoot/2026/2026-05-12/NKSC_PARAM/2026-05-12_181159.NEF.nksc"], "NKSC_1", "NKSC moved")
		assert_eq(mfs.dirs["/shoot/NKSC_PARAM"], nil, "empty source NKSC_PARAM cleaned up")
		assert_eq(mfs.dirs["/shoot"], true, "primary source dir untouched")
	end
)

-- ---------------------------------------------------------------------------
-- 3. Strict shipped Yazi 26.9.1 runtime contract tests (isolated per scenario)
-- ---------------------------------------------------------------------------
test("Yazi 26.9.1 contract: preload, peek, spot, portrait zoom via menu, and SFTP guard", function()
	local real_file =
		{ url = make_url("/shoot/DSC_0001.NEF"), cha = { len = 48000000, mtime = 1715537519, is_dir = false } }
	local real_job = { file = real_file, area = { x = 0, y = 0, w = 80, h = 20 }, skip = 0, sig = 42, scope = "tab-1" }

	with_yazi_env({
		hovered = real_file,
		which_on = "+",
		setup_opts = { preview = { fields = { "model" }, min_image_height = 6 } },
		exif_by_path = {
			["/shoot/DSC_0001.NEF"] = {
				Make = "NIKON",
				Model = "Z8",
				Orientation = 6,
				JpgFromRaw = "(Binary data 1024 bytes)",
			},
			["/shoot/NO_PREVIEW.NEF"] = { Make = "NIKON", Model = "Z8" },
		},
	}, function(plugin, env)
		env.peek_job = real_job

		local done, perr = plugin:preload(real_job)
		assert_eq(done, true, "preload completes")
		assert_eq(perr, nil, "preload has no error")
		plugin:peek(real_job)
		assert_eq(env.exif_probe_calls, 1, "peek reuses preload cache")
		assert_eq(env.shown_images[#env.shown_images].rect.h, 19, "1 row reserved for model field")

		-- RAW without embedded preview returns permanent Err and surfaces widget on peek
		local bad_job = {
			file = { url = make_url("/shoot/NO_PREVIEW.NEF"), cha = { len = 100, mtime = 1, is_dir = false } },
			area = real_job.area,
			skip = 0,
			sig = 55,
			scope = "tab-1",
		}
		local bdone, berr = plugin:preload(bad_job)
		assert_eq(bdone, true, "permanent failure marks preload complete")
		assert_true(berr and berr._is_err, "returns Err")
		plugin:peek(bad_job)
		assert_true(env.preview_widgets[#env.preview_widgets]._is_err, "peek surfaces Err")

		-- Spot scrolling reuses skip=0 cache
		plugin:spot({ file = real_file, skip = 0 })
		plugin:spot({ file = real_file, skip = 5 })
		assert_eq(#env.spotted_tables, 2, "spot_table rendered")

		-- Interactive menu zoom '+' (looked up by key, never brittle index) + reset
		plugin:entry({ args = {} })
		local zoomed = env.shown_images[#env.shown_images]
		assert_true(zoomed.url:match("%.zoom%.webp$") ~= nil, "zoom renders persistent slot")
		assert_true(env.files[zoomed.url] ~= nil, "zoom file stays on disk for Ueberzug++")
		assert_true(env.last_magick_args:find("-define filename:literal=true", 1, true) ~= nil, "literal filename guard")
		assert_true(env.last_magick_args:find("-crop 3333x5000+0+0", 1, true) ~= nil, "portrait crop uses 4000x6000")
		assert_true(env.last_magick_args:find("-limit memory 536870912", 1, true) ~= nil, "respects image_alloc")

		plugin:entry({ args = { "zoom", "0" } })
		assert_true(not env.shown_images[#env.shown_images].url:match("%.zoom%.webp$"), "zoom reset renders base cache")

		-- SFTP rejected despite non-nil url.path
		local sftp_job = {
			file = { url = make_url("sftp://nas//photos/remote.nef"), cha = { len = 100, mtime = 1, is_dir = false } },
			area = real_job.area,
			skip = 0,
			sig = 66,
			scope = "tab-1",
		}
		local sdone, serr = plugin:preload(sftp_job)
		assert_eq(sdone, true, "SFTP preload marked complete")
		assert_true(serr and serr.msg:find("non-local", 1, true) ~= nil, "SFTP rejected despite non-nil url.path")
	end)
end)

test("Yazi 26.9.1 contract: rename guards (VFS, dry-run, cancel, dir-only selection, --videos, search://)", function()
	with_yazi_env({
		setup_opts = { rename = { batch_chunk_size = 1 } },
		files = {
			["/shoot/DSC_0001.NEF"] = "RAW_1",
			["/shoot/DSC_0002.NEF"] = "RAW_2",
			["/shoot/CLIP_0001.MOV"] = "VID_1",
			["/shoot/NKSC_PARAM/DSC_0001.NEF.nksc"] = "NKSC_1",
		},
		dirs = { ["/shoot"] = true, ["/shoot/NKSC_PARAM"] = true },
		exif_by_path = {
			["/shoot/DSC_0001.NEF"] = {
				SourceFile = "/shoot/DSC_0001.NEF",
				Make = "NIKON",
				DateTimeOriginal = "2026:05:12 18:11:59",
				SubSecTimeOriginal = "42",
			},
			["/shoot/DSC_0002.NEF"] = {
				SourceFile = "/shoot/DSC_0002.NEF",
				Make = "NIKON",
				DateTimeOriginal = "2026:05:12 18:12:00",
				SubSecTimeOriginal = "01",
			},
			["/shoot/CLIP_0001.MOV"] = { SourceFile = "/shoot/CLIP_0001.MOV", CreationDate = "2026:05:12 18:15:00+09:00" },
		},
	}, function(plugin, env)
		-- VFS cwd rejected
		_G.cx.active.current.cwd = make_url("sftp://nas//photos")
		plugin:entry({ args = { "rename" } })
		assert_eq(env.notifications[#env.notifications].level, "error", "VFS cwd rejected")
		_G.cx.active.current.cwd = make_url("/shoot")

		-- Dry-run & user cancel leave disk untouched
		plugin:entry({ args = { "rename", ["dry-run"] = true } })
		env.confirm_answer = false
		plugin:entry({ args = { "rename" } })
		env.confirm_answer = true
		assert_eq(env.files["/shoot/DSC_0001.NEF"], "RAW_1", "dry-run and cancel leave disk untouched")

		-- Directory-only selection warns without falling back to cwd
		_G.cx.active.selected = { { url = make_url("/shoot/album.jpg"), cha = { is_dir = true } } }
		plugin:entry({ args = { "rename" } })
		assert_eq(env.notifications[#env.notifications].level, "warn", "dir-only selection warns")
		assert_eq(env.files["/shoot/DSC_0001.NEF"], "RAW_1", "cwd untouched on dir-only selection")
		_G.cx.active.selected = {}

		-- --videos filter renames only videos
		plugin:entry({ args = { "rename", videos = true } })
		assert_eq(env.files["/shoot/2026-05-12_181500.MOV"], "VID_1", "video renamed")
		assert_eq(env.files["/shoot/DSC_0001.NEF"], "RAW_1", "photo untouched by --videos")

		-- Selected local files inside virtual search:// + chunked scan (ignores dir & SFTP)
		env.exif_batch_calls = 0
		_G.cx.active.current.cwd = make_url("search://fd/shoot", { is_regular = false, is_search = true, path = "/shoot" })
		_G.cx.active.selected = {
			{
				url = make_url(
					"search://fd/shoot/DSC_0001.NEF",
					{ is_regular = false, is_search = true, path = "/shoot/DSC_0001.NEF" }
				),
				cha = { is_dir = false },
			},
			{
				url = make_url(
					"search://fd/shoot/DSC_0002.NEF",
					{ is_regular = false, is_search = true, path = "/shoot/DSC_0002.NEF" }
				),
				cha = { is_dir = false },
			},
			{ url = make_url("/shoot/album.jpg"), cha = { is_dir = true } },
			{ url = make_url("sftp://nas//photos/remote.nef"), cha = { is_dir = false } },
		}
		plugin:entry({ args = { "rename" } })
		assert_eq(env.exif_batch_calls, 2, "chunked batch scan ran 2 chunks")
		assert_eq(env.files["/shoot/2026-05-12_181159_42.NEF"], "RAW_1", "search:// NEF 1 renamed")
		assert_eq(env.files["/shoot/2026-05-12_181200_01.NEF"], "RAW_2", "search:// NEF 2 renamed")
		assert_eq(env.files["/shoot/NKSC_PARAM/2026-05-12_181159_42.NEF.nksc"], "NKSC_1", "NKSC synced")
	end)
end)

test(
	"Yazi 26.9.1 contract: date-folder grouping pre-scans existing dest dir, relocates NKSC, and cleans empty subdir",
	function()
		with_yazi_env({
			files = {
				["/shoot/DSC_0001.NEF"] = "NEW_RAW",
				["/shoot/NKSC_PARAM/DSC_0001.NEF.nksc"] = "NEW_NKSC",
				["/shoot/2026-05-12/2026-05-12_181159_42.NEF"] = "EARLIER_IMPORT",
			},
			dirs = { ["/shoot"] = true, ["/shoot/NKSC_PARAM"] = true, ["/shoot/2026-05-12"] = true },
			exif_by_path = {
				["/shoot/DSC_0001.NEF"] = {
					SourceFile = "/shoot/DSC_0001.NEF",
					Make = "NIKON",
					DateTimeOriginal = "2026:05:12 18:11:59",
					SubSecTimeOriginal = "42",
				},
			},
		}, function(plugin, env)
			for _, bad_fmt in ipairs({ "../escape", "", true }) do
				local before = #env.notifications
				plugin:entry({ args = { "rename", ["folder-format"] = bad_fmt } })
				assert_eq(#env.notifications, before + 1, "invalid --folder-format notifies")
				assert_eq(env.notifications[#env.notifications].level, "error", "invalid --folder-format errors upfront")
			end

			plugin:entry({ args = { "rename", group = true } })
			assert_eq(
				env.files["/shoot/2026-05-12/2026-05-12_181159_42.NEF"],
				"EARLIER_IMPORT",
				"pre-existing file preserved"
			)
			assert_eq(env.files["/shoot/2026-05-12/2026-05-12_181159_42-1.NEF"], "NEW_RAW", "pre-scan avoided dest collision")
			assert_eq(
				env.files["/shoot/2026-05-12/NKSC_PARAM/2026-05-12_181159_42-1.NEF.nksc"],
				"NEW_NKSC",
				"NKSC relocated with -1"
			)
			assert_eq(env.dirs["/shoot/NKSC_PARAM"], nil, "empty source NKSC_PARAM cleaned up")
		end)
	end
)

test("preview HUD formatting and lightbox HUD mode cycle", function()
	assert_eq(lightbox.next_hud_mode("compact"), "full", "compact -> full")
	assert_eq(lightbox.next_hud_mode("full"), "clean", "full -> clean")
	assert_eq(lightbox.next_hud_mode("clean"), "compact", "clean -> compact")

	local top = preview.format_hud_top(
		{ Model = "NIKON Z 8", FocalLength = "50.0 mm", FNumber = 1.8, ExposureTime = "1/1000", ISO = 100 },
		{ pos = 2, total = 10, selected = true },
		"DSC_0734.NEF",
		1.4
	)
	assert_eq(
		top,
		"[2/10] ● DSC_0734.NEF  ·  NIKON Z 8  ·  50.0 mm  ·  f/1.8  ·  1/1000s  ·  ISO 100  ·  1.4x",
		"top HUD"
	)
	assert_true(preview.format_hud_hints({ filmstrip = false }):find("f Filmstrip", 1, true) ~= nil, "fullscreen hint")
	assert_true(preview.format_hud_hints({ filmstrip = true }):find("f Fullscreen", 1, true) ~= nil, "filmstrip hint")
end)

test(
	"Yazi 26.9.1 contract: Lightbox HUD fullscreen/filmstrip, HUD cycling, zoom, select, help, and error-safe ratio restore",
	function()
		local f1 =
			{ url = make_url("/shoot/DSC_0001.NEF"), name = "DSC_0001.NEF", cha = { len = 100, mtime = 1, is_dir = false } }
		local f2 =
			{ url = make_url("/shoot/DSC_0002.NEF"), name = "DSC_0002.NEF", cha = { len = 100, mtime = 2, is_dir = false } }
		local observed = {}

		with_yazi_env({
			ratio = { 1, 4, 3 },
			folder_files = { f1, f2 },
			setup_opts = { preview = { fields = { "model" }, min_image_height = 6 } },
			exif_by_path = {
				["/shoot/DSC_0001.NEF"] = {
					Make = "NIKON",
					Model = "Z8",
					Orientation = 1,
					JpgFromRaw = "(Binary data 1024 bytes)",
				},
				["/shoot/DSC_0002.NEF"] = {
					Make = "NIKON",
					Model = "Z8",
					Orientation = 1,
					JpgFromRaw = "(Binary data 1024 bytes)",
				},
			},
			which_seq = {
				-- 1. Initially entered fullscreen {0,0,1} + compact HUD (top + bottom = 2 widgets, img h = 18)
				function(env)
					observed.enter_ratio = { _G.rt.mgr.ratio[1], _G.rt.mgr.ratio[2], _G.rt.mgr.ratio[3] }
					observed.compact_widgets = #env.preview_widgets[#env.preview_widgets]
					observed.compact_img_h = env.shown_images[#env.shown_images].rect.h
					return "i" -- cycle compact -> full
				end,
				function(env)
					observed.full_widgets = #env.preview_widgets[#env.preview_widgets]
					observed.full_img_h = env.shown_images[#env.shown_images].rect.h
					return "i" -- cycle full -> clean
				end,
				function(env)
					observed.clean_widgets = #env.preview_widgets[#env.preview_widgets]
					observed.clean_img_h = env.shown_images[#env.shown_images].rect.h
					return "i" -- cycle clean -> compact
				end,
				"f", -- toggle filmstrip {0,1,5}
				function()
					observed.filmstrip_ratio = { _G.rt.mgr.ratio[1], _G.rt.mgr.ratio[2], _G.rt.mgr.ratio[3] }
					return "<Space>" -- toggle selection on f1
				end,
				function(env)
					local top_line = env.preview_widgets[#env.preview_widgets][1]
					observed.selected_hud = top_line._payload[1]._payload
					return "+" -- zoom in
				end,
				function(env)
					observed.zoomed_url = env.shown_images[#env.shown_images].url
					return "j" -- next photo (f2)
				end,
				false, -- unmapped key -> ignored, stays in Lightbox
				"?", -- open non-silent help popup
				"z", -- pick reset zoom inside help popup
				"q", -- exit Lightbox
			},
		}, function(plugin, env)
			env.peek_job = { file = f1, area = { x = 0, y = 0, w = 80, h = 20 }, skip = 0, sig = 77, scope = "tab-1" }
			plugin:entry({ args = { "view" } })

			assert_eq(table.concat(observed.enter_ratio, ","), "0,0,1", "enters fullscreen ratio")
			assert_eq(observed.compact_widgets, 2, "compact HUD renders top + bottom bars")
			assert_eq(observed.compact_img_h, 18, "compact HUD reserves 2 rows")
			assert_eq(observed.full_widgets, 3, "full HUD renders top + EXIF + bottom bars")
			assert_eq(observed.full_img_h, 17, "full HUD reserves top + 1 EXIF + bottom")
			assert_eq(observed.clean_widgets, 0, "clean HUD renders zero overlays")
			assert_eq(observed.clean_img_h, 20, "clean HUD gives full height to photo")
			assert_eq(table.concat(observed.filmstrip_ratio, ","), "0,1,5", "f switches to filmstrip ratio")
			assert_true(observed.selected_hud:find("[1/2] ● DSC_0001.NEF", 1, true) ~= nil, "Space toggles ● indicator")
			assert_true(observed.zoomed_url:match("%.zoom%.webp$") ~= nil, "+ zooms inside Lightbox")
			assert_eq(tostring(_G.cx.active.current.hovered.url), "/shoot/DSC_0002.NEF", "j navigated to next photo")

			local saw_silent, saw_help = false, false
			for _, w in ipairs(env.which_calls) do
				if w.silent then
					saw_silent = true
				else
					saw_help = true
				end
			end
			local resize_count = 0
			for _, ev in ipairs(env.emitted) do
				if ev.action == "app:resize" then
					resize_count = resize_count + 1
				end
			end
			assert_eq(resize_count, 3, "app:resize emitted on enter, filmstrip toggle, and exit")
			assert_true(saw_silent and saw_help, "uses silent Layer::Which for loop and non-silent for ? help")
			assert_eq(table.concat(_G.rt.mgr.ratio, ","), "1,4,3", "original pane ratio restored on exit")
		end)

		-- Empty directory guard: warns and leaves pane ratio untouched without entering Lightbox
		with_yazi_env({
			ratio = { 1, 4, 3 },
			folder_files = {},
		}, function(plugin, env)
			plugin:entry({ args = { "view" } })
			assert_eq(table.concat(_G.rt.mgr.ratio, ","), "1,4,3", "empty dir leaves ratio untouched")
			assert_eq(env.notifications[#env.notifications].level, "warn", "empty dir warns cleanly")
		end)

		-- Error safety: unexpected error inside loop still restores original ratio and notifies
		with_yazi_env({
			ratio = { 2, 3, 4 },
			folder_files = { f1 },
			which_seq = { function() error("simulated crash") end },
		}, function(plugin, env)
			plugin:entry({ args = { "view" } })
			assert_eq(table.concat(_G.rt.mgr.ratio, ","), "2,3,4", "ratio restored even after crash")
			assert_eq(env.notifications[#env.notifications].level, "error", "crash surfaced as error notification")
		end)
	end
)

-- ---------------------------------------------------------------------------
-- 4. Native Nikon .nksc codec & Lightbox/mark Yazi 26.9.1 contract tests
-- ---------------------------------------------------------------------------
test(
	"nksc Base64, byte-preserving surgical patch, attribute/legacy forms, custom labels, and corruption guards",
	function()
		local cfg = config.resolve()

		-- Base64 round-trip across padding cases + 76-char &#xA; wrapping + malformed rejection
		for _, sample in ipairs({ "", "A", "AB", "ABC", "\239\187\191<?xpacket?>", string.rep("NikonNXStudio!", 12) }) do
			local enc = nksc.base64_encode(sample, 76, "&#xA;")
			local dec, err = nksc.base64_decode(enc)
			assert_eq(err, nil, "base64 decode succeeds")
			assert_eq(dec, sample, "base64 round-trip matches")
		end
		assert_eq(select(1, nksc.base64_decode("not!valid!")), nil, "rejects invalid base64 chars")
		assert_eq(select(1, nksc.base64_decode("ABC")), nil, "rejects invalid base64 length")

		-- Realistic Nikon NX Studio .nksc with NineEdits, Trim, GPS, MicrosoftPhoto:Rating, and dc:subject
		local nine_edits = "&lt;DevelopSettings exposure=&quot;+0.50&quot; curve=&quot;100%25&quot;/&gt;"
		local inner_xmp = table.concat({
			'<?xpacket begin="\239\187\191" id="W5M0MpCehiHzreSzNTczkc9d"?>',
			'<x:xmpmeta xmlns:x="adobe:ns:meta/">',
			' <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">',
			'  <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"',
			'    xmlns:MicrosoftPhoto="http://ns.microsoft.com/photo/1.2/"',
			'    xmlns:dc="http://purl.org/dc/elements/1.1/">',
			"   <xmp:Rating>2</xmp:Rating>",
			"   <MicrosoftPhoto:Rating>25</MicrosoftPhoto:Rating>",
			"   <dc:subject><rdf:Bag><rdf:li>Kyoto</rdf:li></rdf:Bag></dc:subject>",
			"  </rdf:Description>",
			" </rdf:RDF>",
			"</x:xmpmeta>",
			'<?xpacket end="w"?>',
		}, "\n")
		local real_nksc = table.concat({
			'<?xpacket begin="\239\187\191" id="W5M0MpCehiHzreSzNTczkc9d"?>',
			'<x:xmpmeta xmlns:x="adobe:ns:meta/">',
			' <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">',
			'  <rdf:Description rdf:about=""',
			'    xmlns:sdc="http://ns.nikon.com/sdc/1.0/"',
			'    xmlns:ast="http://ns.nikon.com/asteroid/1.0/"',
			'    xmlns:astype="http://ns.nikon.com/asteroid/Types/1.0/"',
			'    xmlns:nine="http://ns.nikon.com/nine/1.0/">',
			"   <sdc:about>nikon sidecar/1.0</sdc:about>",
			'   <ast:XMLPackets rdf:parseType="Resource">',
			"    <rdf:value>" .. nksc.base64_encode(inner_xmp, 76, "&#xA;") .. "</rdf:value>",
			"    <astype:Type>Binary</astype:Type>",
			"   </ast:XMLPackets>",
			"   <ast:GPSLatitude>35,41.37N</ast:GPSLatitude>",
			"   <nine:Label>0</nine:Label>",
			"   <nine:Rating>2</nine:Rating>",
			"   <nine:NineEdits>" .. nine_edits .. "</nine:NineEdits>",
			"   <nine:Trim>10,20,3000,2000</nine:Trim>",
			"  </rdf:Description>",
			" </rdf:RDF>",
			"</x:xmpmeta>",
			'<?xpacket end="w"?>',
		}, "\n")

		-- Patch rating=4, label=1 -> preserves NineEdits/Trim/GPS/dc:subject byte-for-byte & updates MicrosoftPhoto:Rating
		local patched, perr = nksc.patch(real_nksc, { rating = 4, label = 1 }, cfg)
		assert_eq(perr, nil, "patch succeeds")
		assert_true(
			patched:find("<nine:NineEdits>" .. nine_edits .. "</nine:NineEdits>", 1, true) ~= nil,
			"NineEdits intact"
		)
		assert_true(patched:find("<nine:Trim>10,20,3000,2000</nine:Trim>", 1, true) ~= nil, "Trim intact")
		assert_true(patched:find("<ast:GPSLatitude>35,41.37N</ast:GPSLatitude>", 1, true) ~= nil, "GPS intact")
		assert_true(patched:find("<nine:Rating>4</nine:Rating>", 1, true) ~= nil, "nine:Rating updated")
		assert_true(patched:find("<nine:Label>1</nine:Label>", 1, true) ~= nil, "nine:Label updated")
		local val_b64 = patched:match("<rdf:value>(.-)</rdf:value>")
		assert_true(val_b64:find("&#xA;", 1, true) ~= nil, "Base64 wrapped with &#xA;")
		local dec_inner = nksc.base64_decode(val_b64)
		assert_true(dec_inner:find("<xmp:Rating>4</xmp:Rating>", 1, true) ~= nil, "embedded xmp:Rating synced")
		assert_true(dec_inner:find("<xmp:Label>Red</xmp:Label>", 1, true) ~= nil, "embedded xmp:Label synced")
		assert_true(dec_inner:find("<MicrosoftPhoto:Rating>75</MicrosoftPhoto:Rating>", 1, true) ~= nil, "MS rating synced")
		assert_true(dec_inner:find("<rdf:li>Kyoto</rdf:li>", 1, true) ~= nil, "embedded dc:subject preserved")

		local parsed = nksc.parse(patched, cfg)
		assert_eq(parsed.rating, 4, "parsed rating")
		assert_eq(parsed.label, 1, "parsed label")
		assert_eq(parsed.label_name, "Red", "parsed label_name")
		assert_eq(nksc.format_rating(4), "★★★★☆", "format 4 stars")
		assert_eq(nksc.format_rating(-1), "✕ Rejected", "format rejected")
		assert_eq(nksc.format_label(1, cfg), "[1 Red]", "format label")

		-- Reject (-1) + clear label (0) removes xmp:Label and sets nine:Label=0
		local rejected = nksc.patch(patched, { rating = -1, label = 0 }, cfg)
		local rej_parsed = nksc.parse(rejected, cfg)
		assert_eq(rej_parsed.rating, -1, "rejected rating")
		assert_eq(rej_parsed.label, 0, "label cleared")
		assert_eq(rej_parsed.label_name, nil, "label_name cleared")
		local rej_inner = nksc.base64_decode(rejected:match("<rdf:value>(.-)</rdf:value>"))
		assert_eq(rej_inner:find("xmp:Label", 1, true), nil, "xmp:Label removed on clear")
		assert_true(
			rej_inner:find("<MicrosoftPhoto:Rating>0</MicrosoftPhoto:Rating>", 1, true) ~= nil,
			"MS rating 0 on reject"
		)

		-- Attribute-form XMP + custom XML-special label name + missing ast:XMLPackets injection
		local custom_cfg = config.resolve({ nksc = { labels = { [1] = "Keep & Edit" } } })
		assert_eq(nksc.format_label(1, custom_cfg), "[1 Keep & Edit]", "custom label 1")
		assert_eq(nksc.format_label(2, custom_cfg), "[2 Orange]", "unset slots fall back to NX Studio defaults")

		local attr_inner = '<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
			.. '<rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="3" xmp:Label="Blue"/></rdf:RDF></x:xmpmeta>'
		local attr_doc = '<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" '
			.. 'xmlns:ast="http://ns.nikon.com/asteroid/1.0/" xmlns:nine="http://ns.nikon.com/nine/1.0/" nine:Rating="0" nine:Label="0">'
			.. '<ast:XMLPackets rdf:parseType="Resource"><rdf:value>'
			.. nksc.base64_encode(attr_inner)
			.. "</rdf:value></ast:XMLPackets></rdf:Description></rdf:RDF>"
		local ap = nksc.parse(attr_doc, cfg)
		assert_eq(ap.rating, 3, "attribute xmp:Rating read over zero nine:Rating")
		assert_eq(ap.label, 6, "attribute xmp:Label='Blue' mapped to slot 6")
		local patched_attr = nksc.patch(attr_doc, { label = 1 }, custom_cfg)
		local ap2 = nksc.parse(patched_attr, custom_cfg)
		assert_eq(ap2.label, 1, "attribute label updated")
		assert_eq(ap2.label_name, "Keep & Edit", "XML-escaped custom label round-trips")

		-- Multi-<rdf:Description> XMP: reads/updates attribute on 2nd Description without duplicating,
		-- and binds newly declared xmlns:xmp to the exact target Description (never a self-closing sibling).
		local multi_inner = '<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
			.. '<rdf:Description rdf:about="" xmlns:exif="http://ns.adobe.com/exif/1.0/"/>'
			.. '<rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="4"/>'
			.. "</rdf:RDF></x:xmpmeta>"
		local multi_doc = '<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" '
			.. 'xmlns:ast="http://ns.nikon.com/asteroid/1.0/" xmlns:nine="http://ns.nikon.com/nine/1.0/" nine:Rating="0">'
			.. '<ast:XMLPackets rdf:parseType="Resource"><rdf:value>'
			.. nksc.base64_encode(multi_inner)
			.. "</rdf:value></ast:XMLPackets></rdf:Description></rdf:RDF>"
		assert_eq(nksc.parse(multi_doc, cfg).rating, 4, "reads xmp:Rating attribute on 2nd rdf:Description")
		local multi_patched = nksc.patch(multi_doc, { rating = 5 }, cfg)
		local multi_dec = nksc.base64_decode(multi_patched:match("<rdf:value>(.-)</rdf:value>"))
		assert_true(multi_dec:find('xmp:Rating="5"', 1, true) ~= nil, "updates 2nd rdf:Description attribute in-place")
		assert_eq(multi_dec:find('xmp:Rating="4"', 1, true), nil, "no stale xmp:Rating left behind")
		assert_eq(select(2, multi_dec:gsub("xmp:Rating", "")), 1, "exactly one xmp:Rating in XMP packet")

		local split_inner = '<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
			.. '<rdf:Description rdf:about="" xmlns:exif="http://ns.adobe.com/exif/1.0/"/>'
			.. '<rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>T</dc:title></rdf:Description>'
			.. "</rdf:RDF></x:xmpmeta>"
		local split_doc = '<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" '
			.. 'xmlns:ast="http://ns.nikon.com/asteroid/1.0/" xmlns:nine="http://ns.nikon.com/nine/1.0/">'
			.. '<ast:XMLPackets rdf:parseType="Resource"><rdf:value>'
			.. nksc.base64_encode(split_inner)
			.. "</rdf:value></ast:XMLPackets></rdf:Description></rdf:RDF>"
		local split_patched = nksc.patch(split_doc, { rating = 3, label = 2 }, cfg)
		local split_dec = nksc.base64_decode(split_patched:match("<rdf:value>(.-)</rdf:value>"))
		local first_desc = split_dec:match("<rdf:Description[^>]-/>")
		local second_desc = split_dec:match("<rdf:Description[^>]->.-</rdf:Description>")
		assert_eq(first_desc:find("xmlns:xmp", 1, true), nil, "xmlns:xmp NOT misplaced onto self-closing 1st sibling")
		assert_true(
			second_desc:find('xmlns:xmp="http://ns.adobe.com/xap/1.0/"', 1, true) ~= nil,
			"xmlns:xmp on target 2nd Description"
		)
		assert_true(
			second_desc:find("<xmp:Rating>3</xmp:Rating>", 1, true) ~= nil,
			"xmp:Rating inside target 2nd Description"
		)
		assert_true(
			second_desc:find("<xmp:Label>Orange</xmp:Label>", 1, true) ~= nil,
			"xmp:Label inside target 2nd Description"
		)

		-- Sidecar without ast:XMLPackets injects packet while preserving edits
		local minimal_nine = '<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
			.. '<rdf:Description rdf:about="" xmlns:nine="http://ns.nikon.com/nine/1.0/">'
			.. "<nine:Rating>1</nine:Rating><nine:NineEdits>KEEP_ME</nine:NineEdits></rdf:Description></rdf:RDF>"
		local upgraded = nksc.patch(minimal_nine, { label = 9 }, cfg)
		assert_true(upgraded:find("<nine:NineEdits>KEEP_ME</nine:NineEdits>", 1, true) ~= nil, "edits kept on upgrade")
		assert_eq(nksc.parse(upgraded, cfg).rating, 1, "existing rating kept in injected XMLPackets")
		assert_eq(nksc.parse(upgraded, cfg).label, 9, "new label applied")

		-- Fresh creation & corruption fail-safe
		local fresh = nksc.create_document({ rating = 5, label = 9 }, cfg)
		local fp = nksc.parse(fresh, cfg)
		assert_eq(fp.rating, 5, "fresh doc rating")
		assert_eq(fp.label, 9, "fresh doc label")
		assert_eq(select(1, nksc.patch("<not-rdf/>", { rating = 1 }, cfg)), nil, "corrupt XML rejected")
		assert_eq(
			select(
				1,
				nksc.patch(real_nksc:gsub("<rdf:value>.-</rdf:value>", "<rdf:value>!!!BAD!!!</rdf:value>"), { rating = 1 }, cfg)
			),
			nil,
			"corrupt Base64 rejected without overwriting"
		)
	end
)

test(
	"Yazi 26.9.1 contract: Lightbox NKSC rating/label HUD refresh, 3-pane/spot omit-empty, batch mark, and media/VFS guards",
	function()
		local f1 =
			{ url = make_url("/shoot/DSC_0001.NEF"), name = "DSC_0001.NEF", cha = { len = 100, mtime = 1, is_dir = false } }
		local f2 =
			{ url = make_url("/shoot/DSC_0002.NEF"), name = "DSC_0002.NEF", cha = { len = 100, mtime = 2, is_dir = false } }
		local vid =
			{ url = make_url("/shoot/CLIP_01.MP4"), name = "CLIP_01.MP4", cha = { len = 100, mtime = 3, is_dir = false } }
		local txt =
			{ url = make_url("/shoot/notes.txt"), name = "notes.txt", cha = { len = 10, mtime = 4, is_dir = false } }
		local observed = {}

		with_yazi_env({
			ratio = { 1, 4, 3 },
			files = {
				["/shoot/DSC_0001.NEF"] = "RAW_1",
				["/shoot/DSC_0002.NEF"] = "RAW_2",
				["/shoot/CLIP_01.MP4"] = "VID_1",
				["/shoot/notes.txt"] = "TXT",
			},
			dirs = { ["/shoot"] = true, ["/cache"] = true },
			folder_files = { f1, f2 },
			exif_by_path = {
				["/shoot/DSC_0001.NEF"] = {
					Make = "NIKON",
					Model = "Z8",
					Orientation = 1,
					JpgFromRaw = "(Binary data 1024 bytes)",
				},
				["/shoot/DSC_0002.NEF"] = {
					Make = "NIKON",
					Model = "Z8",
					Orientation = 1,
					JpgFromRaw = "(Binary data 1024 bytes)",
				},
			},
			which_seq = {
				"4", -- rate 4 stars -> creates NKSC_PARAM/DSC_0001.NEF.nksc
				function(env)
					observed.after_rate4 = env.preview_widgets[#env.preview_widgets][1]._payload[1]._payload
					return "c" -- open color label picker
				end,
				"1", -- pick label 1 (Red)
				function(env)
					observed.after_label1 = env.preview_widgets[#env.preview_widgets][1]._payload[1]._payload
					return "x" -- mark rejected (-1)
				end,
				function(env)
					observed.after_reject = env.preview_widgets[#env.preview_widgets][1]._payload[1]._payload
					return "0" -- clear rating (keeps label 1)
				end,
				function(env)
					observed.after_clear = env.preview_widgets[#env.preview_widgets][1]._payload[1]._payload
					return "q" -- exit Lightbox
				end,
			},
		}, function(plugin, env)
			local job = { file = f1, area = { x = 0, y = 0, w = 100, h = 24 }, skip = 0, sig = 88, scope = "tab-1" }
			env.peek_job = job

			-- Unrated 3-pane preview omits Rating & Label rows (default 10 EXIF rows, not 12)
			plugin:peek(job)
			local unrated_lines = env.preview_widgets[#env.preview_widgets][1]._payload
			assert_eq(#unrated_lines, 10, "unrated 3-pane preview omits empty rating/label rows")

			-- Enter Lightbox and run 4 -> c+1 -> x -> 0 -> q
			plugin:entry({ args = { "view" } })
			assert_true(observed.after_rate4:find("★★★★☆", 1, true) ~= nil, "HUD updates immediately on key 4")
			assert_true(
				observed.after_label1:find("★★★★☆  ·  [1 Red]", 1, true) ~= nil,
				"HUD shows rating + label"
			)
			assert_true(observed.after_reject:find("✕ Rejected  ·  [1 Red]", 1, true) ~= nil, "HUD shows rejected")
			assert_eq(observed.after_clear:find("★", 1, true), nil, "key 0 clears stars")
			assert_true(observed.after_clear:find("[1 Red]", 1, true) ~= nil, "key 0 preserves color label")

			-- Sidecar created atomically with zero leftover .tmp files
			local sc1 = "/shoot/NKSC_PARAM/DSC_0001.NEF.nksc"
			assert_true(env.files[sc1] ~= nil, "NKSC sidecar written")
			for p in pairs(env.files) do
				assert_eq(p:find("%.tmp"), nil, "no leftover temp file: " .. p)
			end

			-- After exiting Lightbox, 3-pane preview shows Label (11 rows: Label + 10 EXIF, omitting cleared Rating)
			local rated_lines = env.preview_widgets[#env.preview_widgets][1]._payload
			assert_eq(#rated_lines, 11, "3-pane preview shows active Label and omits empty Rating")

			-- Spotter displays Label row
			plugin:spot({ file = f1, skip = 0 })
			local spot_rows = env.spotted_tables[#env.spotted_tables]._payload
			local saw_spot_label = false
			for _, row in ipairs(spot_rows) do
				if type(row._payload) == "table" and row._payload[1] == "  Label:" and row._payload[2] == "[1 Red]" then
					saw_spot_label = true
				end
			end
			assert_true(saw_spot_label, "Spotter displays NKSC Label")

			-- Batch `mark` across mixed local + SFTP selection updates local files and reports skipped non-local count
			local remote = { url = make_url("sftp://nas//photos/remote.nef"), cha = { len = 10, mtime = 1, is_dir = false } }
			_G.cx.active.selected = { f1, f2, remote }
			plugin:entry({ args = { "mark", rating = 5, label = 9 } })
			local p1 = nksc.parse(env.files["/shoot/NKSC_PARAM/DSC_0001.NEF.nksc"], config.resolve())
			local p2 = nksc.parse(env.files["/shoot/NKSC_PARAM/DSC_0002.NEF.nksc"], config.resolve())
			assert_eq(p1.rating, 5, "batch mark updated f1 rating")
			assert_eq(p1.label, 9, "batch mark updated f1 label")
			assert_eq(p2.rating, 5, "batch mark created f2 NKSC rating")
			assert_eq(p2.label, 9, "batch mark created f2 NKSC label")
			local batch_notice = env.notifications[#env.notifications]
			assert_eq(batch_notice.level, "warn", "mixed local+SFTP batch mark warns about skipped non-local")
			assert_true(batch_notice.content:find("1 non-local skipped", 1, true) ~= nil, "reports skipped non-local count")
			_G.cx.active.selected = {}

			-- EXIF-less JPEG with NKSC rating shows only Rating row (zero empty '—' EXIF placeholder rows)
			local bare_jpg =
				{ url = make_url("/shoot/bare.jpg"), name = "bare.jpg", cha = { len = 50, mtime = 5, is_dir = false } }
			env.files["/shoot/bare.jpg"] = "JPEG_NO_EXIF"
			_G.cx.active.current.hovered = bare_jpg
			plugin:entry({ args = { "mark", rating = 3 } })
			plugin:peek({ file = bare_jpg, area = job.area, skip = 0, sig = 89, scope = "tab-1" })
			local bare_lines = env.preview_widgets[#env.preview_widgets][1]._payload
			assert_eq(#bare_lines, 1, "EXIF-less rated JPEG renders only Rating row without 10 placeholder rows")

			-- Video allows rating, rejects color label (per Nikon NX Studio spec)
			_G.cx.active.current.hovered = vid
			plugin:entry({ args = { "mark", rating = 3 } })
			assert_eq(
				nksc.parse(env.files["/shoot/NKSC_PARAM/CLIP_01.MP4.nksc"], config.resolve()).rating,
				3,
				"video rating written"
			)
			plugin:entry({ args = { "mark", label = 2 } })
			assert_eq(env.notifications[#env.notifications].level, "error", "video color label rejected")

			-- Non-media & SFTP VFS targets rejected without creating sidecars
			_G.cx.active.current.hovered = txt
			plugin:entry({ args = { "mark", rating = 1 } })
			assert_eq(env.files["/shoot/NKSC_PARAM/notes.txt.nksc"], nil, "non-media file rejected")
			_G.cx.active.current.hovered = remote
			plugin:entry({ args = { "mark", rating = 1 } })
			assert_eq(env.notifications[#env.notifications].level, "warn", "SFTP VFS file rejected")
		end)

		-- Writer-level data-loss guard: existing unreadable / read-error / empty .nksc inside writable NKSC_PARAM
		-- must NEVER invoke fs.rename or overwrite original NX Studio bytes.
		local original_bytes = "<nine:NineEdits>PRECIOUS_NX_STUDIO_EDITS</nine:NineEdits>"
		local sc_path = "/shoot/NKSC_PARAM/DSC_0001.NEF.nksc"
		with_yazi_env({
			files = {
				["/shoot/DSC_0001.NEF"] = "RAW_1",
				[sc_path] = original_bytes,
			},
			dirs = { ["/shoot"] = true, ["/shoot/NKSC_PARAM"] = true },
		}, function(_plugin, env)
			local cfg = config.resolve()
			local rename_calls = 0
			local orig_rename = _G.fs.rename
			_G.fs.rename = function(a, b)
				rename_calls = rename_calls + 1
				return orig_rename(a, b)
			end
			local mock_io_open = io.open

			-- 1. Permission denied on existing sidecar while NKSC_PARAM is writable
			io.open = function(path, mode)
				if path == sc_path then
					return nil, "Permission denied"
				end
				return mock_io_open(path, mode)
			end
			local ok1, err1 = nksc.write("/shoot/DSC_0001.NEF", { rating = 5 }, cfg)
			assert_eq(ok1, nil, "permission denied refuses to overwrite")
			assert_true(tostring(err1):find("Permission denied", 1, true) ~= nil, "surfaces open error")
			assert_eq(rename_calls, 0, "fs.rename NOT called on permission denied")
			assert_eq(env.files[sc_path], original_bytes, "original sidecar bytes untouched after EACCES")

			-- 2. I/O read error after opening existing sidecar
			io.open = function(path, mode)
				if path == sc_path then
					return { read = function() return nil, "Input/output error" end, close = function() end }
				end
				return mock_io_open(path, mode)
			end
			local ok2, err2 = nksc.write("/shoot/DSC_0001.NEF", { rating = 4 }, cfg)
			assert_eq(ok2, nil, "read error refuses to overwrite")
			assert_true(tostring(err2):find("Input/output error", 1, true) ~= nil, "surfaces read error")
			assert_eq(rename_calls, 0, "fs.rename NOT called on read error")
			assert_eq(env.files[sc_path], original_bytes, "original sidecar bytes untouched after EIO")

			-- 3. Existing 0-byte empty sidecar inside writable NKSC_PARAM
			io.open = mock_io_open
			env.files[sc_path] = ""
			local ok3, err3 = nksc.write("/shoot/DSC_0001.NEF", { rating = 3 }, cfg)
			assert_eq(ok3, nil, "existing empty sidecar refuses to overwrite")
			assert_true(tostring(err3):find("empty", 1, true) ~= nil, "explains empty sidecar refusal")
			assert_eq(rename_calls, 0, "fs.rename NOT called on existing empty sidecar")
			assert_eq(env.files[sc_path], "", "existing empty sidecar left untouched")

			-- 4. Directory with photo-like name (album.jpg/) and missing source file rejected at single write boundary
			env.dirs["/shoot/album.jpg"] = true
			local ok4, err4 = nksc.write("/shoot/album.jpg", { rating = 5 }, cfg)
			assert_eq(ok4, nil, "directory named album.jpg rejected")
			assert_true(tostring(err4):find("directory", 1, true) ~= nil, "explains directory rejection")
			assert_eq(env.files["/shoot/NKSC_PARAM/album.jpg.nksc"], nil, "no sidecar created for directory")
			local ok5 = nksc.write("/shoot/missing.nef", { rating = 5 }, cfg)
			assert_eq(ok5, nil, "missing source media file rejected")
			assert_eq(rename_calls, 0, "fs.rename never called for directory or missing source")
		end)
	end
)

-- ---------------------------------------------------------------------------
-- 5. Hardening regression suite (external audit items 01-09 + real-disk tests)
-- ---------------------------------------------------------------------------
test(
	"audit 01/02/03/05/08/09: identity, rollback safety, 11+ burst idempotency, calendar, shared XMP, and cycle termination",
	function()
		-- 01: Case-sensitive file identity with lowercase_ext=true (both planner and commit_ops temp-hop guard)
		local lower_cfg = config.resolve({ rename = { lowercase_ext = true } })
		local case_plan = rename.plan(
			{ make_asset("/shoot", "2026-05-12_181159.JPG", "photo", { "2026-05-12_181159.JPG", "2026-05-12_181159.jpg" }) },
			{
				["/shoot/2026-05-12_181159.JPG"] = { Make = "NIKON", DateTimeOriginal = "2026:05:12 18:11:59" },
				["/shoot/2026-05-12_181159.jpg"] = { Make = "SONY", DateTimeOriginal = "2020:01:01 00:00:00" },
			},
			{ ["/shoot/2026-05-12_181159.JPG"] = true, ["/shoot/2026-05-12_181159.jpg"] = true },
			lower_cfg
		)
		assert_eq(
			case_plan.logical_ops[1].to,
			"/shoot/2026-05-12_181159-1.jpg",
			"01: avoids clobbering existing lowercase jpg"
		)

		-- Case-only rename without conflict hops through a temp file so commit_ops enforces one universal no-overwrite rule
		local case_only_ops = rename.resolve_execution_order(
			{ { from = "/shoot/A.JPG", to = "/shoot/A.jpg", kind = "photo" } },
			{ ["/shoot/A.JPG"] = true }
		)
		assert_eq(#case_only_ops, 2, "01: case-only rename expands into 2-step temp hop")

		-- 02: Rollback refuses to overwrite new concurrent file at original path and reports unrecovered paths
		local rb_fs = create_mock_fs({ ["/d/A.NEF"] = "ORIG_A", ["/d/B.NEF"] = "ORIG_B" })
		local calls = 0
		local rb_res = rename.commit_ops({
			{ from = "/d/A.NEF", to = "/d/A_NEW.NEF", kind = "photo" },
			{ from = "/d/B.NEF", to = "/d/B_NEW.NEF", kind = "photo" },
		}, {
			stat = function(p) return rb_fs:stat(p) end,
			rename = function(a, b)
				calls = calls + 1
				if calls == 1 then
					local ok = rb_fs:rename(a, b, false)
					rb_fs.files["/d/A.NEF"] = "NEW_CONCURRENT_FILE" -- external writer occupies A after step 1
					return ok
				elseif calls == 2 then
					return false, "simulated EIO"
				end
				return rb_fs:rename(a, b, false)
			end,
		})
		assert_eq(rb_res.ok, false, "02: commit aborted on step 2")
		assert_eq(rb_res.rollback_failed, 1, "02: rollback refused to overwrite concurrent file")
		assert_eq(#rb_res.unrecovered, 1, "02: lists unrecovered path")
		assert_eq(rb_res.unrecovered[1].from, "/d/A_NEW.NEF", "02: unrecovered current location")
		assert_eq(rb_res.unrecovered[1].to, "/d/A.NEF", "02: unrecovered intended restore path")
		assert_eq(rb_fs.files["/d/A.NEF"], "NEW_CONCURRENT_FILE", "02: new concurrent file preserved")
		assert_eq(rb_fs.files["/d/A_NEW.NEF"], "ORIG_A", "02: original moved file preserved")

		-- Non-NotFound stat error aborts commit upfront without calling rename
		local stat_err_renames = 0
		local stat_err_res = rename.commit_ops({ { from = "/d/A.NEF", to = "/d/B.NEF", kind = "photo" } }, {
			stat = function() return nil, "Permission denied" end,
			rename = function()
				stat_err_renames = stat_err_renames + 1
				return true
			end,
		})
		assert_eq(stat_err_res.ok, false, "02: stat error aborts commit")
		assert_eq(stat_err_renames, 0, "02: rename never invoked when stat errors")

		-- 03: 11+ same-second burst idempotency, deleted middle shot, and newly added shot
		local burst_names, burst_meta, burst_existing = {}, {}, {}
		for i = 0, 10 do
			local name = i == 0 and "2026-05-12_181159_42.NEF" or string.format("2026-05-12_181159_42-%d.NEF", i)
			burst_names[#burst_names + 1] = name
			burst_meta["/burst/" .. name] =
				{ Make = "NIKON", DateTimeOriginal = "2026:05:12 18:11:59", SubSecTimeOriginal = "42" }
			burst_existing["/burst/" .. name] = true
		end
		local burst_assets = {}
		for _, n in ipairs(burst_names) do
			burst_assets[#burst_assets + 1] = make_asset("/burst", n, "photo", burst_names)
		end
		local burst_plan = rename.plan(burst_assets, burst_meta, burst_existing, config.resolve())
		assert_eq(#burst_plan.ops, 0, "03: 11-shot burst second run emits 0 ops")
		assert_eq(burst_plan.counts.unchanged, 11, "03: all 11 burst shots recognized unchanged")

		-- Delete middle shot (-2) and add one new unrenamed shot -> existing shots untouched, new shot takes -2
		local gap_names, gap_assets, gap_meta, gap_existing = {}, {}, {}, {}
		for _, n in ipairs(burst_names) do
			if n ~= "2026-05-12_181159_42-2.NEF" then
				gap_names[#gap_names + 1] = n
				gap_meta["/burst/" .. n] = burst_meta["/burst/" .. n]
				gap_existing["/burst/" .. n] = true
			end
		end
		gap_names[#gap_names + 1] = "DSC_9999.NEF"
		gap_meta["/burst/DSC_9999.NEF"] =
			{ Make = "NIKON", DateTimeOriginal = "2026:05:12 18:11:59", SubSecTimeOriginal = "42" }
		gap_existing["/burst/DSC_9999.NEF"] = true
		for _, n in ipairs(gap_names) do
			gap_assets[#gap_assets + 1] = make_asset("/burst", n, "photo", gap_names)
		end
		local gap_plan = rename.plan(gap_assets, gap_meta, gap_existing, config.resolve())
		assert_eq(#gap_plan.logical_ops, 1, "03: only newly added shot is renamed; existing -3..-10 stay untouched")
		assert_eq(gap_plan.logical_ops[1].to, "/burst/2026-05-12_181159_42-2.NEF", "03: new shot fills freed -2 slot")

		-- 05: Calendar validation rejects 2026-02-30 and falls back to valid CreateDate (or skips invalid clock)
		local cal_plan = rename.plan({
			make_asset("/cal", "BAD_DTO.NEF", "photo", { "BAD_DTO.NEF", "BAD_CLK.NEF" }),
			make_asset("/cal", "BAD_CLK.NEF", "photo", { "BAD_DTO.NEF", "BAD_CLK.NEF" }),
		}, {
			["/cal/BAD_DTO.NEF"] = { DateTimeOriginal = "2026:02:30 10:00:00", CreateDate = "2026:03:01 12:34:56" },
			["/cal/BAD_CLK.NEF"] = { DateTimeOriginal = "2026:05:12 25:61:00" },
		}, { ["/cal/BAD_DTO.NEF"] = true, ["/cal/BAD_CLK.NEF"] = true }, config.resolve())
		assert_eq(#cal_plan.logical_ops, 1, "05: invalid calendar date falls back; invalid clock skipped")
		assert_eq(cal_plan.logical_ops[1].new_name, "2026-03-01_123456.NEF", "05: fell back to valid CreateDate")
		assert_eq(cal_plan.counts.skipped, 1, "05: invalid clock skipped")

		-- 08: Shared stem XMP across RAW and JPG with 1s timestamp difference is flagged ambiguous instead of stolen by JPG
		local amb_names = { "IMG.JPG", "IMG.NEF", "IMG.xmp" }
		local amb_plan = rename.plan({
			make_asset("/amb", "IMG.JPG", "photo", amb_names),
			make_asset("/amb", "IMG.NEF", "photo", amb_names),
		}, {
			["/amb/IMG.JPG"] = { DateTimeOriginal = "2026:05:12 18:11:59" },
			["/amb/IMG.NEF"] = { DateTimeOriginal = "2026:05:12 18:12:00" },
		}, { ["/amb/IMG.JPG"] = true, ["/amb/IMG.NEF"] = true, ["/amb/IMG.xmp"] = true }, config.resolve())
		assert_eq(#amb_plan.ops, 0, "08: ambiguous shared XMP does not move either file")
		assert_eq(amb_plan.counts.conflicts, 2, "08: both ambiguous groups reported as conflicts")
		assert_true(
			amb_plan.conflicts[1].reason:find("ambiguous shared sidecar", 1, true) ~= nil,
			"08: clear conflict reason"
		)

		-- 09: Permanently blocked target terminates immediately (zero infinite temp loop)
		local blocked_ordered, blocked_ops = rename.resolve_execution_order({
			{ from = "/blk/A.NEF", to = "/blk/B.NEF", kind = "photo" },
			{ from = "/blk/C.NEF", to = "/blk/A.NEF", kind = "photo" },
		}, { ["/blk/A.NEF"] = true, ["/blk/B.NEF"] = true, ["/blk/C.NEF"] = true })
		assert_eq(#blocked_ordered, 0, "09: blocked chain does not emit runaway temp hops")
		assert_eq(#blocked_ops, 2, "09: returns blocked ops cleanly instead of looping")
	end
)

test(
	"audit 04/06/07: sidecar missing-subdir isolation, exif preview tag fallback, and direct-image cacheless preview",
	function()
		-- 04: Missing NKSC_PARAM (subdir_indices.NKSC_PARAM == false) must NEVER fall back to parent dir_index
		local cfg = config.resolve()
		local scs = sidecar.discover(
			"/shoot",
			"DSC_0001.NEF",
			sidecar.active_rules(cfg),
			sidecar.index_names({ "DSC_0001.NEF", "DSC_0001.NEF.nksc" }),
			{ NKSC_PARAM = false }
		)
		assert_eq(#scs, 0, "04: parent-dir .nksc is never fabricated as NKSC_PARAM/<file>.nksc")

		-- Unreadable sidecar subdir propagates error instead of pretending subdir is absent
		local idx, idx_err = sidecar.build_dir_index("/shoot", sidecar.active_rules(cfg), function(p)
			if p == "/shoot" then
				return { { path = "/shoot/DSC_0001.NEF", name = "DSC_0001.NEF" } }, { "DSC_0001.NEF" }
			end
			return nil, "Permission denied"
		end)
		assert_eq(idx, nil, "04: unreadable NKSC_PARAM aborts indexing")
		assert_true(tostring(idx_err):find("Permission denied", 1, true) ~= nil, "04: surfaces subdir permission error")

		-- 06 & 07 inside strict Yazi 26.9.1 contract harness
		with_yazi_env({
			files = { ["/shoot/photo.jpg"] = "JPEG_BYTES", ["/shoot/raw.nef"] = "RAW_BYTES" },
			dirs = { ["/shoot"] = true, ["/cache"] = true },
		}, function(plugin, env)
			-- 06: preferred_tag fails -> falls back to PreviewImage
			local orig_cmd = _G.Command
			local tried_tags = {}
			_G.Command = function(bin)
				local cmd = { _bin = bin, _args = {} }
				function cmd:arg(a)
					for _, x in ipairs(type(a) == "table" and a or { a }) do
						self._args[#self._args + 1] = x
					end
					return self
				end
				function cmd:output()
					local tag = self._args[2]
					tried_tags[#tried_tags + 1] = tag
					if tag == "-JpgFromRaw" then
						return { status = { success = false, code = 1 }, stdout = "", stderr = "corrupt tag" }
					end
					return { status = { success = true, code = 0 }, stdout = "FALLBACK_JPEG", stderr = "" }
				end
				return cmd
			end
			local bytes, ext_err = exif.extract_preview("/shoot/raw.nef", cfg, "JpgFromRaw")
			_G.Command = orig_cmd
			assert_eq(ext_err, nil, "06: fallback extraction succeeds")
			assert_eq(bytes, "FALLBACK_JPEG", "06: returned PreviewImage bytes")
			assert_eq(table.concat(tried_tags, ","), "-JpgFromRaw,-PreviewImage", "06: tried preferred then fallback tag")

			-- 07: When ya.file_cache returns nil, direct local JPEG falls back to source path; RAW reports Err
			_G.ya.file_cache = function() return nil end
			local jpg_job = {
				file = { url = make_url("/shoot/photo.jpg"), name = "photo.jpg", cha = { len = 10, mtime = 1, is_dir = false } },
				area = { x = 0, y = 0, w = 80, h = 20 },
				skip = 0,
				sig = 91,
				scope = "tab-1",
			}
			plugin:peek(jpg_job)
			assert_eq(env.shown_images[#env.shown_images].url, "/shoot/photo.jpg", "07: cacheless JPEG renders source URL")

			local raw_job = {
				file = { url = make_url("/shoot/raw.nef"), name = "raw.nef", cha = { len = 10, mtime = 1, is_dir = false } },
				area = { x = 0, y = 0, w = 80, h = 20 },
				skip = 0,
				sig = 92,
				scope = "tab-1",
			}
			plugin:peek(raw_job)
			assert_true(env.preview_widgets[#env.preview_widgets]._is_err, "07: cacheless RAW surfaces explicit Err")
		end)
	end
)

test(
	"real Linux disk integration (01 & 02): case-sensitive overwrite guard and concurrent rollback preservation",
	function()
		local tmp_base = os.tmpname()
		os.remove(tmp_base)
		assert_true(os.execute(string.format('mkdir -p "%s"', tmp_base)), "create temp test dir")

		local function write_disk(path, data)
			local f = assert(io.open(path, "wb"))
			f:write(data)
			f:close()
		end
		local function read_disk(path)
			local f = io.open(path, "rb")
			if not f then
				return nil
			end
			local data = f:read("*a")
			f:close()
			return data
		end
		local function disk_stat(path)
			local f = io.open(path, "rb")
			if f then
				f:close()
				return "file", nil
			end
			return nil, nil
		end

		local ok, err = pcall(function()
			-- 01 on real case-sensitive Linux disk: JPG -> jpg must NOT overwrite existing lowercase jpg
			local upper = tmp_base .. "/2026-05-12_181159.JPG"
			local lower = tmp_base .. "/2026-05-12_181159.jpg"
			write_disk(upper, "SRC_UPPER")
			write_disk(lower, "OTHER_LOWER")

			local ops = rename.resolve_execution_order(
				{ { from = upper, to = lower, kind = "photo" } },
				{ [upper] = true } -- simulate stale scan missing `lower`
			)
			local res1 = rename.commit_ops(ops, { stat = disk_stat, rename = os.rename })
			assert_eq(res1.ok, false, "real disk 01: refuses to overwrite existing lowercase jpg")
			assert_eq(read_disk(upper), "SRC_UPPER", "real disk 01: upper JPG rolled back cleanly")
			assert_eq(read_disk(lower), "OTHER_LOWER", "real disk 01: existing lowercase jpg untouched")

			-- 02 on real disk: concurrent file at A during rollback must survive alongside moved A_NEW
			local pA = tmp_base .. "/A.NEF"
			local pA_new = tmp_base .. "/A_NEW.NEF"
			local pB = tmp_base .. "/B.NEF"
			local pB_new = tmp_base .. "/B_NEW.NEF"
			write_disk(pA, "ORIG_A")
			write_disk(pB, "ORIG_B")
			local step = 0
			local res2 = rename.commit_ops({
				{ from = pA, to = pA_new, kind = "photo" },
				{ from = pB, to = pB_new, kind = "photo" },
			}, {
				stat = disk_stat,
				rename = function(a, b)
					step = step + 1
					if step == 1 then
						local rok, rerr = os.rename(a, b)
						write_disk(pA, "CONCURRENT_NEW_A")
						return rok, rerr
					elseif step == 2 then
						return nil, "simulated EIO"
					end
					return os.rename(a, b)
				end,
			})
			assert_eq(res2.ok, false, "real disk 02: aborted on step 2")
			assert_eq(res2.rollback_failed, 1, "real disk 02: rollback refusal counted")
			assert_eq(read_disk(pA), "CONCURRENT_NEW_A", "real disk 02: concurrent new file at A preserved")
			assert_eq(read_disk(pA_new), "ORIG_A", "real disk 02: moved original A preserved at A_NEW")
		end)

		os.execute(string.format('rm -rf "%s"', tmp_base))
		if not ok then
			error(err, 0)
		end
	end
)

test("PR #7 review S1/S2/S3/S4: exact sidecars, 1:1 meta binding, mixed-case ordering, and shared sidecars", function()
	local cfg = config.resolve()

	-- S1: A.NEF + a.NEF with NKSC_PARAM/A.NEF.nksc + a.NEF.nksc across BOTH enumeration orders
	for _, nksc_order in ipairs({
		{ "A.NEF.nksc", "a.NEF.nksc" },
		{ "a.NEF.nksc", "A.NEF.nksc" },
	}) do
		local dir = "/s1"
		local dir_names = { "A.NEF", "a.NEF" }
		local existing = {
			["/s1/A.NEF"] = true,
			["/s1/a.NEF"] = true,
			["/s1/NKSC_PARAM/A.NEF.nksc"] = true,
			["/s1/NKSC_PARAM/a.NEF.nksc"] = true,
		}
		local meta = {
			["/s1/A.NEF"] = { Make = "NIKON", DateTimeOriginal = "2026:01:02 03:04:05" },
			["/s1/a.NEF"] = { Make = "NIKON", DateTimeOriginal = "2026:01:02 03:04:06" },
		}

		-- Select only A.NEF
		local pA = rename.plan({ make_asset(dir, "A.NEF", "photo", dir_names, nksc_order) }, meta, existing, cfg)
		local fA = create_mock_fs({
			["/s1/A.NEF"] = "RAW_A",
			["/s1/a.NEF"] = "RAW_a",
			["/s1/NKSC_PARAM/A.NEF.nksc"] = "EDIT_A",
			["/s1/NKSC_PARAM/a.NEF.nksc"] = "EDIT_a",
		}):apply_ops(pA.ops)
		assert_eq(fA["/s1/2026-01-02_030405.NEF"], "RAW_A", "S1 single A.NEF moved")
		assert_eq(fA["/s1/NKSC_PARAM/2026-01-02_030405.NEF.nksc"], "EDIT_A", "S1 moved A.NEF.nksc, not a.NEF.nksc")
		assert_eq(fA["/s1/a.NEF"], "RAW_a", "S1 untouched a.NEF")
		assert_eq(fA["/s1/NKSC_PARAM/a.NEF.nksc"], "EDIT_a", "S1 untouched a.NEF.nksc")

		-- Select only a.NEF
		local pa = rename.plan({ make_asset(dir, "a.NEF", "photo", dir_names, nksc_order) }, meta, existing, cfg)
		local fa = create_mock_fs({
			["/s1/A.NEF"] = "RAW_A",
			["/s1/a.NEF"] = "RAW_a",
			["/s1/NKSC_PARAM/A.NEF.nksc"] = "EDIT_A",
			["/s1/NKSC_PARAM/a.NEF.nksc"] = "EDIT_a",
		}):apply_ops(pa.ops)
		assert_eq(fa["/s1/2026-01-02_030406.NEF"], "RAW_a", "S1 single a.NEF moved")
		assert_eq(fa["/s1/NKSC_PARAM/2026-01-02_030406.NEF.nksc"], "EDIT_a", "S1 moved a.NEF.nksc")
		assert_eq(fa["/s1/NKSC_PARAM/A.NEF.nksc"], "EDIT_A", "S1 untouched A.NEF.nksc")

		-- Full directory run
		local pBoth = rename.plan({
			make_asset(dir, "A.NEF", "photo", dir_names, nksc_order),
			make_asset(dir, "a.NEF", "photo", dir_names, nksc_order),
		}, meta, existing, cfg)
		local fBoth = create_mock_fs({
			["/s1/A.NEF"] = "RAW_A",
			["/s1/a.NEF"] = "RAW_a",
			["/s1/NKSC_PARAM/A.NEF.nksc"] = "EDIT_A",
			["/s1/NKSC_PARAM/a.NEF.nksc"] = "EDIT_a",
		}):apply_ops(pBoth.ops)
		assert_eq(fBoth["/s1/NKSC_PARAM/2026-01-02_030405.NEF.nksc"], "EDIT_A", "S1 full dir A.NEF keeps EDIT_A")
		assert_eq(fBoth["/s1/NKSC_PARAM/2026-01-02_030406.NEF.nksc"], "EDIT_a", "S1 full dir a.NEF keeps EDIT_a")
	end

	-- S1: ambiguous dual-casing sidecars (A.NEF.nksc + A.NEF.NKSC) blocked; unique folded stem sidecar works
	local amb_plan = rename.plan(
		{ make_asset("/s1", "A.NEF", "photo", { "A.NEF" }, { "A.NEF.nksc", "A.NEF.NKSC" }) },
		{ ["/s1/A.NEF"] = { Make = "NIKON", DateTimeOriginal = "2026:01:02 03:04:05" } },
		{ ["/s1/A.NEF"] = true, ["/s1/NKSC_PARAM/A.NEF.nksc"] = true, ["/s1/NKSC_PARAM/A.NEF.NKSC"] = true },
		cfg
	)
	assert_eq(#amb_plan.ops, 0, "S1 dual-casing sidecars produce 0 ops")
	assert_eq(amb_plan.counts.conflicts, 1, "S1 dual-casing sidecars flagged as conflict")

	local folded_xmp =
		sidecar.discover("/s1", "IMG.JPG", sidecar.active_rules(cfg), sidecar.index_names({ "IMG.JPG", "img.xmp" }), {})
	assert_eq(#folded_xmp, 1, "S1 unique folded stem xmp still discovered")
	assert_eq(folded_xmp[1].ambiguous, nil, "S1 unique folded stem xmp is unambiguous")

	-- S2: A.NEF + a.NEF with only A.NEF metadata must NOT assign A.NEF's date to a.NEF
	local s2_plan = rename.plan({
		make_asset("/s2", "A.NEF", "photo", { "A.NEF", "a.NEF" }),
		make_asset("/s2", "a.NEF", "photo", { "A.NEF", "a.NEF" }),
	}, {
		["/s2/A.NEF"] = { Make = "NIKON", DateTimeOriginal = "2026:01:02 03:04:05" },
	}, { ["/s2/A.NEF"] = true, ["/s2/a.NEF"] = true }, cfg)
	assert_eq(s2_plan.counts.photos, 1, "S2 only A.NEF renames")
	assert_eq(s2_plan.counts.skipped, 1, "S2 a.NEF skipped without borrowing A.NEF metadata")
	assert_eq(s2_plan.logical_ops[1].from, "/s2/A.NEF", "S2 renamed path is A.NEF")

	-- S2 positive: single Windows path with different drive-letter casing still binds 1:1
	local win_plan = rename.plan({
		{
			path = "C:\\Shoot\\DSC_0001.NEF",
			dir = "C:\\Shoot",
			name = "DSC_0001.NEF",
			stem = "DSC_0001",
			ext = "NEF",
			kind = "photo",
			sidecars = {},
		},
	}, {
		["c:/Shoot/DSC_0001.NEF"] = { Make = "NIKON", DateTimeOriginal = "2026:01:02 03:04:05" },
	}, { ["C:\\Shoot\\DSC_0001.NEF"] = true }, cfg)
	assert_eq(win_plan.counts.photos, 1, "S2 single Windows drive-letter casing fallback still binds")

	-- S3: mixed-case chain & mixed-case cycle on a simulated case-insensitive filesystem (macOS/Windows)
	local function run_ci_fs(initial, raw_ops)
		local store = {}
		for p, v in pairs(initial) do
			store[p] = v
		end
		local function find_ci(target)
			local want = util.norm_path(target)
			for p in pairs(store) do
				if util.norm_path(p) == want then
					return p
				end
			end
			return nil
		end
		local existing = {}
		for p in pairs(initial) do
			existing[p] = true
		end
		local ordered, blocked = rename.resolve_execution_order(raw_ops, existing)
		assert_eq(#blocked, 0, "S3 no blocked ops")
		local res = rename.commit_ops(ordered, {
			stat = function(p) return find_ci(p) and "file" or nil, nil end,
			rename = function(a, b)
				local src = find_ci(a)
				if not src then
					return false, "ENOENT"
				end
				if find_ci(b) then
					return false, "EEXIST"
				end
				store[b] = store[src]
				store[src] = nil
				return true
			end,
		})
		return res, store, ordered
	end

	local chain_res, chain_store, chain_ordered = run_ci_fs({
		["/s3/0001.JPG"] = "FIRST",
		["/s3/2026-01-02_030405.jpg"] = "SECOND",
	}, {
		{ from = "/s3/0001.JPG", to = "/s3/2026-01-02_030405.JPG", kind = "photo" },
		{ from = "/s3/2026-01-02_030405.jpg", to = "/s3/2026-01-02_030406.jpg", kind = "photo" },
	})
	assert_eq(chain_res.ok, true, "S3 mixed-case chain succeeds on CI filesystem")
	assert_eq(chain_ordered[1].from, "/s3/2026-01-02_030405.jpg", "S3 vacates .jpg before moving .JPG")
	assert_eq(chain_store["/s3/2026-01-02_030405.JPG"], "FIRST", "S3 FIRST content preserved")
	assert_eq(chain_store["/s3/2026-01-02_030406.jpg"], "SECOND", "S3 SECOND content preserved")

	local cyc_res, cyc_store = run_ci_fs({
		["/s3/A.JPG"] = "VAL_A",
		["/s3/B.JPG"] = "VAL_B",
	}, {
		{ from = "/s3/A.JPG", to = "/s3/B.jpg", kind = "photo" },
		{ from = "/s3/B.JPG", to = "/s3/A.jpg", kind = "photo" },
	})
	assert_eq(cyc_res.ok, true, "S3 mixed-case cycle succeeds on CI filesystem")
	assert_eq(cyc_store["/s3/B.jpg"], "VAL_A", "S3 cycle A->b")
	assert_eq(cyc_store["/s3/A.jpg"], "VAL_B", "S3 cycle B->a")

	local linux_ordered, linux_blocked = rename.resolve_execution_order({
		{ from = "/s3/A.NEF", to = "/s3/C.NEF", kind = "photo" },
		{ from = "/s3/a.NEF", to = "/s3/D.NEF", kind = "photo" },
	}, { ["/s3/A.NEF"] = true, ["/s3/a.NEF"] = true })
	assert_eq(#linux_blocked, 0, "S3 distinct Linux files move cleanly")
	local linux_files = create_mock_fs({ ["/s3/A.NEF"] = "UP", ["/s3/a.NEF"] = "LO" }):apply_ops(linux_ordered)
	assert_eq(linux_files["/s3/C.NEF"], "UP", "S3 Linux A->C")
	assert_eq(linux_files["/s3/D.NEF"], "LO", "S3 Linux a->D")

	-- S4: skipped sibling + partial selection with shared XMP must block IMG.JPG and keep IMG.xmp
	local s4_names = { "IMG.JPG", "IMG.NEF", "IMG.xmp", "OTHER.NEF" }
	local s4_existing = {
		["/s4/IMG.JPG"] = true,
		["/s4/IMG.NEF"] = true,
		["/s4/IMG.xmp"] = true,
		["/s4/OTHER.NEF"] = true,
	}
	local s4_skip = rename.plan({
		make_asset("/s4", "IMG.JPG", "photo", s4_names),
		make_asset("/s4", "IMG.NEF", "photo", s4_names),
		make_asset("/s4", "OTHER.NEF", "photo", s4_names),
	}, {
		["/s4/IMG.JPG"] = { Make = "NIKON", DateTimeOriginal = "2026:01:02 03:04:05" },
		["/s4/OTHER.NEF"] = { Make = "NIKON", DateTimeOriginal = "2026:01:02 03:04:10" },
	}, s4_existing, cfg)
	assert_eq(s4_skip.counts.skipped, 1, "S4 IMG.NEF skipped (no timestamp)")
	assert_eq(s4_skip.counts.conflicts, 1, "S4 IMG.JPG blocked due to skipped sibling sharing IMG.xmp")
	assert_eq(s4_skip.counts.photos, 1, "S4 unrelated OTHER.NEF still renames")
	local s4_files = create_mock_fs({
		["/s4/IMG.JPG"] = "JPG",
		["/s4/IMG.NEF"] = "NEF",
		["/s4/IMG.xmp"] = "XMP",
		["/s4/OTHER.NEF"] = "OTH",
	}):apply_ops(s4_skip.ops)
	assert_eq(s4_files["/s4/IMG.xmp"], "XMP", "S4 IMG.xmp preserved alongside skipped IMG.NEF")
	assert_eq(s4_files["/s4/2026-01-02_030410.NEF"], "OTH", "S4 OTHER.NEF renamed cleanly")

	-- S4: partial selection of only IMG.JPG while unselected IMG.NEF sits on disk
	local s4_partial = rename.plan({
		make_asset("/s4", "IMG.JPG", "photo", s4_names),
	}, {
		["/s4/IMG.JPG"] = { Make = "NIKON", DateTimeOriginal = "2026:01:02 03:04:05" },
	}, s4_existing, cfg)
	assert_eq(#s4_partial.ops, 0, "S4 partial selection emits 0 ops")
	assert_eq(s4_partial.counts.conflicts, 1, "S4 partial selection blocks IMG.JPG sharing IMG.xmp")

	-- S4 contrast: partial selection with full-mode NKSC (not shared with IMG.NEF) still succeeds
	local s4_full = rename.plan({
		make_asset("/s4", "IMG.JPG", "photo", { "IMG.JPG", "IMG.NEF" }, { "IMG.JPG.nksc" }),
	}, {
		["/s4/IMG.JPG"] = { Make = "NIKON", DateTimeOriginal = "2026:01:02 03:04:05" },
	}, {
		["/s4/IMG.JPG"] = true,
		["/s4/IMG.NEF"] = true,
		["/s4/NKSC_PARAM/IMG.JPG.nksc"] = true,
	}, cfg)
	assert_eq(s4_full.counts.photos, 1, "S4 full-mode sidecar owned solely by IMG.JPG still renames")
end)

test(
	"PR #7 review S5: post-confirm fresh sidecar check aborts without moving files when NKSC is written during confirm",
	function()
		local nksc_mod = require(".nksc")
		with_yazi_env({
			cwd = "/shoot",
			files = { ["/shoot/DSC_0001.NEF"] = "RAW_1" },
			dirs = { ["/shoot"] = true, ["/cache"] = true },
			confirm_answer = function()
				local state, werr = nksc_mod.write("/shoot/DSC_0001.NEF", { rating = 5 }, config.resolve())
				assert_eq(werr, nil, "S5 nksc.write succeeds during confirm")
				assert_eq(state and state.rating, 5, "S5 nksc.write recorded rating=5")
				return true
			end,
			exif_by_path = {
				["/shoot/DSC_0001.NEF"] = {
					SourceFile = "/shoot/DSC_0001.NEF",
					Make = "NIKON",
					DateTimeOriginal = "2026:05:12 18:11:59",
				},
			},
		}, function(plugin, env)
			plugin:entry({ args = { "rename" } })
			assert_eq(env.files["/shoot/DSC_0001.NEF"], "RAW_1", "S5 primary NEF not moved after sidecar appeared")
			assert_true(
				env.files["/shoot/NKSC_PARAM/DSC_0001.NEF.nksc"] ~= nil,
				"S5 newly created NKSC preserved and not orphaned"
			)
			assert_eq(env.files["/shoot/2026-05-12_181159.NEF"], nil, "S5 no renamed destination created")
			assert_true(
				env.notifications[#env.notifications].level == "warn"
					and env.notifications[#env.notifications].content:find("Sidecar files changed", 1, true) ~= nil,
				"S5 notifies user why rename aborted"
			)
		end)
	end
)

print(string.format("\nSummary: %d passed, %d failed", passed, failed))
if failed > 0 then
	os.exit(1)
end
