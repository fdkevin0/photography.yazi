-- Fullscreen Lightbox HUD modal controller for photography workflows (Yazi >= 26.9.1).
-- Owns Lightbox session state (HUD mode, filmstrip layout, key dispatch) while main.lua supplies thin ya.sync bridges.
local nksc = require(".nksc")
local util = require(".util")

local M = {}

local HUD_CYCLE = {
	compact = "full",
	full = "clean",
	clean = "compact",
}

-- Single source of truth for Lightbox keybindings (used by both silent key loop and `?` help popup).
M.KEYS = {
	{ on = "j", desc = "Next photo", action = "next", help = true },
	{ on = "<Down>", desc = "Next photo", action = "next" },
	{ on = "<Right>", desc = "Next photo", action = "next" },
	{ on = "l", desc = "Next photo", action = "next" },
	{ on = "k", desc = "Previous photo", action = "prev", help = true },
	{ on = "<Up>", desc = "Previous photo", action = "prev" },
	{ on = "<Left>", desc = "Previous photo", action = "prev" },
	{ on = "h", desc = "Previous photo", action = "prev" },
	{ on = "1", desc = "Rate 1 star (NKSC)", action = "rate", value = 1, help = true },
	{ on = "2", desc = "Rate 2 stars (NKSC)", action = "rate", value = 2, help = true },
	{ on = "3", desc = "Rate 3 stars (NKSC)", action = "rate", value = 3, help = true },
	{ on = "4", desc = "Rate 4 stars (NKSC)", action = "rate", value = 4, help = true },
	{ on = "5", desc = "Rate 5 stars (NKSC)", action = "rate", value = 5, help = true },
	{ on = "0", desc = "Clear rating (NKSC)", action = "rate", value = 0, help = true },
	{ on = "x", desc = "Mark rejected (NKSC)", action = "rate", value = -1, help = true },
	{ on = "c", desc = "Set color label 0-9 (NKSC)", action = "label", help = true },
	{ on = "+", desc = "Zoom in", action = "zoom_in", help = true },
	{ on = "=", desc = "Zoom in", action = "zoom_in" },
	{ on = "-", desc = "Zoom out", action = "zoom_out", help = true },
	{ on = "z", desc = "Reset zoom", action = "zoom_reset", help = true },
	{ on = "<Space>", desc = "Toggle select photo", action = "toggle_select", help = true },
	{ on = "i", desc = "Cycle HUD (compact / full EXIF / clean)", action = "cycle_hud", help = true },
	{ on = "f", desc = "Toggle fullscreen / filmstrip", action = "toggle_filmstrip", help = true },
	{ on = "?", desc = "Show Lightbox keybindings", action = "help", help = true },
	{ on = "q", desc = "Exit Lightbox", action = "quit", help = true },
	{ on = "<Esc>", desc = "Exit Lightbox", action = "quit" },
}

local function build_help_cands()
	local out = {}
	for _, item in ipairs(M.KEYS) do
		if item.help and item.action ~= "help" then
			out[#out + 1] = item
		end
	end
	return out
end

local HELP_CANDS = build_help_cands()

function M.next_hud_mode(current) return HUD_CYCLE[current] or "compact" end

local function refresh_peek(url)
	if url then
		ya.emit("peek", { 0, force = true, only_if = url })
	else
		ya.emit("peek", { 0, force = true })
	end
end

local function apply_mark(changes, cfg, bridge)
	local url = bridge.current_url()
	local path = util.local_path(url)
	if not path then
		ya.notify {
			title = "Photography NKSC",
			content = "Cannot write NKSC sidecar for non-local file.",
			level = "warn",
			timeout = 4,
		}
		return
	end
	local ok_mark, err = nksc.write(path, changes, cfg)
	if not ok_mark then
		ya.notify { title = "Photography NKSC", content = tostring(err), level = "warn", timeout = 4 }
		return
	end
	refresh_peek(url)
end

-- Execute a single Lightbox action. Returns false when Lightbox should exit, true otherwise.
local function dispatch(item, session, cfg, bridge)
	local action = item.action
	if action == "quit" then
		return false
	elseif action == "next" then
		ya.emit("arrow", { 1 })
	elseif action == "prev" then
		ya.emit("arrow", { -1 })
	elseif action == "rate" then
		apply_mark({ rating = item.value }, cfg, bridge)
	elseif action == "label" then
		local label = nksc.pick_label(cfg)
		if label ~= nil then
			apply_mark({ label = label }, cfg, bridge)
		end
	elseif action == "zoom_in" then
		refresh_peek(bridge.step_zoom(1, cfg.zoom.min_level, cfg.zoom.max_level))
	elseif action == "zoom_out" then
		refresh_peek(bridge.step_zoom(-1, cfg.zoom.min_level, cfg.zoom.max_level))
	elseif action == "zoom_reset" then
		refresh_peek(bridge.step_zoom(0, cfg.zoom.min_level, cfg.zoom.max_level))
	elseif action == "toggle_select" then
		ya.emit("toggle", {})
		refresh_peek(bridge.current_url())
	elseif action == "cycle_hud" then
		session.hud_mode = M.next_hud_mode(session.hud_mode)
		refresh_peek(bridge.apply(nil, session.hud_mode, session.filmstrip))
	elseif action == "toggle_filmstrip" then
		session.filmstrip = not session.filmstrip
		local ratio = session.filmstrip and cfg.lightbox.filmstrip_ratio or cfg.lightbox.fullscreen_ratio
		local url = bridge.apply(ratio, session.hud_mode, session.filmstrip)
		ya.emit("app:resize", {})
		refresh_peek(url)
	elseif action == "help" then
		local chosen_idx = ya.which { cands = HELP_CANDS, silent = false }
		local chosen = chosen_idx and HELP_CANDS[chosen_idx]
		if chosen then
			return dispatch(chosen, session, cfg, bridge)
		end
	end
	return true
end

-- Enter fullscreen Lightbox HUD mode, run the silent key loop, and always restore original layout on exit or error.
function M.run(cfg, bridge)
	local session = {
		hud_mode = cfg.lightbox.hud_mode,
		filmstrip = false,
	}
	local entered, reason = bridge.enter(cfg.lightbox.fullscreen_ratio, session.hud_mode)
	if not entered then
		if reason == "empty" then
			ya.notify {
				title = "Photography Lightbox",
				content = "No file to preview in Lightbox.",
				level = "warn",
				timeout = 4,
			}
		end
		return
	end

	local ok, err = pcall(function()
		ya.emit("app:resize", {})
		refresh_peek(bridge.current_url())

		while true do
			local idx = ya.which { cands = M.KEYS, silent = true }
			local chosen = idx and M.KEYS[idx]
			if chosen and not dispatch(chosen, session, cfg, bridge) then
				break
			end
		end
	end)

	bridge.exit(cfg.lightbox.reset_zoom_on_exit)
	ya.emit("app:resize", {})
	refresh_peek(bridge.current_url())

	if not ok then
		ya.err("photography lightbox error: " .. tostring(err))
		ya.notify { title = "Photography Lightbox", content = tostring(err), level = "error", timeout = 5 }
	end
end

return M
