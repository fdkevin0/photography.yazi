--- @since 26.9.1

-- photography.yazi: unified Yazi plugin for photography workflows
-- Roles: Preloader, Previewer, Spotter, Fullscreen Lightbox HUD, RAW-aware zoom, and transactional rename.

local M = {}

local function copy_ratio(r) return { r[1], r[2], r[3] } end

local function hovered_url()
	local h = cx.active and cx.active.current and cx.active.current.hovered
	return h and Url(h.url) or nil
end

-- All ya.sync() blocks MUST live at the top level and exchange only Sendable values.
local get_opts = ya.sync(function(state) return state._opts end)

local get_hovered_url = ya.sync(hovered_url)

local get_view_state = ya.sync(function(state, url_key)
	local zoom_level = state._zoom_key == url_key and (state._zoom_level or 0) or 0
	if not state._lightbox then
		return { zoom_level = zoom_level, lightbox = false }
	end
	local cur = cx.active and cx.active.current
	local hovered = cur and cur.hovered
	local total = cur and cur.files and #cur.files or 0
	local pos = (cur and cur.cursor and total > 0) and math.min(cur.cursor + 1, total) or 0
	local selected = (hovered and hovered:is_selected()) == true
	return {
		zoom_level = zoom_level,
		lightbox = true,
		hud_mode = state._hud_mode,
		filmstrip = state._filmstrip == true,
		pos = pos,
		total = total,
		selected = selected,
	}
end)

local update_zoom = ya.sync(function(state, delta, min_l, max_l)
	local h = cx.active.current.hovered
	if not h then
		return nil
	end
	local url_key = tostring(h.url)
	if delta == 0 or state._zoom_key ~= url_key then
		state._zoom_key = url_key
		state._zoom_level = 0
	end
	if delta ~= 0 then
		state._zoom_level = ya.clamp(min_l, (state._zoom_level or 0) + delta, max_l)
	end
	return { url = Url(h.url), level = state._zoom_level }
end)

local lightbox_enter = ya.sync(function(state, ratio, hud_mode)
	if state._lightbox then
		return false, "active"
	end
	if not hovered_url() then
		return false, "empty"
	end
	local saved = copy_ratio(rt.mgr.ratio)
	rt.mgr.ratio = copy_ratio(ratio)
	state._saved_ratio = saved
	state._lightbox = true
	state._filmstrip = false
	state._hud_mode = hud_mode
	return true, nil
end)

local lightbox_apply = ya.sync(function(state, ratio, hud_mode, filmstrip)
	if ratio then
		rt.mgr.ratio = copy_ratio(ratio)
	end
	state._hud_mode = hud_mode
	state._filmstrip = filmstrip == true
	return hovered_url()
end)

local lightbox_exit = ya.sync(function(state, reset_zoom)
	if state._saved_ratio then
		rt.mgr.ratio = copy_ratio(state._saved_ratio)
		state._saved_ratio = nil
	end
	state._lightbox = false
	state._filmstrip = false
	if reset_zoom then
		state._zoom_key = nil
		state._zoom_level = 0
	end
end)

local get_action_scope = ya.sync(function()
	local tab = cx.active
	if not tab then
		return nil
	end
	local cwd = tab.current.cwd
	local hovered = tab.current.hovered
	local selected, skipped_nonlocal, has_selected = {}, 0, false
	for _, f in pairs(tab.selected) do
		has_selected = true
		if not f.cha.is_dir then
			local u = f.url
			if u.spec.is_regular or u.spec.is_search then
				selected[#selected + 1] = tostring(u.path)
			else
				skipped_nonlocal = skipped_nonlocal + 1
			end
		end
	end
	local hovered_local = hovered
		and not hovered.cha.is_dir
		and (hovered.url.spec.is_regular or hovered.url.spec.is_search)
	return {
		cwd = cwd.spec.is_regular and tostring(cwd.path) or nil,
		selected = selected,
		skipped_nonlocal = skipped_nonlocal,
		has_selected = has_selected,
		hovered_path = hovered_local and tostring(hovered.url.path) or nil,
		hovered_nonlocal = (hovered and not hovered.cha.is_dir and not hovered_local) == true,
	}
end)

local function resolve_cfg() return require(".config").resolve(get_opts()) end

local MENU_ACTIONS = {
	{ on = "l", desc = "Open fullscreen Lightbox HUD", sub = "view", args = { "view" } },
	{ on = "m", desc = "Rate / label photo(s) (NKSC)", sub = "mark", args = { "mark" } },
	{ on = "r", desc = "Smart rename (photos, videos & sidecars)", sub = "rename", args = { "rename" } },
	{ on = "g", desc = "Rename & group into date folders", sub = "rename", args = { "rename", group = true } },
	{ on = "d", desc = "Dry-run rename preview", sub = "rename", args = { "rename", ["dry-run"] = true } },
	{ on = "p", desc = "Smart rename photos only", sub = "rename", args = { "rename", photos = true } },
	{ on = "v", desc = "Smart rename videos only", sub = "rename", args = { "rename", videos = true } },
	{ on = "+", desc = "Zoom in hovered photo", sub = "zoom", args = { "zoom", "1" } },
	{ on = "-", desc = "Zoom out hovered photo", sub = "zoom", args = { "zoom", "-1" } },
	{ on = "0", desc = "Reset photo zoom", sub = "zoom", args = { "zoom", "0" } },
}

local LIGHTBOX_BRIDGE = {
	enter = lightbox_enter,
	apply = lightbox_apply,
	exit = lightbox_exit,
	step_zoom = function(delta, min_l, max_l)
		local st = update_zoom(delta, min_l, max_l)
		return st and st.url or nil
	end,
	current_url = get_hovered_url,
}

-- Runs synchronously in ~/.config/yazi/init.lua: store raw Sendable user options.
function M:setup(opts) self._opts = opts or {} end

function M:preload(job) return require(".preview").preload(job, resolve_cfg()) end

function M:peek(job)
	local view_state = get_view_state(tostring(job.file.url))
	return require(".preview").peek(job, resolve_cfg(), view_state)
end

function M:seek() end

function M:spot(job) return require(".preview").spot(job, resolve_cfg()) end

function M:entry(job)
	local args = job.args or {}
	local sub = args[1]

	if not sub then
		local cand = ya.which { cands = MENU_ACTIONS }
		local chosen = cand and MENU_ACTIONS[cand]
		if not chosen then
			return
		end
		sub, args = chosen.sub, chosen.args
	end

	local cfg = resolve_cfg()
	if sub == "view" then
		return require(".lightbox").run(cfg, LIGHTBOX_BRIDGE)
	elseif sub == "mark" then
		return require(".nksc").run(args, cfg, get_action_scope)
	elseif sub == "rename" then
		return require(".rename").run(args, cfg, get_action_scope)
	elseif sub == "zoom" then
		local delta = tonumber(args[2]) or 0
		local st = update_zoom(delta, cfg.zoom.min_level, cfg.zoom.max_level)
		if st and st.url then
			ya.emit("peek", { 0, force = true, only_if = st.url })
		end
	else
		ya.notify {
			title = "Photography",
			content = "Unknown subcommand: " .. tostring(sub) .. " (expected `view`, `mark`, `rename`, or `zoom`)",
			level = "warn",
			timeout = 4,
		}
	end
end

return M
