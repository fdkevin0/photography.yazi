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
	local path = util.join_path(dir, name)
	local dir_idx = sidecar.index_names(dir_names or { name })
	local subdirs = nksc_names and { NKSC_PARAM = sidecar.index_names(nksc_names) } or nil
	return {
		path = path,
		dir = dir,
		name = name,
		stem = stem,
		ext = ext,
		kind = kind or "photo",
		sidecars = sidecar.discover(dir, name, rules, dir_idx, subdirs),
	}
end

local function simulate_rename(initial_files, ops)
	local vfs = {}
	for k, v in pairs(initial_files) do
		vfs[k] = v
	end
	for idx, op in ipairs(ops) do
		assert_true(vfs[op.from] ~= nil, string.format("step %d: missing source %s", idx, op.from))
		assert_true(vfs[op.to] == nil or op.from == op.to, string.format("step %d: overwrite detected at %s", idx, op.to))
		local content = vfs[op.from]
		vfs[op.from] = nil
		vfs[op.to] = content
	end
	return vfs
end

-- ---------------------------------------------------------------------------
-- 1. Config tests
-- ---------------------------------------------------------------------------
test("config.resolve merges nested tables and replaces arrays cleanly", function()
	local cfg = config.resolve({
		preview = { show_exif = false, fields = { "model", "iso" } },
		rename = { sidecars = { "nksc" } },
	})
	assert_eq(cfg.preview.show_exif, false, "override bool")
	assert_eq(cfg.preview.min_image_height, 6, "preserve unset default")
	assert_eq(#cfg.preview.fields, 2, "array replaced rather than merged")
	assert_eq(cfg.preview.fields[2], "iso", "array value")
	assert_eq(#cfg.rename.sidecars, 1, "sidecars array replaced")
	assert_eq(cfg.rename.batch_chunk_size, 200, "declared batch_chunk_size default")
	assert_eq(cfg.rename.pair_raw_jpg, true, "sibling default preserved")

	local cfg_arr = config.resolve({ direct_image_exts = { "JPG", "png" } })
	assert_eq(exif.is_direct_image("/a/x.PNG", cfg_arr), true, "array-style direct_image_exts supported")
	assert_eq(exif.is_direct_image("/a/x.jpeg", cfg_arr), false, "array replaces defaults")

	local cfg_map = config.resolve({ direct_image_exts = { png = true, jpg = false } })
	assert_eq(exif.is_direct_image("/a/x.png", cfg_map), true, "map-style adds extension")
	assert_eq(exif.is_direct_image("/a/x.jpg", cfg_map), false, "map-style disables extension")
	assert_eq(exif.is_direct_image("/a/x.jpeg", cfg_map), true, "map-style preserves sibling defaults")
end)

-- ---------------------------------------------------------------------------
-- 2. EXIF tests
-- ---------------------------------------------------------------------------
test("exif.pick_preview_tag respects RW2 priority and skips zero-byte tags", function()
	local cfg = config.resolve()
	local tag = exif.pick_preview_tag({
		JpgFromRaw2 = "(Binary data 0 bytes, use -b option to extract)",
		JpgFromRaw = "(Binary data 450120 bytes, use -b option to extract)",
		ThumbnailImage = "(Binary data 12000 bytes, use -b option to extract)",
	}, "/photos/P1000001.RW2", cfg)
	assert_eq(tag, "JpgFromRaw", "should skip 0-byte JpgFromRaw2 and pick JpgFromRaw")

	local tag2 = exif.pick_preview_tag({
		JpgFromRaw2 = "(Binary data 890000 bytes, use -b option to extract)",
		JpgFromRaw = "(Binary data 450120 bytes, use -b option to extract)",
	}, "/photos/P1000001.RW2", cfg)
	assert_eq(tag2, "JpgFromRaw2", "should pick JpgFromRaw2 when non-empty")
end)

test("exif.normalize_meta resolves Lens fallback chain and marks missing RAW preview as false", function()
	local cfg = config.resolve()
	local m1 = exif.normalize_meta({ Make = "NIKON", LensID = "AF-S 50mm f/1.8G", Orientation = "6" }, "/a.nef", cfg)
	assert_eq(m1.LensModel, "AF-S 50mm f/1.8G", "LensID fallback")
	assert_eq(m1.Orientation, 6, "numeric Orientation")
	assert_eq(m1._preview_tag, false, "probed RAW with no preview tag marked false for short-circuit")

	local m2 = exif.normalize_meta({ Lens = "Voigtlander 40mm" })
	assert_eq(m2.LensModel, "Voigtlander 40mm", "Lens fallback")

	-- extract_preview with preferred_tag == false short-circuits without spawning exiftool.
	local jpg, err = exif.extract_preview("/a.nef", cfg, false)
	assert_eq(jpg, nil, "short-circuit returns nil")
	assert_eq(err, "No embedded JPEG preview found", "short-circuit error message")
end)

test("exif.needs_orientation_fix prevents double rotation", function()
	assert_eq(exif.needs_orientation_fix(6, { w = 6000, h = 4000 }, 1), true, "needs fix when landscape")
	assert_eq(exif.needs_orientation_fix(6, { w = 4000, h = 6000 }, 1), false, "already rotated portrait")
	assert_eq(exif.needs_orientation_fix(6, { w = 6000, h = 4000 }, 6), false, "jpeg already tagged")
	assert_eq(exif.needs_orientation_fix(1, { w = 6000, h = 4000 }, nil), false, "normal orientation")
end)

test("exif.build_batch_rename_args includes QuickTimeUTC and UTF-8 filename charset", function()
	local args = exif.build_batch_rename_args({ "/a.mov", "/b.nef" })
	local joined = table.concat(args, " ")
	assert_true(joined:find("-api QuickTimeUTC", 1, true) ~= nil, "has QuickTimeUTC")
	assert_true(joined:find("-charset filename=UTF8", 1, true) ~= nil, "has UTF8 filename charset")
	assert_true(joined:find("-- /a.mov /b.nef", 1, true) ~= nil, "paths placed after --")
end)

-- ---------------------------------------------------------------------------
-- 3. Preview formatting & Zoom orientation-aware geometry tests
-- ---------------------------------------------------------------------------
test("preview.format_field formats shutter, aperture, portrait size, crop vs full-frame focal, and EV", function()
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
	assert_eq(select(2, preview.format_field(meta, "shutter")), "1/250s", "shutter unit")
	assert_eq(select(2, preview.format_field(meta, "aperture")), "f/2.8", "aperture")
	assert_eq(select(2, preview.format_field(meta, "size")), "4000x6000", "portrait size swapped")
	assert_eq(select(2, preview.format_field(meta, "focal")), "35.0 mm (52 mm eq)", "crop sensor focal eq")
	assert_eq(select(2, preview.format_field(meta, "ev")), "-0.3 EV", "EV suffix")
	assert_eq(select(2, preview.format_field(meta, "gps")), "+35.68950, +139.69170", "GPS")
	assert_eq(select(2, preview.format_field({}, "lens", "N/A")), "N/A", "custom placeholder")

	local ff = { FocalLength = "50.0 mm", FocalLengthIn35mmFormat = "50 mm" }
	assert_eq(select(2, preview.format_field(ff, "focal")), "50.0 mm", "full-frame omits redundant eq")
	assert_eq(preview.has_displayable_meta({ _preview_tag = "JpgFromRaw" }), false, "internal _ keys ignored")
end)

test("zoom.oriented_dimensions and compute_geometry handle portrait orientation accurately", function()
	local pw, ph = zoom.oriented_dimensions(6000, 4000, 6)
	assert_eq(pw, 4000, "portrait swaps width")
	assert_eq(ph, 6000, "portrait swaps height")

	local lw, lh = zoom.oriented_dimensions(6000, 4000, 1)
	assert_eq(lw, 6000, "landscape keeps width")
	assert_eq(lh, 4000, "landscape keeps height")

	local r_in = zoom.compute_geometry(pw, ph, 1200, 800, 5, 0.2)
	assert_eq(r_in.mode, "crop", "positive level crops center")
	assert_eq(r_in.crop_w, 2000, "portrait 2.0x zoom halves post-orient width")
	assert_eq(r_in.crop_h, 3000, "portrait 2.0x zoom halves post-orient height")

	local r_out = zoom.compute_geometry(6000, 4000, 1200, 800, -2, 0.2)
	assert_eq(r_out.mode, "shrink", "negative level shrinks")
	assert_eq(r_out.out_w, 720, "0.6x of canvas width")
end)

-- ---------------------------------------------------------------------------
-- 4. Declarative Sidecar discovery tests
-- ---------------------------------------------------------------------------
test("sidecar.discover supports built-in NKSC/XMP/DOP and user-defined custom sidecar_defs", function()
	local cfg = config.resolve({
		rename = {
			sidecars = { "nksc", "xmp", "dop", "c1" },
			sidecar_defs = {
				c1 = { subdir = "CaptureOne/Settings", ext = "cos", mode = "full" },
			},
		},
	})
	local rules = sidecar.active_rules(cfg)
	local dir_idx = sidecar.index_names({ "DSC_0001.JPG", "DSC_0001.xmp", "DSC_0001.JPG.dop" })
	local subdirs = {
		NKSC_PARAM = sidecar.index_names({ "DSC_0001.JPG.nksc" }),
		["CaptureOne/Settings"] = sidecar.index_names({ "DSC_0001.JPG.cos" }),
	}

	local scs = sidecar.discover("/shoot", "DSC_0001.JPG", rules, dir_idx, subdirs)
	assert_eq(#scs, 4, "finds nksc, xmp, dop, and custom Capture One sidecar")

	local by_kind = {}
	for _, sc in ipairs(scs) do
		by_kind[sc.kind] = sc
	end
	assert_eq(
		by_kind.nksc.target("2026-05-12_181159_42", "JPG"),
		"/shoot/NKSC_PARAM/2026-05-12_181159_42.JPG.nksc",
		"nksc"
	)
	assert_eq(by_kind.xmp.target("2026-05-12_181159_42", "JPG"), "/shoot/2026-05-12_181159_42.xmp", "stem xmp")
	assert_eq(by_kind.dop.target("2026-05-12_181159_42", "JPG"), "/shoot/2026-05-12_181159_42.JPG.dop", "dop")
	assert_eq(
		by_kind.c1.target("2026-05-12_181159_42", "JPG"),
		"/shoot/CaptureOne/Settings/2026-05-12_181159_42.JPG.cos",
		"custom Capture One"
	)
	assert_eq(
		by_kind.nksc.target("2026-05-12_181159_42", "JPG", "/shoot/2026-05-12"),
		"/shoot/2026-05-12/NKSC_PARAM/2026-05-12_181159_42.JPG.nksc",
		"nksc relocates into target date folder subdir"
	)
	assert_eq(
		by_kind.xmp.target("2026-05-12_181159_42", "JPG", "/shoot/2026-05-12"),
		"/shoot/2026-05-12/2026-05-12_181159_42.xmp",
		"xmp relocates into target date folder"
	)
	assert_eq(
		by_kind.c1.target("2026-05-12_181159_42", "JPG", "/shoot/2026/2026-05-12"),
		"/shoot/2026/2026-05-12/CaptureOne/Settings/2026-05-12_181159_42.JPG.cos",
		"nested custom sidecar relocates cleanly"
	)
end)

-- ---------------------------------------------------------------------------
-- 5. Transactional Rename Planner & Rollback tests
-- ---------------------------------------------------------------------------
test("rename.plan keeps NKSC_PARAM strictly locked to its NEF even when only the 2nd burst shot has NKSC", function()
	local cfg = config.resolve()
	local dir = "/shoot"
	local dir_names = { "DSC_0001.NEF", "DSC_0002.NEF" }
	local nksc_names = { "DSC_0002.NEF.nksc" }

	local assets = {
		make_asset(dir, "DSC_0001.NEF", "photo", dir_names, nksc_names),
		make_asset(dir, "DSC_0002.NEF", "photo", dir_names, nksc_names),
	}
	local meta = {
		["/shoot/DSC_0001.NEF"] = {
			Make = "NIKON CORPORATION",
			DateTimeOriginal = "2026:05:12 18:11:59",
			SubSecTimeOriginal = "42",
		},
		["/shoot/DSC_0002.NEF"] = {
			Make = "NIKON CORPORATION",
			DateTimeOriginal = "2026:05:12 18:11:59",
			SubSecTimeOriginal = "42",
		},
	}
	local existing = {
		["/shoot/dsc_0001.nef"] = true,
		["/shoot/dsc_0002.nef"] = true,
		["/shoot/nksc_param/dsc_0002.nef.nksc"] = true,
	}

	local plan = rename.plan(assets, meta, existing, cfg)
	assert_eq(plan.counts.photos, 2, "2 photos renamed")
	assert_eq(plan.counts.sidecars, 1, "1 nksc renamed")

	local vfs = simulate_rename({
		["/shoot/DSC_0001.NEF"] = "RAW_1",
		["/shoot/DSC_0002.NEF"] = "RAW_2",
		["/shoot/NKSC_PARAM/DSC_0002.NEF.nksc"] = "EDIT_FOR_RAW_2",
	}, plan.ops)

	assert_eq(vfs["/shoot/2026-05-12_181159_42.NEF"], "RAW_1", "1st shot gets base name")
	assert_eq(vfs["/shoot/2026-05-12_181159_42-1.NEF"], "RAW_2", "2nd shot gets -1")
	assert_eq(vfs["/shoot/NKSC_PARAM/2026-05-12_181159_42-1.NEF.nksc"], "EDIT_FOR_RAW_2", "NKSC stays locked to RAW_2")
	assert_eq(vfs["/shoot/NKSC_PARAM/2026-05-12_181159_42.NEF.nksc"], nil, "no mismatched NKSC on RAW_1")
end)

test("rename.plan pairs Sony ARW+JPG even when JPG omits ShutterCount, using RAW's authoritative suffix", function()
	local cfg = config.resolve()
	local dir = "/sony"
	local dir_names = { "DSC00001.ARW", "DSC00001.JPG", "DSC00001.xmp" }
	local assets = {
		make_asset(dir, "DSC00001.ARW", "photo", dir_names, nil),
		make_asset(dir, "DSC00001.JPG", "photo", dir_names, nil),
	}
	local meta = {
		["/sony/DSC00001.ARW"] = { Make = "SONY", DateTimeOriginal = "2026:06:01 09:30:15", ShutterCount = 9999 },
		["/sony/DSC00001.JPG"] = { Make = "SONY", DateTimeOriginal = "2026:06:01 09:30:15" },
	}
	local existing = {
		["/sony/dsc00001.arw"] = true,
		["/sony/dsc00001.jpg"] = true,
		["/sony/dsc00001.xmp"] = true,
	}

	local plan = rename.plan(assets, meta, existing, cfg)
	local vfs = simulate_rename({
		["/sony/DSC00001.ARW"] = "ARW",
		["/sony/DSC00001.JPG"] = "JPG",
		["/sony/DSC00001.xmp"] = "XMP",
	}, plan.ops)
	assert_eq(vfs["/sony/2026-06-01_093015_9999.ARW"], "ARW", "ARW uses ShutterCount")
	assert_eq(vfs["/sony/2026-06-01_093015_9999.JPG"], "JPG", "JPG inherits RAW's ShutterCount suffix")
	assert_eq(vfs["/sony/2026-06-01_093015_9999.xmp"], "XMP", "XMP synced")
end)

test("rename.plan supports configurable default_suffix='none', custom suffix_sep, and Windows paths", function()
	local cfg = config.resolve({ rename = { default_suffix = "none", suffix_sep = "." } })
	local assets = {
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
	}
	local meta = {
		["C:/Shoot/DSC_0001.NEF"] = { Make = "NIKON", DateTimeOriginal = "2026:05:12 18:11:59", SubSecTimeOriginal = "11" },
		["C:/Shoot/DSC00001.ARW"] = { Make = "SONY", DateTimeOriginal = "2026:05:12 18:12:00", ShutterCount = 777 },
	}
	local existing = { ["c:\\shoot\\dsc_0001.nef"] = true, ["c:\\shoot\\dsc00001.arw"] = true }

	local plan = rename.plan(assets, meta, existing, cfg)
	assert_eq(plan.counts.photos, 2, "Windows paths matched")
	local by_old = {}
	for _, op in ipairs(plan.logical_ops) do
		by_old[op.old_name] = op.new_name
	end
	assert_eq(by_old["DSC_0001.NEF"], "2026-05-12_181159.NEF", "default_suffix='none' omits subsec")
	assert_eq(by_old["DSC00001.ARW"], "2026-05-12_181200.777.ARW", "Sony override uses custom suffix_sep")
end)

test("rename.plan applies Sony ShutterCount, Panasonic missing-subsec fallback, and Video CreateDate", function()
	local cfg = config.resolve()
	local dir = "/trip"
	local dir_names = { "DSC00001.ARW", "P1000001.RW2", "C0001.MP4", "BAD.MOV" }
	local assets = {
		make_asset(dir, "DSC00001.ARW", "photo", dir_names),
		make_asset(dir, "P1000001.RW2", "photo", dir_names),
		make_asset(dir, "C0001.MP4", "video", dir_names),
		make_asset(dir, "BAD.MOV", "video", dir_names),
	}
	local meta = {
		["/trip/DSC00001.ARW"] = { Make = "SONY", DateTimeOriginal = "2026:06:01 09:30:15", ShutterCount = 12345 },
		["/trip/P1000001.RW2"] = { Make = "Panasonic", DateTimeOriginal = "2026:06:01 09:31:00" },
		["/trip/C0001.MP4"] = { CreationDate = "2026:06:01 09:32:10+09:00" },
		["/trip/BAD.MOV"] = { CreateDate = "0000:00:00 00:00:00" },
	}
	local existing = {
		["/trip/dsc00001.arw"] = true,
		["/trip/p1000001.rw2"] = true,
		["/trip/c0001.mp4"] = true,
		["/trip/bad.mov"] = true,
	}

	local plan = rename.plan(assets, meta, existing, cfg)
	assert_eq(plan.counts.photos, 2, "2 photos")
	assert_eq(plan.counts.videos, 1, "1 valid video")
	assert_eq(plan.counts.skipped, 1, "1 zero-timestamp video skipped")

	local vfs = simulate_rename({
		["/trip/DSC00001.ARW"] = "SONY_RAW",
		["/trip/P1000001.RW2"] = "PANA_RAW",
		["/trip/C0001.MP4"] = "VID",
		["/trip/BAD.MOV"] = "BAD",
	}, plan.ops)
	assert_eq(vfs["/trip/2026-06-01_093015_12345.ARW"], "SONY_RAW", "Sony uses ShutterCount")
	assert_eq(vfs["/trip/2026-06-01_093100.RW2"], "PANA_RAW", "Panasonic gracefully omits missing subsec")
	assert_eq(vfs["/trip/2026-06-01_093210.MP4"], "VID", "Video uses CreationDate")
	assert_eq(vfs["/trip/BAD.MOV"], "BAD", "Zero timestamp untouched")
end)

test("rename.plan is idempotent when run a second time on already-renamed files", function()
	local cfg = config.resolve()
	local dir = "/done"
	local dir_names = { "2026-05-12_181159_42.NEF" }
	local nksc_names = { "2026-05-12_181159_42.NEF.nksc" }
	local assets = { make_asset(dir, "2026-05-12_181159_42.NEF", "photo", dir_names, nksc_names) }
	local meta = {
		["/done/2026-05-12_181159_42.NEF"] = {
			Make = "NIKON",
			DateTimeOriginal = "2026:05:12 18:11:59",
			SubSecTimeOriginal = "42",
		},
	}
	local existing = {
		["/done/2026-05-12_181159_42.nef"] = true,
		["/done/nksc_param/2026-05-12_181159_42.nef.nksc"] = true,
	}

	local plan = rename.plan(assets, meta, existing, cfg)
	assert_eq(#plan.ops, 0, "no ops on already-renamed file")
	assert_eq(plan.counts.unchanged, 1, "counted as unchanged")
end)

test("rename.resolve_execution_order safely executes chains and swaps/cycles without overwriting", function()
	local raw_ops = {
		{ from = "/d/A.NEF", to = "/d/B.NEF", kind = "photo" },
		{ from = "/d/B.NEF", to = "/d/A.NEF", kind = "photo" },
		{ from = "/d/C.NEF", to = "/d/D.NEF", kind = "photo" },
		{ from = "/d/D.NEF", to = "/d/E.NEF", kind = "photo" },
	}
	local existing = { ["/d/a.nef"] = true, ["/d/b.nef"] = true, ["/d/c.nef"] = true, ["/d/d.nef"] = true }
	local ordered = rename.resolve_execution_order(raw_ops, existing)
	local vfs = simulate_rename({
		["/d/A.NEF"] = "CONTENT_A",
		["/d/B.NEF"] = "CONTENT_B",
		["/d/C.NEF"] = "CONTENT_C",
		["/d/D.NEF"] = "CONTENT_D",
	}, ordered)

	assert_eq(vfs["/d/B.NEF"], "CONTENT_A", "A moved to B")
	assert_eq(vfs["/d/A.NEF"], "CONTENT_B", "B moved to A")
	assert_eq(vfs["/d/D.NEF"], "CONTENT_C", "C moved to D")
	assert_eq(vfs["/d/E.NEF"], "CONTENT_D", "D moved to E")
	assert_eq(vfs["/d/C.NEF"], nil, "C vacated")
end)

test("rename.commit_ops stops on TOCTOU/mid-cycle failure and rolls back completely", function()
	local vfs = { ["/d/A.NEF"] = "CONTENT_A", ["/d/B.NEF"] = "CONTENT_B" }
	local ordered = rename.resolve_execution_order({
		{ from = "/d/A.NEF", to = "/d/B.NEF", kind = "photo" },
		{ from = "/d/B.NEF", to = "/d/A.NEF", kind = "photo" },
	}, { ["/d/a.nef"] = true, ["/d/b.nef"] = true })

	local calls = 0
	local res = rename.commit_ops(ordered, {
		exists = function(p) return vfs[p] ~= nil end,
		rename = function(a, b)
			calls = calls + 1
			if calls == 3 then
				return false, "simulated EACCES"
			end
			vfs[b] = vfs[a]
			vfs[a] = nil
			return true
		end,
	})

	assert_eq(res.ok, false, "commit reported failure")
	assert_eq(res.rolled_back, 2, "rolled back both prior steps")
	assert_eq(res.rollback_failed, 0, "zero rollback errors")
	assert_eq(vfs["/d/A.NEF"], "CONTENT_A", "A restored intact")
	assert_eq(vfs["/d/B.NEF"], "CONTENT_B", "B restored intact")
end)

test("rename.validate_folder_format accepts clean relative templates and rejects traversal/illegal paths", function()
	assert_eq(select(1, rename.validate_folder_format("%Y-%m-%d")), true, "single-level date")
	assert_eq(select(1, rename.validate_folder_format("%Y/%Y-%m-%d")), true, "nested year/date")
	assert_eq(select(1, rename.validate_folder_format("%Y/%m/%d")), true, "nested Y/m/d")
	assert_eq(select(1, rename.validate_folder_format("../%Y-%m-%d")), false, "rejects parent traversal")
	assert_eq(select(1, rename.validate_folder_format("/%Y-%m-%d")), false, "rejects absolute path")
	assert_eq(select(1, rename.validate_folder_format("%Y//%m")), false, "rejects empty path segment")
	assert_eq(select(1, rename.validate_folder_format("%Y\\%m")), false, "rejects backslash")
	assert_eq(select(1, rename.validate_folder_format(".")), false, "rejects dot segment")
	assert_eq(select(1, rename.validate_folder_format("")), false, "rejects empty string")
end)

test("rename.plan groups photos, videos, RAW+JPG pairs, and sidecars into date folders without colliding", function()
	local cfg = config.resolve({
		rename = { group_by_date = true, folder_format = "%Y/%Y-%m-%d", sidecars = { "nksc", "xmp" } },
	})
	local dir = "/shoot"
	local dir_names = { "DSC_0001.NEF", "DSC_0001.JPG", "DSC_0001.xmp", "CLIP_01.MP4" }
	local nksc_names = { "DSC_0001.NEF.nksc" }
	local assets = {
		make_asset(dir, "DSC_0001.NEF", "photo", dir_names, nksc_names),
		make_asset(dir, "DSC_0001.JPG", "photo", dir_names, nksc_names),
		make_asset(dir, "CLIP_01.MP4", "video", dir_names, nksc_names),
	}
	local meta = {
		["/shoot/DSC_0001.NEF"] = { Make = "NIKON", DateTimeOriginal = "2026:05:12 18:11:59", SubSecTimeOriginal = "42" },
		["/shoot/DSC_0001.JPG"] = { Make = "NIKON", DateTimeOriginal = "2026:05:12 18:11:59" },
		["/shoot/CLIP_01.MP4"] = { CreationDate = "2026:05:13 09:00:00+09:00" },
	}
	-- Simulate pre-existing file already inside 2026/2026-05-12/ from an earlier import.
	local existing = {
		["/shoot/dsc_0001.nef"] = true,
		["/shoot/dsc_0001.jpg"] = true,
		["/shoot/dsc_0001.xmp"] = true,
		["/shoot/clip_01.mp4"] = true,
		["/shoot/nksc_param/dsc_0001.nef.nksc"] = true,
		["/shoot/2026/2026-05-12/2026-05-12_181159_42.nef"] = true,
	}

	local plan = rename.plan(assets, meta, existing, cfg)
	assert_eq(plan.counts.photos, 2, "RAW+JPG pair renamed")
	assert_eq(plan.counts.videos, 1, "video renamed")
	assert_eq(plan.counts.sidecars, 2, "NKSC + XMP relocated")
	assert_eq(plan.counts.folders, 2, "2 distinct destination date folders")

	local summary = rename.format_summary(plan, cfg, false)
	assert_true(summary:find("Folders: 2", 1, true) ~= nil, "summary reports folder count")
	assert_true(
		summary:find("2026/2026-05-12/2026-05-12_181159_42-1.NEF", 1, true) ~= nil,
		"summary displays relative folder target"
	)

	local vfs = simulate_rename({
		["/shoot/DSC_0001.NEF"] = "RAW",
		["/shoot/DSC_0001.JPG"] = "JPG",
		["/shoot/DSC_0001.xmp"] = "XMP",
		["/shoot/NKSC_PARAM/DSC_0001.NEF.nksc"] = "NKSC",
		["/shoot/CLIP_01.MP4"] = "VID",
		["/shoot/2026/2026-05-12/2026-05-12_181159_42.NEF"] = "PRE_EXISTING",
	}, plan.ops)

	assert_eq(vfs["/shoot/2026/2026-05-12/2026-05-12_181159_42.NEF"], "PRE_EXISTING", "pre-existing file untouched")
	assert_eq(vfs["/shoot/2026/2026-05-12/2026-05-12_181159_42-1.NEF"], "RAW", "RAW avoids collision with -1")
	assert_eq(vfs["/shoot/2026/2026-05-12/2026-05-12_181159_42-1.JPG"], "JPG", "JPG stays paired with -1")
	assert_eq(vfs["/shoot/2026/2026-05-12/2026-05-12_181159_42-1.xmp"], "XMP", "XMP relocated with -1")
	assert_eq(
		vfs["/shoot/2026/2026-05-12/NKSC_PARAM/2026-05-12_181159_42-1.NEF.nksc"],
		"NKSC",
		"NKSC relocated into date folder NKSC_PARAM with -1"
	)
	assert_eq(vfs["/shoot/2026/2026-05-13/2026-05-13_090000.MP4"], "VID", "video routed to its own date folder")
end)

test("rename.plan prevents double-nesting when files already live inside matching date folder", function()
	local cfg = config.resolve({ rename = { group_by_date = true, folder_format = "%Y/%Y-%m-%d" } })
	local dir = "/archive/2026/2026-05-12"
	local dir_names = { "2026-05-12_181159_42.NEF", "DSC_0099.NEF" }
	local nksc_names = { "2026-05-12_181159_42.NEF.nksc" }
	local assets = {
		make_asset(dir, "2026-05-12_181159_42.NEF", "photo", dir_names, nksc_names),
		make_asset(dir, "DSC_0099.NEF", "photo", dir_names, nksc_names),
	}
	local meta = {
		["/archive/2026/2026-05-12/2026-05-12_181159_42.NEF"] = {
			Make = "NIKON",
			DateTimeOriginal = "2026:05:12 18:11:59",
			SubSecTimeOriginal = "42",
		},
		["/archive/2026/2026-05-12/DSC_0099.NEF"] = {
			Make = "NIKON",
			DateTimeOriginal = "2026:05:12 19:00:00",
			SubSecTimeOriginal = "10",
		},
	}
	local existing = {
		["/archive/2026/2026-05-12/2026-05-12_181159_42.nef"] = true,
		["/archive/2026/2026-05-12/nksc_param/2026-05-12_181159_42.nef.nksc"] = true,
		["/archive/2026/2026-05-12/dsc_0099.nef"] = true,
	}

	local plan = rename.plan(assets, meta, existing, cfg)
	assert_eq(plan.counts.unchanged, 1, "already-renamed file in matching date folder is unchanged")
	assert_eq(plan.counts.photos, 1, "unrenamed file in matching date folder renames in place")
	assert_eq(plan.counts.folders, 0, "no nested folder created")
	assert_eq(plan.logical_ops[1].to, "/archive/2026/2026-05-12/2026-05-12_190000_10.NEF", "no double nesting")
end)

test(
	"rename.commit_ops creates nested dirs, cleans empty source NKSC_PARAM, and rolls back newly created dirs on failure",
	function()
		local files = {
			["/shoot/DSC_0001.NEF"] = "RAW_1",
			["/shoot/NKSC_PARAM/DSC_0001.NEF.nksc"] = "NKSC_1",
		}
		local dirs = {
			["/shoot"] = true,
			["/shoot/NKSC_PARAM"] = true,
			["/shoot/2026"] = true, -- pre-existing parent must survive rollback!
		}
		local function dir_is_empty(d)
			local prefix = d .. "/"
			for p in pairs(files) do
				if p:sub(1, #prefix) == prefix then
					return false
				end
			end
			for sub in pairs(dirs) do
				if sub ~= d and sub:sub(1, #prefix) == prefix then
					return false
				end
			end
			return true
		end
		local function make_io(fail_on_rename_call)
			local rename_calls = 0
			return {
				exists = function(p) return files[p] ~= nil or dirs[p] == true end,
				mkdir = function(d)
					if files[d] ~= nil or dirs[d] then
						return false, "EEXIST"
					end
					dirs[d] = true
					return true
				end,
				rmdir = function(d)
					if not dirs[d] or not dir_is_empty(d) then
						return false, "ENOTEMPTY"
					end
					dirs[d] = nil
					return true
				end,
				rename = function(a, b)
					rename_calls = rename_calls + 1
					if fail_on_rename_call and rename_calls == fail_on_rename_call then
						return false, "simulated EIO"
					end
					local parent = util.split_dir_name(b)
					if not dirs[parent] then
						return false, "ENOENT parent"
					end
					files[b] = files[a]
					files[a] = nil
					return true
				end,
			}
		end

		local ops = {
			{ from = "/shoot/DSC_0001.NEF", to = "/shoot/2026/2026-05-12/2026-05-12_181159.NEF", kind = "photo" },
			{
				from = "/shoot/NKSC_PARAM/DSC_0001.NEF.nksc",
				to = "/shoot/2026/2026-05-12/NKSC_PARAM/2026-05-12_181159.NEF.nksc",
				kind = "sidecar:nksc",
			},
		}

		-- Failure on 2nd rename rolls back 1st rename AND newly created dirs, keeping pre-existing /shoot/2026.
		local fail_res = rename.commit_ops(ops, make_io(2))
		assert_eq(fail_res.ok, false, "commit reports failure")
		assert_eq(fail_res.rolled_back, 1, "rolled back moved photo")
		assert_eq(fail_res.rollback_failed, 0, "zero rollback errors")
		assert_eq(files["/shoot/DSC_0001.NEF"], "RAW_1", "photo restored")
		assert_eq(dirs["/shoot/2026"], true, "pre-existing parent preserved")
		assert_eq(dirs["/shoot/2026/2026-05-12"], nil, "newly created date dir removed on rollback")
		assert_eq(dirs["/shoot/2026/2026-05-12/NKSC_PARAM"], nil, "newly created NKSC_PARAM removed on rollback")

		-- Successful commit creates date dirs and cleans up emptied source NKSC_PARAM (never removing /shoot).
		local ok_res = rename.commit_ops(ops, make_io(nil))
		assert_eq(ok_res.ok, true, "commit succeeds")
		assert_eq(ok_res.done, 2, "2 logical ops done")
		assert_eq(ok_res.created_dirs, 2, "created 2026-05-12 and its NKSC_PARAM")
		assert_eq(files["/shoot/2026/2026-05-12/2026-05-12_181159.NEF"], "RAW_1", "photo moved")
		assert_eq(files["/shoot/2026/2026-05-12/NKSC_PARAM/2026-05-12_181159.NEF.nksc"], "NKSC_1", "NKSC moved")
		assert_eq(dirs["/shoot/NKSC_PARAM"], nil, "emptied source NKSC_PARAM cleaned up")
		assert_eq(dirs["/shoot"], true, "primary source dir untouched")
	end
)

-- ---------------------------------------------------------------------------
-- 6. Strict shipped Yazi 26.9.1 contract end-to-end integration tests
--    Exposes ONLY exact v26.9.1 APIs: fs.cha, fs.unique("file", ...), fs.remove("file", ...),
--    Url(url), f.cha, url.spec.{is_regular, is_search}, url.path (non-nil even for sftp://).
-- ---------------------------------------------------------------------------
test(
	"main.lua strict Yazi 26.9.1 e2e: preload, peek, portrait zoom, spot, menu, dry-run, cancel, search://, SFTP",
	function()
		local files_on_disk = {}
		local shown_images = {}
		local preview_widgets = {}
		local spotted_tables = {}
		local notifications = {}
		local last_magick_args = nil
		local sync_state = {}
		local exif_probe_calls = 0
		local exif_batch_calls = 0
		local confirm_answer = true
		local which_answer = nil

		-- Faithful Yazi 26.9.1 Url mock: has .path (non-nil even for sftp://!) and .spec.{is_regular, is_search}.
		local function make_url(str, opts)
			opts = opts or {}
			local is_reg = opts.is_regular
			local is_search = opts.is_search == true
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

		local function mock_json_encode(t)
			if type(t) == "table" and t.v and type(t.exif) == "table" then
				return string.format(
					"V=%d;MODEL=%s;TAG=%s;ORI=%s",
					t.v,
					tostring(t.exif.Model or ""),
					tostring(t.exif._preview_tag == false and "FALSE" or (t.exif._preview_tag or "")),
					tostring(t.exif.Orientation or "")
				)
			end
			return "{}"
		end
		local function mock_json_decode(s)
			if type(s) ~= "string" then
				return nil, "not string"
			end
			local v, model, tag, ori = s:match("^V=(%d+);MODEL=([^;]*);TAG=([^;]*);ORI=([^\r\n]*)")
			if v then
				local ex = {}
				if model ~= "" then
					ex.Model = model
				end
				if tag == "FALSE" then
					ex._preview_tag = false
				elseif tag ~= "" then
					ex._preview_tag = tag
				end
				if ori ~= "" then
					ex.Orientation = tonumber(ori)
				end
				return { v = tonumber(v), exif = ex }, nil
			end
			if s == "MOCK_RAW_PROBE" then
				return { { Make = "NIKON", Model = "Z8", Orientation = 6, JpgFromRaw = "(Binary data 1024 bytes)" } }, nil
			end
			if s == "MOCK_RAW_NO_PREVIEW" then
				return { { Make = "NIKON", Model = "Z8" } }, nil
			end
			if s == "MOCK_RENAME_BATCH_1" then
				return {
					{
						SourceFile = "/shoot/DSC_0001.NEF",
						Make = "NIKON",
						DateTimeOriginal = "2026:05:12 18:11:59",
						SubSecTimeOriginal = "42",
					},
				},
					nil
			end
			if s == "MOCK_RENAME_BATCH_2" then
				return {
					{
						SourceFile = "/shoot/DSC_0002.NEF",
						Make = "NIKON",
						DateTimeOriginal = "2026:05:12 18:12:00",
						SubSecTimeOriginal = "01",
					},
				},
					nil
			end
			if s == "MOCK_RENAME_VIDEO" then
				return {
					{ SourceFile = "/shoot/CLIP_0001.MOV", CreationDate = "2026:05:12 18:15:00+09:00" },
				}, nil
			end
			return nil, "invalid json"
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

		local old_globals = {
			ya = _G.ya,
			fs = _G.fs,
			ui = _G.ui,
			rt = _G.rt,
			th = _G.th,
			cx = _G.cx,
			Url = _G.Url,
			Err = _G.Err,
			Command = _G.Command,
		}
		local orig_io_open = io.open

		local real_file = {
			url = make_url("/shoot/DSC_0001.NEF"),
			cha = { len = 48000000, mtime = 1715537519, is_dir = false },
		}
		local real_job = {
			file = real_file,
			area = { x = 0, y = 0, w = 80, h = 20 },
			skip = 0,
			sig = 42,
			scope = "tab-1",
		}
		local plugin_ref

		_G.Url = function(u)
			if type(u) == "table" and u._s then
				return make_url(u._s, { path = u.path, is_regular = u.spec.is_regular, is_search = u.spec.is_search })
			end
			return make_url(tostring(u))
		end
		_G.Err = function(fmt, ...) return { _is_err = true, msg = string.format(fmt, ...) } end
		_G.rt = {
			preview = { image_delay = 0, max_width = 1600, max_height = 1200, image_quality = 75 },
			tasks = { image_alloc = 536870912, image_bound = { 5000, 5000 } },
			term = { cell_size = function() return 10, 20 end },
		}
		_G.th = { spot = { tbl_col = {}, tbl_cell = {} } }
		_G.cx = {
			active = {
				current = { cwd = make_url("/shoot"), hovered = real_file },
				selected = {},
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
						local meta_h = self._c[2].len
						return {
							{ x = area.x, y = area.y, w = area.w, h = area.h - meta_h },
							{ x = area.x, y = area.y + area.h - meta_h, w = area.w, h = meta_h },
						}
					end
					return l
				end,
			}),
			Line = function(spans) return make_widget("line", spans) end,
			Span = function(s) return make_widget("span", s) end,
			Text = function(t) return make_widget("text", t) end,
			Row = function(r) return make_widget("row", r) end,
			Table = function(rows) return make_widget("table", rows) end,
			Pos = function(p) return p end,
			Style = function()
				return { fg = function(self) return self end }
			end,
			truncate = function(s, opts) return s:sub(1, opts.max) end,
		}
		-- Exact v26.9.1 fs table: cha, create, write, rename, remove(kind, url), unique(kind, url), read_dir.
		local dirs_on_disk = { ["/shoot"] = true, ["/shoot/NKSC_PARAM"] = true, ["/cache"] = true }
		local function dir_has_children(d)
			local prefix = d .. "/"
			for p in pairs(files_on_disk) do
				if p:sub(1, #prefix) == prefix then
					return true
				end
			end
			for sub in pairs(dirs_on_disk) do
				if sub ~= d and sub:sub(1, #prefix) == prefix then
					return true
				end
			end
			return false
		end
		_G.fs = {
			cha = function(u)
				local s = tostring(u)
				if files_on_disk[s] ~= nil then
					return { is_dir = false }
				end
				if dirs_on_disk[s] then
					return { is_dir = true }
				end
				return nil
			end,
			create = function(kind, u)
				assert_true(kind == "dir" or kind == "dir_all", "fs.create expects 'dir' or 'dir_all'")
				local s = tostring(u)
				if files_on_disk[s] ~= nil or dirs_on_disk[s] then
					return false, "EEXIST"
				end
				dirs_on_disk[s] = true
				return true
			end,
			write = function(u, data)
				files_on_disk[tostring(u)] = data
				return true
			end,
			rename = function(a, b)
				files_on_disk[tostring(b)] = files_on_disk[tostring(a)]
				files_on_disk[tostring(a)] = nil
				return true
			end,
			remove = function(kind, u)
				local s = tostring(u)
				if kind == "file" then
					files_on_disk[s] = nil
					return true
				elseif kind == "dir" then
					if not dirs_on_disk[s] or dir_has_children(s) then
						return false, "ENOTEMPTY"
					end
					dirs_on_disk[s] = nil
					return true
				end
				error("unexpected fs.remove kind: " .. tostring(kind))
			end,
			unique = function(kind, u)
				assert_eq(kind, "file", "fs.unique expects kind='file'")
				local s = tostring(u) .. ".u1"
				files_on_disk[s] = ""
				return make_url(s)
			end,
			read_dir = function(dir_u)
				local prefix = tostring(dir_u) .. "/"
				local out = {}
				for p in pairs(files_on_disk) do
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
		io.open = function(path, mode)
			if mode == "r" and files_on_disk[path] ~= nil then
				local content = files_on_disk[path]
				return { read = function() return content end, close = function() end }
			end
			return orig_io_open(path, mode)
		end
		-- Exact v26.9.1 ya table (NO ya.clone!).
		_G.ya = {
			sync = function(fn)
				return function(...) return fn(sync_state, ...) end
			end,
			clamp = function(lo, v, hi) return math.max(lo, math.min(hi, v)) end,
			sleep = function() end,
			err = function() end,
			notify = function(n) notifications[#notifications + 1] = n end,
			confirm = function() return confirm_answer end,
			which = function() return which_answer end,
			json_encode = mock_json_encode,
			json_decode = mock_json_decode,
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
				files_on_disk[tostring(dst)] = "CACHED_IMG:" .. tostring(files_on_disk[tostring(src)] or src)
				return true
			end,
			image_show = function(u, rect)
				shown_images[#shown_images + 1] = { url = tostring(u), rect = rect }
				return rect, nil
			end,
			image_info = function() return { w = 6000, h = 4000, ori = 6 } end,
			preview_widget = function(job, w)
				assert(job.sig ~= nil, "PreviewLock requires job.sig")
				assert(job.scope ~= nil, "PreviewLock requires job.scope")
				preview_widgets[#preview_widgets + 1] = w
			end,
			spot_table = function(_job, t) spotted_tables[#spotted_tables + 1] = t end,
			emit = function(action, args)
				if action == "peek" and args.force and plugin_ref then
					plugin_ref:peek(real_job)
				end
			end,
		}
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
						exif_batch_calls = exif_batch_calls + 1
						local last = self._args[#self._args]
						local out = last:match("CLIP_0001") and "MOCK_RENAME_VIDEO"
							or (last:match("DSC_0002") and "MOCK_RENAME_BATCH_2" or "MOCK_RENAME_BATCH_1")
						return { status = { success = true, code = 0 }, stdout = out, stderr = "" }
					elseif self._args[1] == "-j" then
						exif_probe_calls = exif_probe_calls + 1
						local path = self._args[#self._args]
						if path:match("NO_EXIF") then
							return { status = { success = false, code = 1 }, stdout = "", stderr = "exiftool error" }
						elseif path:match("NO_PREVIEW") then
							return { status = { success = true, code = 0 }, stdout = "MOCK_RAW_NO_PREVIEW", stderr = "" }
						end
						return { status = { success = true, code = 0 }, stdout = "MOCK_RAW_PROBE", stderr = "" }
					elseif self._args[1] == "-b" then
						return { status = { success = true, code = 0 }, stdout = "JPEG_BYTES", stderr = "" }
					end
				elseif self._bin == "magick" then
					last_magick_args = table.concat(self._args, " ")
					local out_path = self._args[#self._args]:match("^WEBP:(.+)$")
					if out_path then
						files_on_disk[out_path] = "ZOOMED_WEBP"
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
			plugin.setup(sync_state, {
				preview = { fields = { "model" }, min_image_height = 6 },
				rename = { batch_chunk_size = 1 },
			})

			-- 1. Preload & Peek RAW (uses v26.9.1 fs.cha / fs.unique / fs.remove / info.ori)
			local done, perr = plugin:preload(real_job)
			assert_eq(done, true, "preload completes")
			assert_eq(perr, nil, "preload has no error")
			plugin:peek(real_job)
			assert_eq(exif_probe_calls, 1, "peek reuses cache")
			assert_eq(shown_images[#shown_images].rect.h, 19, "1 row reserved for model field")

			-- 2. RAW with no embedded preview: preload returns (true, Err) and peek renders Error widget
			local bad_raw = { url = make_url("/shoot/NO_PREVIEW.NEF"), cha = { len = 100, mtime = 1, is_dir = false } }
			local bad_job = { file = bad_raw, area = real_job.area, skip = 0, sig = 55, scope = "tab-1" }
			local bdone, berr = plugin:preload(bad_job)
			assert_eq(bdone, true, "permanent failure marks preload complete")
			assert_true(berr and berr._is_err, "permanent failure returns Err")
			plugin:peek(bad_job)
			assert_true(preview_widgets[#preview_widgets]._is_err, "peek surfaces Err via preview_widget")

			-- 3. Spot scrolling (skip = 0, then skip = 5) hits skip=0 cache
			plugin:spot({ file = real_file, skip = 0 })
			plugin:spot({ file = real_file, skip = 5 })
			assert_eq(#spotted_tables, 2, "spot_table rendered both times")

			-- 4. Portrait Zoom via interactive ya.which menu (item 6 = zoom +1)
			which_answer = 6
			plugin:entry({ args = {} })
			local zoomed = shown_images[#shown_images]
			assert_true(zoomed.url:match("%.zoom%.webp$") ~= nil, "menu zoom renders persistent zoom slot")
			assert_true(files_on_disk[zoomed.url] ~= nil, "zoom file stays on disk for Ueberzug++")
			assert_true(
				last_magick_args:find("-define filename:literal=true", 1, true) ~= nil,
				"protects special chars in input path"
			)
			assert_true(
				last_magick_args:find("-crop 3333x5000+0+0", 1, true) ~= nil,
				"portrait crop uses post-orient 4000x6000"
			)
			assert_true(last_magick_args:find("-limit memory 536870912", 1, true) ~= nil, "respects rt.tasks.image_alloc")

			-- 5. Zoom reset (0)
			plugin:entry({ args = { "zoom", "0" } })
			assert_true(not shown_images[#shown_images].url:match("%.zoom%.webp$"), "zoom reset renders base cache")

			-- 6. SFTP file rejected by cache.ensure_preview even though url.path is non-nil!
			local sftp_file =
				{ url = make_url("sftp://nas//photos/remote.nef"), cha = { len = 100, mtime = 1, is_dir = false } }
			local sftp_job = { file = sftp_file, area = real_job.area, skip = 0, sig = 66, scope = "tab-1" }
			local sdone, serr = plugin:preload(sftp_job)
			assert_eq(sdone, true, "SFTP preload marked complete")
			assert_true(serr and serr.msg:find("non-local", 1, true) ~= nil, "SFTP rejected despite non-nil url.path")

			-- 7. VFS directory guard for rename
			_G.cx.active.current.cwd = make_url("sftp://nas//photos")
			local notif_before = #notifications
			plugin:entry({ args = { "rename" } })
			assert_eq(#notifications, notif_before + 1, "VFS dir rejected")
			assert_eq(notifications[#notifications].level, "error", "VFS rejection is error level")

			-- 8. Dry-run and user-cancel leave disk untouched
			files_on_disk["/shoot/DSC_0001.NEF"] = "RAW_1"
			files_on_disk["/shoot/DSC_0002.NEF"] = "RAW_2"
			files_on_disk["/shoot/CLIP_0001.MOV"] = "VID_1"
			files_on_disk["/shoot/NKSC_PARAM/DSC_0001.NEF.nksc"] = "NKSC_1"
			_G.cx.active.current.cwd = make_url("/shoot")
			_G.cx.active.selected = {}
			plugin:entry({ args = { "rename", ["dry-run"] = true } })
			assert_eq(files_on_disk["/shoot/DSC_0001.NEF"], "RAW_1", "dry-run leaves files untouched")

			confirm_answer = false
			plugin:entry({ args = { "rename" } })
			assert_eq(files_on_disk["/shoot/DSC_0001.NEF"], "RAW_1", "cancel leaves files untouched")
			confirm_answer = true

			-- 8b. Selecting ONLY a directory named like a photo ignores it without falling back to cwd
			_G.cx.active.selected = {
				{ url = make_url("/shoot/album.jpg"), cha = { is_dir = true } },
			}
			notif_before = #notifications
			plugin:entry({ args = { "rename" } })
			assert_eq(#notifications, notif_before + 1, "directory-only selection reports warn")
			assert_eq(notifications[#notifications].level, "warn", "directory-only selection warns")
			assert_eq(files_on_disk["/shoot/DSC_0001.NEF"], "RAW_1", "cwd untouched when only a directory is selected")
			_G.cx.active.selected = {}

			-- 9. `--videos` filter renames ONLY the video, leaving photos untouched
			plugin:entry({ args = { "rename", videos = true } })
			assert_eq(files_on_disk["/shoot/2026-05-12_181500.MOV"], "VID_1", "video renamed")
			assert_eq(files_on_disk["/shoot/DSC_0001.NEF"], "RAW_1", "photo untouched by --videos")

			-- 10. Selected local files inside virtual `search://` view + 1 SFTP + 1 directory ignored
			exif_batch_calls = 0
			_G.cx.active.current.cwd =
				make_url("search://fd/shoot", { is_regular = false, is_search = true, path = "/shoot" })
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
			assert_eq(exif_batch_calls, 2, "chunked batch scan invoked 2 chunks")
			assert_eq(files_on_disk["/shoot/2026-05-12_181159_42.NEF"], "RAW_1", "search:// NEF 1 renamed")
			assert_eq(files_on_disk["/shoot/2026-05-12_181200_01.NEF"], "RAW_2", "search:// NEF 2 renamed")
			assert_eq(files_on_disk["/shoot/NKSC_PARAM/2026-05-12_181159_42.NEF.nksc"], "NKSC_1", "NKSC synced")

			-- 11. Date-folder grouping: rejects unsafe --folder-format, pre-scans existing destination date dir, relocates NKSC & cleans empty source NKSC_PARAM
			notif_before = #notifications
			plugin:entry({ args = { "rename", ["folder-format"] = "../escape" } })
			assert_eq(#notifications, notif_before + 1, "unsafe folder-format notifies")
			assert_eq(notifications[#notifications].level, "error", "unsafe folder-format is error level")

			files_on_disk["/shoot/2026-05-12_181159_42.NEF"] = nil
			files_on_disk["/shoot/2026-05-12_181200_01.NEF"] = nil
			files_on_disk["/shoot/2026-05-12_181500.MOV"] = nil
			files_on_disk["/shoot/NKSC_PARAM/2026-05-12_181159_42.NEF.nksc"] = nil
			files_on_disk["/shoot/DSC_0001.NEF"] = "NEW_RAW_1"
			files_on_disk["/shoot/NKSC_PARAM/DSC_0001.NEF.nksc"] = "NEW_NKSC_1"
			dirs_on_disk["/shoot/2026-05-12"] = true
			files_on_disk["/shoot/2026-05-12/2026-05-12_181159_42.NEF"] = "EARLIER_IMPORT"
			_G.cx.active.current.cwd = make_url("/shoot")
			_G.cx.active.selected = {}

			plugin:entry({ args = { "rename", group = true } })
			assert_eq(
				files_on_disk["/shoot/2026-05-12/2026-05-12_181159_42.NEF"],
				"EARLIER_IMPORT",
				"existing dest file untouched"
			)
			assert_eq(
				files_on_disk["/shoot/2026-05-12/2026-05-12_181159_42-1.NEF"],
				"NEW_RAW_1",
				"pre-scan avoided dest collision"
			)
			assert_eq(
				files_on_disk["/shoot/2026-05-12/NKSC_PARAM/2026-05-12_181159_42-1.NEF.nksc"],
				"NEW_NKSC_1",
				"NKSC relocated into date folder with matching -1 suffix"
			)
			assert_eq(dirs_on_disk["/shoot/NKSC_PARAM"], nil, "empty source NKSC_PARAM cleaned up")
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
)

print(string.format("\nSummary: %d passed, %d failed", passed, failed))
if failed > 0 then
	os.exit(1)
end
