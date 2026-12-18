--!nonstrict
local model = require("./lib/model.luau")
local report, confirmation, displayedMinutes
local render

local prompts = {
	["restart-service"] = {
		title = "Restart NymVPN service?", text = "Restart", icon = "restart.svg",
		warning = "This interrupts NymVPN. Traffic may resume outside Nym. NymVPN may reconnect on its own.",
		hint = "Authorize status again after restart.",
		tooltip = "Restart nym-vpnd.service using system authorization",
	},
	disconnect = {
		title = "Disconnect NymVPN?", text = "Disconnect", icon = "disconnect.svg",
		warning = "Traffic may resume outside Nym.", tooltip = "Disconnect the VPN tunnel",
	},
	cancel = {
		title = "Cancel connection?", text = "Stop trying", icon = "player-stop",
		warning = "Stop this connection attempt. Traffic may resume outside Nym.",
		tooltip = "Cancel the connection attempt or automatic reconnect",
	},
}
local details = {
	unchecked = "Authorize read-only monitoring. This won’t connect the VPN or sign you in.",
	denied = "System authorization was denied or dismissed.",
	unavailable = "Couldn’t read status from the NymVPN service.",
	incompatible = "Check the NymVPN service and helper versions.",
	lost = "Resume monitoring to check the tunnel again.",
	restarted = "Service readiness and tunnel status are not yet known.",
	authorizing = "Requesting read-only access to NymVPN status.",
	checking = "Waiting for a fresh status from NymVPN.",
	disconnected = "No active route",
}
local accountIssues = {
	["signed-out"] = "Sign in to NymVPN first.", ["not-ready"] = "NymVPN account not ready.",
}

local function text(value, size, color, weight, align)
	return ui.label({
		text = value, fontSize = size, color = color or "on_surface_variant", fontWeight = weight or "normal",
		textAlign = align or "center", maxLines = 6,
	})
end

local function button(key, caption, icon, tooltip, variant, enabled, callback, size)
	local glyphSize = if size == "sm" then 20 else 18
	return ui.button({
		key = key, text = caption, tooltip = tooltip, fontSize = 13, glyphSize = glyphSize,
		glyph = if icon:sub(-4) == ".svg" then ui.image({ path = "icons/" .. icon }) else icon,
		variant = variant, controlSize = size or "lg", enabled = enabled, onClick = callback,
		flexGrow = if size == "sm" then 0 else 1,
	})
end

local function send(action, revision)
	if report and report.revision == revision and model.can(report, action) then
		noctalia.state.set("command", { action = action, revision = revision })
	end
end

local function control(action, caption, icon, tooltip, variant, size)
	local revision = report.revision
	return button(action, caption, icon, tooltip, variant, model.can(report, action), function()
		if not report or report.revision ~= revision or confirmation or not model.can(report, action) then
			return
		end
		if prompts[action] then
			confirmation = { action = action, revision = revision, opened = noctalia.nowMs() }
			render()
		else
			send(action, revision)
		end
	end, size)
end

local function confirmView(pending)
	local prompt = prompts[pending.action]
	local children = {
		text(prompt.title, 17, "on_surface", "bold"),
		text(prompt.warning, 14, "on_surface"),
	}
	if prompt.hint then
		table.insert(children, text(prompt.hint, 13))
	end
	-- Different keys, layout and focus targets from the originating controls.
	-- The guard also covers repeated activation on bottom-anchored panels.
	table.insert(children, ui.row({ gap = 8 }, {
		button("dismiss", "Cancel", "x", "Go back without making changes", "outline", true, function()
			confirmation = nil
			render()
		end),
		button("confirm-" .. pending.action, prompt.text, prompt.icon, prompt.tooltip, "destructive", true, function()
			if confirmation ~= pending then
				return
			end
			local age = noctalia.nowMs() - pending.opened
			if age >= 0 and age < 500 then
				return
			end
			confirmation = nil
			if age >= 500 and age < 15000 then
				send(pending.action, pending.revision)
			else
				render()
			end
		end),
	}))
	return ui.scroll({ key = "confirmation", flexGrow = 1, gap = 14 }, children)
end

local function elapsed()
	if report.state == "connected" and report.snapshot.connected_at then
		local seconds = noctalia.nowMs() / 1000 - report.snapshot.connected_at
		if seconds >= 0 then
			return math.floor(seconds / 60)
		end
	end
	return nil
end

local function detail(state, snap)
	if state == "connected" then
		local mode = model.modes[snap.mode]
		if not displayedMinutes then
			return mode
		end
		local duration = if displayedMinutes == 0 then "< 1 min" else tostring(displayedMinutes) .. " min"
		return if mode then mode .. " · " .. duration else duration
	elseif state == "connecting" then
		return model.phases[snap.phase]
	elseif state == "offline" and snap.will_reconnect then
		return "Will reconnect when online"
	elseif state == "error" then
		return snap.reason
	end
	return details[state]
end

