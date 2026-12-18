--!nonstrict
local model = require("./lib/model.luau")
local mark

local function render(report)
	local nextMark = model.marks[report.state]
	if nextMark ~= mark then
		mark = nextMark
		-- Match the native 16px glyph tier (18px at bar 1.25 × widget 0.9).
		barWidget.render(ui.image({ path = "icons/" .. mark .. ".svg", width = 16, height = 16, colorize = true }))
	end
	local rows = { { "NymVPN", model.title(report) } }
	local snap = report.snapshot
	if snap and snap.mode then
		table.insert(rows, { if report.state == "connected" then "Mode" else "Configured", model.modes[snap.mode] })
	end
	if report.state == "connecting" and snap.phase then
		table.insert(rows, { "Phase", model.phases[snap.phase] })
	elseif report.state == "offline" and snap.will_reconnect then
		table.insert(rows, { "Tunnel", "Will reconnect when online" })
	end
	local action = model.actionText(report)
	if action then
		table.insert(rows, { "Action", action })
	end
	barWidget.setTooltip(rows)
end

noctalia.state.watch("report", render)
render(noctalia.state.get("report") or { state = "unchecked" })
