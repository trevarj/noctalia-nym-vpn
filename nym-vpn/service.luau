--!nonstrict
local model = require("./lib/model.luau")
local state = noctalia.state
-- Plugin state survives entry reloads. Advance the revision, but never restore
-- a command, authorization, route or tunnel state from an earlier runtime.
local report = { state = "unchecked", revision = (state.get("report") or {}).revision or 0 }
local stream, operation
local suspended = false

local function publish()
	report.revision += 1
	state.set("report", report)
end

local function finish(result)
	if result then
		report.failure = { action = report.pending, result = result }
	end
	operation = nil
	report.pending, report.waiting = nil, nil
end

local function stopWatch(reason)
	stream = nil
	report.state, report.snapshot = reason, nil
	if report.waiting then
		finish("unconfirmed")
	end
end

local function changed(op, snap)
	if op.action == "mode-dvpn" then
		return snap.mode == "dvpn"
	elseif op.action == "mode-mixnet" then
		return snap.mode == "mixnet"
	elseif op.action == "reconnect" then
		return snap.state ~= "connected" or (snap.connected_at and snap.connected_at ~= op.started)
	elseif op.action == "cancel" then
		return snap.state ~= "connecting" and not (snap.state == "offline" and snap.will_reconnect)
	end
	return snap.state ~= op.initial
end

local tunnelStates = { connected = true, disconnected = true, connecting = true,
	disconnecting = true, error = true, offline = true }
local terminal = { unavailable = true, lost = true, incompatible = true, denied = true }
local accounts = { ready = true, ["signed-out"] = true, ["not-ready"] = true }
local labels = { "entry", "exit", "configured_entry", "configured_exit", "reason" }

local function validSnapshot(snap)
	if not tunnelStates[snap.state] or (snap.mode ~= nil and not model.modes[snap.mode])
		or (snap.phase ~= nil and not model.phases[snap.phase])
		or (snap.account ~= nil and not accounts[snap.account])
		or (snap.connected_at ~= nil and (type(snap.connected_at) ~= "number" or snap.connected_at <= 0))
		or (snap.retries_exhausted ~= nil and type(snap.retries_exhausted) ~= "boolean")
		or (snap.reconnecting ~= nil and type(snap.reconnecting) ~= "boolean")
		or (snap.will_reconnect ~= nil and type(snap.will_reconnect) ~= "boolean") then
		return false
	end
	for _, key in ipairs(labels) do
		local value = snap[key]
		if value ~= nil and (type(value) ~= "string" or #value > 256 or value:find("%c")) then
			return false
		end
	end
	return true
end

local function notifyReconnectFailure(session, snapshot)
	local status = snapshot.state
	if status == "connected" then
		session.hadTunnel = true
	elseif status == "error" then
		local notify = session.hadTunnel and snapshot.retries_exhausted
		session.hadTunnel = nil
		if notify then
			noctalia.runAsync({
				"notify-send", "--app-name=NymVPN", "VPN reconnect failed",
				"NymVPN ran out of reconnect attempts. Open the NymVPN widget to retry.",
			})
		end
	elseif status == "disconnected" or (status == "offline" and not snapshot.will_reconnect) then
		session.hadTunnel = nil
	end
end

local function onLine(session, line)
	if session ~= stream then
		return
	end
	local now = noctalia.nowMs()
	if not suspended and now >= session.deadline then
		stopWatch(if report.state == "authorizing" then "unavailable" else "lost")
		publish()
		return
	end
	-- The helper emits the complete snapshot on every verified refresh. Do
	-- not invalidate panel confirmations or repaint on identical samples.
	if not suspended and line == session.previous then
		session.deadline = now + 12000
		return
	end
	local event = noctalia.json.decode(line)
	local kind = if type(event) == "table" then event.type else nil
	if kind == "unavailable" and terminal[event.reason] then
		stopWatch(event.reason)
	elseif kind == "authorizing" and not session.started then
		session.started, session.deadline = true, now + 70000
		return
	elseif kind == "heartbeat" then
		-- Only an established watch may use heartbeats as proof of liveness.
		-- Initial authorization and resume require a complete fresh snapshot.
		if report.snapshot then
			session.deadline = now + 12000
		end
		return
	elseif kind == "snapshot" and validSnapshot(event) then
		if suspended then
			return
		end
		session.started, session.deadline, session.previous = true, now + 12000, line
		notifyReconnectFailure(session, event)
		report.state, report.snapshot = event.state, event
		if report.waiting and changed(operation, event) then
			finish()
		end
	else
		stopWatch("incompatible")
	end
	publish()
end

local function startWatch()
	local session = { deadline = noctalia.nowMs() + 5000 }
	stream = session
	report.state = "authorizing"
	-- runStream only accepts shell text. No substitutions, input or settings.
	if not noctalia.runStream("exec noctalia-nymvpn watch", function(line)
		onLine(session, line)
	end) then
		stopWatch("unavailable")
	end
end

local outcomes = { denied = true, unavailable = true, rejected = true,
	failed = true, ["not-found"] = true, unknown = true }

local function completed(op, result)
	if operation ~= op then
		return
	end
	local reply = not result.timedOut and not result.stdoutTruncated and noctalia.json.decode(result.stdout)
	local outcome = if type(reply) == "table" then reply.result else nil
	if outcomes[outcome] then
		finish(outcome)
	elseif outcome ~= "accepted" or result.exitCode ~= 0 then
		finish("unknown")
	elseif op.action == "restart-service" then
		finish()
		stopWatch("restarted")
	elseif not report.snapshot then
		finish("unconfirmed")
	elseif changed(op, report.snapshot) then
		-- Watch evidence can arrive before the one-shot process exits.
		finish()
	else
		report.waiting = true
		op.deadline = noctalia.nowMs() + 15000
	end
	publish()
end

function update()
	local now = noctalia.nowMs()
	if stream and not suspended and now >= stream.deadline then
		stopWatch(if report.state == "authorizing" then "unavailable" else "lost")
		publish()
	end
	if operation and now >= operation.deadline then
		finish(if report.waiting then "unconfirmed" else "unknown")
		publish()
	end
end

local function request(command)
	update()
	if suspended or command.revision ~= report.revision or not model.can(report, command.action) then
		return
	end
	local action = command.action
	report.failure = nil
	if action == "watch" then
		startWatch()
	else
		local op = {
			action = action, initial = report.state, started = report.snapshot and report.snapshot.connected_at,
			deadline = noctalia.nowMs() + 62000,
		}
		operation, report.pending = op, action
		if not noctalia.runAsync({ "noctalia-nymvpn", action }, function(result)
			completed(op, result)
		end, 60000) then
			finish("unavailable")
		end
	end
	publish()
end

local function invalidateSample()
	if stream and report.state ~= "authorizing" then
		stream.previous, stream.deadline = nil, noctalia.nowMs() + 12000
		report.state, report.snapshot = "checking", nil
		publish()
	end
end

function onSuspend()
	suspended = true
	invalidateSample()
end

function onResume()
	suspended = false
	invalidateSample()
	update()
end

function onConfigChanged()
	-- Keep the existing authorized stream across panel placement changes.
	update()
end

function onExit()
	suspended = true
	finish()
	stopWatch("unchecked")
	report.failure = nil
	publish()
end

state.watch("command", request)
noctalia.setUpdateInterval(1000)
publish()