local function status(state, snap)
	local mark = model.marks[state]
	local face = if mark == "working" then "working" else (snap and snap.mode) or "neutral"
	local color = if mark == "error" then "error" elseif mark == "connected" then "primary"
		elseif mark == "working" then "tertiary" else "on_surface"
	local nodes = {
		ui.row({ justify = "center", paddingV = 4 }, {
			ui.image({ path = "icons/marker-" .. face .. ".svg", width = 84, height = 84, colorize = true,
				opacity = if mark == "connected" or mark == "working" then 1 else 0.55 }),
		}),
		text(model.title(report), 17, color, "bold"),
	}
	local description = detail(state, snap)
	if description then
		table.insert(nodes, text(description, 13))
	end
	return ui.column({ key = "status", gap = 3 }, nodes)
end

local function route(snap)
	local function endpoint(label, country, align)
		return ui.column({ gap = 4, flexGrow = 1, tooltip = country }, {
			text(label, 12, nil, nil, align),
			text(country or "Unknown", 14, "on_surface", "medium", align),
		})
	end
	return ui.row({ key = "route", gap = 6, align = "center", paddingV = 10, paddingH = 12,
		fill = "surface_container", border = "outline_variant", borderWidth = 1, radius = 12 }, {
		endpoint("Entry", snap.entry, "start"),
		ui.glyph({ name = "arrow-right", size = 18, color = "on_surface_variant" }),
		endpoint("Exit", snap.exit, "end"),
	})
end

local function modes(snap)
	return ui.column({ key = "modes", gap = 7 }, {
		ui.row({ fill = "surface_container", padding = 2, radius = 21, gap = 4 }, {
			control("mode-dvpn", "dVPN", "bolt.svg", "Use dVPN for the next connection",
				if snap.mode == "dvpn" then "primary" else "ghost", "md"),
			control("mode-mixnet", "Mixnet", "eye-off", "Use Mixnet for the next connection",
				if snap.mode == "mixnet" then "primary" else "ghost", "md"),
		}),
		if snap.configured_entry or snap.configured_exit then
			text("Configured: " .. (snap.configured_entry or "Unknown") .. " → " .. (snap.configured_exit or "Unknown"), 12)
		else nil,
	})
end

local function actions(state, snap)
	local buttons = {}
	if not snap and state ~= "authorizing" and state ~= "checking" then
		local resume = state == "lost" or state == "restarted"
		table.insert(buttons, control("watch", if resume then "Resume monitoring" else "Authorize status",
			"key", "Authorize read-only NymVPN monitoring until the session ends", "primary"))
	elseif state == "connected" then
		table.insert(buttons, control("reconnect", "Reconnect", "rotate-clockwise", "Reconnect the VPN tunnel", "outline"))
	elseif state == "disconnected" or state == "error" then
		local mode = model.modes[snap.mode]
		table.insert(buttons, control("connect", if state == "error" then "Retry" else "Connect", "power",
			if mode then "Connect using " .. mode else "Connect using the configured mode", "primary"))
	elseif state == "connecting" or (state == "offline" and snap.will_reconnect) then
		table.insert(buttons, control("cancel", "Cancel connection…", "player-stop", prompts.cancel.tooltip, "outline"))
	end
	if state == "connected" or state == "error" then
		table.insert(buttons, control("disconnect", "Disconnect…", "disconnect.svg", prompts.disconnect.tooltip, "outline"))
	end
	if #buttons > 0 then
		return ui.row({ key = "actions", gap = 8 }, buttons)
	end
	return nil
end

render = function()
	if not report then
		return
	end
	if confirmation then
		panel.setWantsSecondTicks(true)
		panel.render(confirmView(confirmation))
		return
	end
	local state, snap = report.state, report.snapshot
	displayedMinutes = elapsed()
	panel.setWantsSecondTicks(displayedMinutes ~= nil)
	local body = {
		ui.row({ key = "header", align = "center", justify = "space_between" }, {
			ui.label({ text = "NymVPN", fontWeight = "bold", fontSize = 17 }),
			control("restart-service", "Restart…", "restart.svg", "Restart the NymVPN system service", "ghost", "sm"),
		}),
		ui.separator({ thickness = 1, color = "outline_variant" }),
		status(state, snap),
	}
	if state == "connected" then
		table.insert(body, route(snap))
	elseif state == "disconnected" then
		table.insert(body, modes(snap))
	end
	if (state == "disconnected" or state == "connected" or state == "error") and snap.account ~= "ready" then
		table.insert(body, text(accountIssues[snap.account] or "Account status unknown.", 13))
	end
	local action = model.actionText(report)
	if action then
		table.insert(body, text(action, 13, if report.failure then "error" else "tertiary"))
	end
	local controls = actions(state, snap)
	if controls then
		table.insert(body, controls)
	end
	panel.render(ui.scroll({ key = "nym", flexGrow = 1, gap = 10 }, body))
end

function update()
	if not report then
		return
	end
	if confirmation then
		local age = noctalia.nowMs() - confirmation.opened
		if age < 0 or age >= 15000 then
			confirmation = nil
			render()
		end
	elseif elapsed() ~= displayedMinutes then
		render()
	end
end

noctalia.state.watch("report", function(value)
	if report and value.revision > report.revision then
		report, confirmation = value, nil
		render()
	end
end)

function onOpen()
	report = noctalia.state.get("report") or { state = "unchecked", revision = 0 }
	confirmation = nil
	render()
end

function onClose()
	report, confirmation = nil, nil
	panel.setWantsSecondTicks(false)
	-- The host retains the last tree across closes, including route text.
	panel.render(ui.column({}, {}))
end
