--- @since 26.9.1

-- photography.yazi: unified Yazi plugin for photography workflows
-- Roles: Preloader, Previewer, Spotter, and Functional Plugin (smart rename & RAW-aware zoom).

local M = {}

-- All ya.sync() blocks MUST live at the top level and exchange only Sendable values.
local get_opts = ya.sync(function(state) return state._opts end)

local get_zoom = ya.sync(
	function(state, url_key) return state._zoom_key == url_key and (state._zoom_level or 0) or 0 end
)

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

local get_rename_scope = ya.sync(function()
	local tab = cx.active
	if not tab then
		return nil
	end
	local cwd = tab.current.cwd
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
	return {
		cwd = cwd.spec.is_regular and tostring(cwd.path) or nil,
		selected = selected,
		skipped_nonlocal = skipped_nonlocal,
		has_selected = has_selected,
	}
end)

local function resolve_cfg() return require(".config").resolve(get_opts()) end

local MENU_ACTIONS = {
	{ on = "r", desc = "Smart rename (photos, videos & sidecars)", sub = "rename", args = { "rename" } },
	{
		on = "g",
		desc = "Rename & group into date folders",
		sub = "rename",
		args = { "rename", group = true },
	},
	{
		on = "d",
		desc = "Dry-run rename preview",
		sub = "rename",
		args = { "rename", ["dry-run"] = true },
	},
	{ on = "p", desc = "Smart rename photos only", sub = "rename", args = { "rename", photos = true } },
	{ on = "v", desc = "Smart rename videos only", sub = "rename", args = { "rename", videos = true } },
	{ on = "+", desc = "Zoom in hovered photo", sub = "zoom", args = { "zoom", "1" } },
	{ on = "-", desc = "Zoom out hovered photo", sub = "zoom", args = { "zoom", "-1" } },
	{ on = "0", desc = "Reset photo zoom", sub = "zoom", args = { "zoom", "0" } },
}

-- Runs synchronously in ~/.config/yazi/init.lua: store raw Sendable user options.
function M:setup(opts) self._opts = opts or {} end

function M:preload(job) return require(".preview").preload(job, resolve_cfg()) end

function M:peek(job)
	local zoom_level = get_zoom(tostring(job.file.url))
	return require(".preview").peek(job, resolve_cfg(), zoom_level)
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
	if sub == "rename" then
		return require(".rename").run(args, cfg, get_rename_scope)
	elseif sub == "zoom" then
		local delta = tonumber(args[2]) or 0
		local st = update_zoom(delta, cfg.zoom.min_level, cfg.zoom.max_level)
		if st and st.url then
			ya.emit("peek", { 0, force = true, only_if = st.url })
		end
	else
		ya.notify {
			title = "Photography",
			content = "Unknown subcommand: " .. tostring(sub) .. " (expected `rename` or `zoom`)",
			level = "warn",
			timeout = 4,
		}
	end
end

return M
