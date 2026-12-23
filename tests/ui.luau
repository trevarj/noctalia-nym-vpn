-- Synthetic time, process results and UI input. Capture the actual rendered
-- tree, including which controls can be reached without a pointer.
local now = 1700000000000
local values, listeners, streams, commands, notifications = {}, {}, {}, {}, {}
local view, bar, tooltip
local state = {}
function state.get(key) return values[key] end
function state.watch(key, fn)
	listeners[key] = listeners[key] or {}
	table.insert(listeners[key], fn)
end
function state.set(key, value)
	values[key] = table.clone(value)
	for _, fn in ipairs(listeners[key] or {}) do fn(values[key]) end
end

-- The host owns JSON parsing. Associate each synthetic line with the flat
-- object the parser would return; unknown input simulates malformed JSON.
local packets = {}
local function wire(event)
	local fields = {}
	for key, value in pairs(event) do
		local encoded = if type(value) == "string" then string.format("%q", value) else tostring(value)
		table.insert(fields, string.format('"%s":%s', key, encoded))
	end
	table.sort(fields)
	local line = "{" .. table.concat(fields, ",") .. "}"
	packets[line] = event
	return line
end
local host = {
	state = state,
	nowMs = function() return now end,
	json = { decode = function(line) return packets[line] end },
	setUpdateInterval = function(ms) assert(ms > 0) end,
	runStream = function(command, callback)
		assert(command == "exec noctalia-nymvpn watch")
		table.insert(streams, callback)
		return true
	end,
	runAsync = function(argv, callback, timeout)
		if argv[1] == "notify-send" then
			table.insert(notifications, argv)
			return true
		end
		assert(#argv == 2 and argv[1] == "noctalia-nymvpn" and timeout <= 60000)
		table.insert(commands, { action = argv[2], complete = callback })
		return true
	end,
}
local ui = {}
for _, kind in ipairs({ "row", "column", "label", "glyph", "separator", "image", "button", "scroll" }) do
	ui[kind] = function(props, children)
		props.kind, props.children = kind, children or {}
		return props
	end
end
local function load(name, api)
	local env = setmetatable(api or {}, { __index = getfenv(0) })
	env.ui, env.noctalia = ui, host
	env.require = function(path) return load(path) end
	local fn = assert(loadstring(sources[name], name))
	return setfenv(fn, env)() or env
end
local service = load("./service.luau")
load("./bar.luau", { barWidget = {
	render = function(node) bar = node.path end,
	setTooltip = function(rows)
		local items = {}
		for _, row in ipairs(rows) do table.insert(items, row[2]) end
		tooltip = table.concat(items, " ")
	end,
} })
local ticks
local panel = load("./panel.luau", { panel = {
	render = function(tree) view = tree end,
	setWantsSecondTicks = function(flag) ticks = flag end,
} })
local function inspect(node, labels, buttons)
	if node.kind == "button" then
		assert(node.text ~= "" and node.text and node.glyph and node.tooltip and node.tooltip ~= "")
		if node.enabled then table.insert(buttons, node) end
	else
		assert(not node.onClick, "unexpected interactive container")
	end
	if node.text then table.insert(labels, node.text) end
	for _, child in ipairs(node.children) do inspect(child, labels, buttons) end
end
local function screen()
	local labels, buttons = {}, {}
	inspect(view, labels, buttons)
	return table.concat(labels, " | "), buttons
end
local function has(text) return string.find(screen(), text, 1, true) ~= nil end
local function button(key)
	local _, buttons = screen()
	for _, node in ipairs(buttons) do if node.key == key then return node end end
	return nil
end
local function click(key)
	local node = assert(button(key), "Unavailable: " .. key .. " in " .. screen())
	node.onClick()
end
local function tick(ms)
	now += ms
	service.update()
	if ticks then panel.update() end
end
local function event(t) streams[#streams](wire(t)) end
local function snapshot(status, extra)
	local snap = extra and table.clone(extra) or {}
	snap.type, snap.state = "snapshot", status
	event(snap)
end
local function reply(action, outcome)
	local op = commands[#commands]
	assert(op.action == action, op.action)
	op.complete({ exitCode = 0, stdout = wire({ result = outcome }) })
end
local function confirm(action)
	click(action)
	local _, controls = screen()
	assert(#controls == 2 and controls[1].text == "Cancel" and controls[2].key == "confirm-" .. action)
	assert(has("outside Nym"))
	local before = #commands
	controls[2].onClick()
	assert(#commands == before, "double click bypassed confirmation")
	tick(600)
	controls[2].onClick()
	assert(commands[#commands].action == action and #commands == before + 1)
end

-- The bar, opening the panel and even a cold service start are passive.
panel.onOpen()
assert(bar == "icons/unchecked.svg" and has("Status not authorized"))
panel.onClose()
service.onResume()
panel.onOpen()
assert(#streams == 0 and #commands == 0)
local authorize = button("watch").onClick
authorize()
authorize()
event({ type = "authorizing" })
assert(#streams == 1 and not button("restart-service") and has("Waiting for system authorization"))
event({ type = "unavailable", reason = "denied" })
assert(has("access denied") and button("restart-service"))
click("watch")
local disconnected = { account = "ready", mode = "dvpn", configured_entry = "Automatic", configured_exit = "Poland" }
snapshot("disconnected", disconnected)
streams[1](wire({ type = "unavailable", reason = "lost" }))
assert(bar == "icons/off.svg" and has("Automatic → Poland") and not button("mode-dvpn"))
local stale = button("connect").onClick
click("mode-mixnet")
stale()
reply("mode-mixnet", "accepted")
assert(#commands == 1 and not button("connect") and has("waiting for NymVPN"))
snapshot("disconnected", disconnected)
assert(tooltip:find("dVPN") and not button("mode-dvpn"))
disconnected.mode = "mixnet"
snapshot("disconnected", disconnected)
assert(button("mode-dvpn") and not button("mode-mixnet") and tooltip:find("Mixnet"))
click("connect")
reply("connect", "accepted")
assert(bar == "icons/off.svg" and not button("connect"))
snapshot("connecting", { phase = "choosing-gateways" })
assert(bar == "icons/working.svg" and has("Choosing gateways") and not button("mode-dvpn"))
click("cancel")
local expired = button("confirm-cancel").onClick
for _ = 1, 3 do
	tick(5000)
	event({ type = "heartbeat" })
end
expired()
assert(not button("confirm-cancel") and #commands == 2)
local connected = { mode = "mixnet", account = "ready", entry = "Canada", exit = "Sweden", connected_at = now / 1000 - 1439 }
click("cancel")
snapshot("connected", connected)
assert(not button("confirm-cancel") and bar == "icons/connected.svg" and has("Canada") and has("23 min"))
assert(not tooltip:find("Canada") and not tooltip:find("Sweden"))
tick(1000)
assert(has("24 min"))
click("disconnect")
local closed = button("confirm-disconnect").onClick
panel.onClose()
assert(not has("Canada"))
panel.onOpen()
tick(600)
closed()
assert(#commands == 2 and #streams == 2)
click("disconnect")
snapshot("connected", connected)
click("dismiss")
assert(#commands == 2)
confirm("disconnect")
panel.onClose()
reply("disconnect", "denied")
panel.onOpen()
assert(has("not permitted") and has("Connected") and has("Sweden"))
click("reconnect")
snapshot("disconnecting", { reconnecting = true })
reply("reconnect", "accepted")
assert(has("Reconnecting") and not button("cancel") and not has("Sweden"))
snapshot("offline", { will_reconnect = true })
assert(has("Will reconnect") and bar == "icons/offline.svg")
confirm("cancel")
reply("cancel", "accepted")
snapshot("offline", { will_reconnect = false })
assert(has("No network") and not button("cancel") and not button("connect"))
snapshot("error", { reason = "DNS setup failed", account = "ready" })
assert(bar == "icons/error.svg" and has("DNS setup failed") and button("connect").text == "Retry" and button("disconnect"))
snapshot("disconnected", { account = "signed-out" })
assert(has("Sign in") and not button("connect"))
snapshot("disconnected", { account = "not-ready" })
assert(has("not ready") and not button("connect"))

-- Full snapshots, not cached data or a lone heartbeat, restore the route.
snapshot("connected", connected)
service.onSuspend()
service.onResume()
event({ type = "heartbeat" })
assert(not has("Canada") and not button("disconnect") and #streams == 2)
snapshot("connected", connected)
tick(8000)
event({ type = "heartbeat" })
tick(7000)
assert(has("Canada"))
tick(6000)
assert(has("connection lost") and not has("Canada") and not tooltip:find("Mixnet"))
snapshot("connected", connected)
assert(not has("Canada"))
confirm("restart-service")
commands[#commands].complete({ timedOut = true, stdout = wire({ result = "accepted" }) })
assert(has("outcome unknown") and not has("job completed") and #streams == 2)
click("watch")
snapshot("connected", connected)
confirm("restart-service")
reply("restart-service", "denied")
assert(has("not permitted") and has("Canada"))
confirm("restart-service")
event({ type = "unavailable", reason = "lost" })
assert(not button("watch") and not has("Canada"))
reply("restart-service", "accepted")
snapshot("connected", connected)
assert(has("Restart job completed") and has("Resume monitoring") and not has("Canada") and #streams == 3)
click("watch")
event({ type = "authorizing" })
tick(71000)
assert(has("Status unavailable") and #streams == 4)
click("watch")
snapshot("connected", connected)
streams[#streams]("invalid")
assert(has("Incompatible") and not has("Canada"))
click("watch")
snapshot("disconnected", disconnected)
click("connect")
reply("connect", "accepted")
for _ = 1, 4 do tick(4000) event({ type = "heartbeat" }) end
assert(has("no change confirmed") and button("connect"))

local exhausted = { account = "ready", reason = "Too many connection attempts", retries_exhausted = true }
snapshot("connecting")
snapshot("error", exhausted)
assert(#notifications == 0, "initial connection failure alerted as a reconnect")
snapshot("connected", connected)
panel.onClose()
snapshot("disconnecting", { reconnecting = true })
snapshot("offline", { will_reconnect = true })
snapshot("connecting")
snapshot("error", exhausted)
assert(#notifications == 1 and notifications[1][2] == "--app-name=NymVPN"
	and notifications[1][3] == "VPN reconnect failed" and notifications[1][4]:find("retry"))
snapshot("error", exhausted)
snapshot("error", { reason = exhausted.reason, retries_exhausted = true })
snapshot("connecting")
snapshot("error", exhausted)
assert(#notifications == 1, "an ongoing outage emitted duplicate notifications")
snapshot("connected", connected)
snapshot("disconnected", disconnected)
snapshot("connecting")
snapshot("error", exhausted)
assert(#notifications == 1, "an intentional disconnect left the alert armed")
snapshot("connected", connected)
snapshot("error", { reason = "DNS setup failed" })
assert(#notifications == 1, "an unrelated error emitted a retry notification")
snapshot("connected", connected)
snapshot("connecting")
snapshot("error", exhausted)
assert(#notifications == 2, "a later outage did not alert after recovery")
panel.onOpen()

service.onExit()
load("./service.luau")
assert(has("Status not authorized") and #streams == 6 and #commands == 9)
print("NymVPN UI traces passed")
