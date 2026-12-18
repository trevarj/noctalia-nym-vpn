--!nonstrict
-- Only the helper's six tunnel states have snapshots. In particular, a lost
-- stream, authorization prompt or failed action is never a disconnected VPN.
local model = {}

model.modes = { dvpn = "dVPN", mixnet = "Mixnet" }
model.phases = {
	["checking-account"] = "Checking account",
	["waiting-for-credentials"] = "Waiting for credentials",
	["choosing-gateways"] = "Choosing gateways",
	registering = "Registering",
	["starting-tunnel"] = "Starting tunnel",
}
model.marks = {
	connected = "connected", disconnected = "off", connecting = "working",
	disconnecting = "working", offline = "offline", error = "error",
	unchecked = "unchecked", denied = "unchecked", restarted = "unchecked",
	authorizing = "working", checking = "working", unavailable = "error",
	incompatible = "error", lost = "error",
}
local titles = {
	connected = "Connected", disconnected = "Disconnected", connecting = "Connecting",
	disconnecting = "Disconnecting", offline = "No network", error = "Connection error",
	unchecked = "Status not authorized", denied = "Status access denied",
	restarted = "Restart job completed", authorizing = "Waiting for system authorization",
	checking = "Checking status", unavailable = "Status unavailable",
	incompatible = "Incompatible service", lost = "Status connection lost",
}
local operations = {
	connect = "Connect", reconnect = "Reconnect", disconnect = "Disconnect", cancel = "Cancel connection",
	["mode-dvpn"] = "Switch to dVPN", ["mode-mixnet"] = "Switch to Mixnet", ["restart-service"] = "Restart service",
}
local results = {
	denied = "not permitted", unavailable = "service unavailable", rejected = "request rejected",
	failed = "request failed", ["not-found"] = "service not found", unknown = "outcome unknown",
	unconfirmed = "no change confirmed",
}

function model.title(report)
	if report.state == "disconnecting" and report.snapshot.reconnecting then
		return "Reconnecting"
	end
	return titles[report.state]
end

function model.actionText(report)
	if report.pending then
		local status = if report.waiting then "waiting for NymVPN" else "requesting system authorization"
		return operations[report.pending] .. ": " .. status
	end
	if report.failure then
		return operations[report.failure.action] .. ": " .. results[report.failure.result]
	end
	return nil
end

-- Shared by panel affordances and the service dispatch boundary. The helper
-- independently checks daemon preconditions after system authorization.
function model.can(report, action)
	local state, snap = report.state, report.snapshot
	if report.pending or state == "authorizing" or state == "checking" then
		return false
	end
	if action == "restart-service" then
		return true
	elseif not snap then
		return action == "watch"
	elseif action == "connect" then
		return (state == "disconnected" or state == "error") and snap.account == "ready"
	elseif action == "reconnect" then
		return state == "connected" and snap.account == "ready"
	elseif action == "disconnect" then
		return state == "connected" or state == "error"
	elseif action == "cancel" then
		return state == "connecting" or (state == "offline" and snap.will_reconnect == true)
	elseif action == "mode-dvpn" or action == "mode-mixnet" then
		return state == "disconnected" and action ~= "mode-" .. (snap.mode or "")
	end
	return false
end

return model
