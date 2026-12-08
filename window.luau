--!strict
-- Chats: a left sidebar with every omp chat on every attached Tern host (this machine and remotes).
-- Click a chat to jump to it, even on another host; click the open chat for Rename / Reset name.
-- ⌃⌘C opens the same list as a search picker, ⌃⌘R renames the chat in front.
--
-- How: plugin blocks live in one host's daemon and vanish when the window switches host, so the
-- sidebar is built from status-line segments (window chrome, which stays on every host) and
-- chats.css turns the status line into a left column. The window half sees every attached host
-- through cx.hosts and cx.agents.
--
-- Names: a name you gave wins; else omp's own session title (made by its small model), cached
-- once Tern has shown it; else the folder.
local tern = require("tern")

-- Desktop only: on a phone the left column would take most of the screen. Without this the
-- plugin adds nothing there (its stylesheet is installed below, not by the manifest).
if tern.runtime.os == "ios" then
	return
end
tern.css("chats", tern.fs.read(tern.plugin.dir .. "/chats.css"))

-- Hidden commands can't be run with cx:action, so keep every command's function to call directly.
local runs: { [string]: (any) -> () } = {}
local function command(def)
	runs[def.id] = def.run
	tern.command(def)
end

local MAX_HOSTS = 6
local MAX_CHATS = 40
local UUID = "%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x" -- session id
local POLL_MS = 2000

local function base(path: string): string
	return path:match("([^/]+)/*$") or path
end

local function oneline(s: string?, n: number): string
	if not s or s == "" then
		return ""
	end
	s = s:gsub("%s+", " ")
	local len = utf8.len(s)
	if len and len > n then
		return s:sub(1, (utf8.offset(s, n) or #s + 1) - 1) .. "…"
	end
	return s
end

local function short_host(name: string): string
	name = name:gsub("^[^@]+@", "")
	return (name:gsub("%-%x%x%x%x%x+$", "")) -- drop a generated suffix: "laptop-3fa9c2e" -> "laptop"
end

-- omp's pane title: drop its leading icon and any "TAG: " prefix.
local function clean_title(t: string?): string?
	if not t then
		return nil
	end
	t = t:gsub("^[^%w%(%[]+", ""):gsub("^%u+:%s*", ""):gsub("%s+·%s+#%d+$", ""):gsub("%s+$", "")
	if t == "" or t == "omp" or t:match("^[%w._-]+@[%w._-]+:") then
		return nil
	end
	return t
end

-- kv: names you gave and titles seen, keyed "<host name>/<pane>"
local function store(kind: string): { [string]: string }
	return tern.kv.get(kind) or {}
end

local function key(hostname: string, pane: number): string
	return hostname .. "/" .. tostring(pane)
end

type Slot = { pane: number, host: number, hostname: string, current: boolean, label: string, menu: number? }
local chat_slots: { [number]: Slot } = {}
local host_slots: { [number]: number } = {}
local segments: { any } = {}
local focused_slot: number? = nil
local last_state: { [string]: string } = {} -- "<host>/<pane>" -> state at the last refresh
local unread: { [string]: boolean } = tern.kv.get("unread") or {} -- finished, not opened since
local tabs_css = "-" -- the "tabs" sheet as installed ("-": clear what an older version left)
local segments_sig = "" -- what the sidebar last drew; unchanged rebuilds skip the redraw

-- Recent (closed) sessions per host, from `omp-recent` (in this folder) run on that machine.
local MAX_RECENT = 8
local RECENT_MS = 30000
type Recent = { id: string, title: string, cwd: string, mtime: number, parent: string?, last: string?, pane: number? }
-- Cached in kv so the section shows at once after a reload or restart, then refreshes.
local recent: { [string]: { Recent } } = tern.kv.get("recent") or {}
local lineage: { [string]: string } = tern.kv.get("lineage") or {} -- session id -> parent id, kept after delete
local recent_slots: { [number]: { host: number, hostname: string, item: Recent } } = {}
type MenuSlot = { host: number, item: Recent?, chat: number?, recent: number?, sure: boolean? }
local fork_slots: { [number]: MenuSlot } = {}
local armed_delete: string? = nil
local opened: { [string]: boolean } = {}

-- omp-recent ships inside this plugin. Locally it runs from here; on a remote host it is sent
-- over ssh to `python3 -` on stdin, so nothing has to be installed there.
local HELPER = tern.plugin.dir .. "/omp-recent"
local helper_src: string? = nil

local function shq(x: string): string
	return "'" .. x:gsub("'", "'\\''") .. "'"
end

local function recent_argv(h, args: { string }): ({ string }, string?)
	if h.kind == "local" then
		local argv = { "python3", HELPER }
		for _, a in args do
			table.insert(argv, a)
		end
		return argv, nil
	end
	helper_src = helper_src or tern.fs.read(HELPER)
	local remote = { "python3", "-" }
	for _, a in args do
		table.insert(remote, shq(a))
	end
	local alias = h.name:gsub("^[^@]+@", "")
	return { "ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", alias, table.concat(remote, " ") }, helper_src
end

-- Runs omp-recent on host h with args; cb(result, cx) like tern.process.run.
local function helper(h, args: { string }, cb)
	local argv, stdin = recent_argv(h, args)
	tern.process.run(argv, { timeout_ms = 10000, stdin = stdin }, cb)
end

local rebuild

local folders: { [string]: { string } } = tern.kv.get("folders") or {} -- host -> project folders
local roots: { [string]: string } = tern.kv.get("roots") or {} -- host -> projects root (omp-recent --folders)
local homes: { [string]: string } = tern.kv.get("homes") or {} -- host -> its home folder

-- A path for display: that host's own home folder as "~" (another user's home stays spelled out).
local function tilde(path: string, hostname: string?): string
	local home = hostname and homes[hostname]
	if home and (path == home or path:sub(1, #home + 1) == home .. "/") then
		return "~" .. path:sub(#home + 1)
	end
	return path
end

local inflight: { [string]: number } = {} -- host -> when its running session-list fetch began
local again: { [string]: boolean } = {} -- host -> fetch once more when the running one lands
local gone: { [string]: boolean } = {} -- session ids deleted here; hidden even if an older list has them
-- A fork just started from the sidebar: the next new chat pane on that host is shown under
-- `parent` at once, before omp has written the fork's session file.
local pending_fork: { host: number, parent: string, at: number, before: { [number]: boolean } }? = nil
local fork_pane: { [number]: string } = {} -- pane -> parent session, for forks started here

-- Projects: your own groups of chats across machines, in your order, kept by omp session id so a
-- chat stays in its project through restarts, /restart and reopening. Unassigned chats stay under
-- their machine.
local MAX_PROJECTS = 12
local projects: { { name: string, folded: boolean? } } = tern.kv.get("projects") or {}
local assign: { [string]: string } = tern.kv.get("assign") or {} -- session id -> project name
local proj_slots: { [number]: string } = {}

local function proj_index(name: string?): number?
	for i, p in projects do
		if p.name == name then
			return i
		end
	end
	return nil
end

-- A chat's project: its own, else its parent's (a fork joins the project it came from).
local function project_of(id: string?, parent: string?): string?
	local p = id and assign[id]
	if not p and parent and assign[parent] then
		p = assign[parent]
		if id then
			assign[id] = p
			tern.kv.set("assign", assign)
		end
	end
	return proj_index(p) and p or nil
end

-- Machine meters per host, from the same helper run as the session list (no extra trip):
-- { cpu, mem, disk = 0..1, swap = bytes }. Linux CPU comes as cumulative ticks; two readings
-- make a percentage.
local meters: { [string]: any } = {}
local last_ticks: { [string]: { number } } = {}
local function read_stats(host: string, s)
	local m = { swap = s.swap_used or 0, mem_total = s.mem_total }
	if s.cpu_ticks then
		local prev = last_ticks[host]
		last_ticks[host] = s.cpu_ticks
		if prev and s.cpu_ticks[2] > prev[2] then
			m.cpu = (s.cpu_ticks[1] - prev[1]) / (s.cpu_ticks[2] - prev[2])
		else
			m.cpu = meters[host] and meters[host].cpu
		end
	elseif s.cpu_pct then
		m.cpu = s.cpu_pct / 100
	end
	if s.mem_total and s.mem_total > 0 then
		m.mem = s.mem_used / s.mem_total
	end
	if s.disk_total and s.disk_total > 0 then
		m.disk = s.disk_used / s.disk_total
	end
	meters[host] = m
end

-- Session lists (and, unless `sessions_only`, project folders) from every connected host.
local function fetch_recent(cx, sessions_only: boolean?)
	for _, h in cx.hosts:list() do
		if h.state == "connected" and not sessions_only then
			helper(h, { "--folders" }, function(res, _cx)
				if res.status == 0 then
					local list = {}
					for line in res.stdout:gmatch("[^\n]+") do
						local ok, item = pcall(tern.json.decode, line)
						if ok and type(item) == "table" and item.root then
							roots[h.name] = item.root
							homes[h.name] = item.home
							tern.kv.set("roots", roots)
							tern.kv.set("homes", homes)
						elseif ok and type(item) == "table" and item.path then
							table.insert(list, item.path)
						end
					end
					folders[h.name] = list
					tern.kv.set("folders", folders)
				end
			end)
		end
		if h.state == "connected" and os.time() - (inflight[h.name] or 0) <= 20 then
			again[h.name] = true -- one is running: fetch once more when it lands (its data may be old)
		elseif h.state == "connected" then
			inflight[h.name] = os.time()
			helper(h, { tostring(MAX_RECENT + 6) }, function(res, cx2)
				inflight[h.name] = nil
				if again[h.name] then
					again[h.name] = nil
					if cx2 then
						fetch_recent(cx2, true)
					end
				end
				if res.status ~= 0 then
					return
				end
				local list = {}
				for line in res.stdout:gmatch("[^\n]+") do
					local ok, item = pcall(tern.json.decode, line)
					if ok and type(item) == "table" and item.stats then
						read_stats(h.name, item.stats)
					elseif ok and type(item) == "table" and not gone[item.id] then
						table.insert(list, item)
					end
				end
				recent[h.name] = list
				-- Remember every fork link, so deleting a middle chat keeps its forks under the grandparent.
				local changed = false
				for _, it in list do
					if it.parent and lineage[it.id] ~= it.parent then
						lineage[it.id] = it.parent
						changed = true
					end
				end
				if changed then
					tern.kv.set("lineage", lineage)
				end
				opened = {} -- resumed chats are open now and filtered by title; closed again, they come back
				tern.kv.set("recent", recent)
				if cx2 then
					rebuild(cx2)
				end
			end)
		end
	end
end

-- Drop a deleted session from the list right away; the helper's fetch confirms it later.
local function forget(cx, host: number, id: string)
	gone[id] = true
	for _, h in cx.hosts:list() do
		if h.id == host and recent[h.name] then
			for j = #recent[h.name], 1, -1 do
				if recent[h.name][j].id == id then
					table.remove(recent[h.name], j)
				end
			end
		end
	end
	rebuild(cx)
end

-- A new, forked or reopened chat writes its session file a moment after it starts, and only
-- then can it be placed in the tree: fetch the session lists (not folders) soon after a pane
-- event; overlapping requests coalesce per host.
local function refresh_soon()
	for _, ms in { 500, 1500, 3500, 8000 } do
		tern.timer(ms, function(cx)
			if cx then
				fetch_recent(cx, true)
			end
		end)
	end
end

local function ago(t: number): string
	local d = os.time() - t
	if d < 3600 then
		return math.max(1, d // 60) .. "m"
	elseif d < 86400 then
		return d // 3600 .. "h"
	end
	return d // 86400 .. "d"
end

function rebuild(cx)
	local hosts = cx.hosts:list()
	table.sort(hosts, function(a, b)
		if (a.kind == "local") ~= (b.kind == "local") then
			return a.kind == "local"
		end
		return a.name < b.name
	end)
	local by_pane = {}
	for _, h in hosts do
		for _, p in h.panes do
			by_pane[p] = h
		end
	end
	local groups = {}
	for _, a in cx.agents:list() do
		local h = by_pane[a.pane]
		if h and a.state ~= "exited" then
			groups[h.id] = groups[h.id] or {}
			table.insert(groups[h.id], a)
		end
	end

	local names, titles = store("names"), store("titles")
	local titles_changed = false
	local focused = cx.session:focused()
	local segs = {}
	chat_slots, host_slots, focused_slot = {}, {}, nil
	local proj_rows = {}
	for _, p in projects do
		proj_rows[p.name] = { open = {}, closed = {} }
	end
	recent_slots, fork_slots = {}, {}
	local nr, nf = 0, 0
	local n = 0
	for hi, h in hosts do
		if hi > MAX_HOSTS then
			break
		end
		host_slots[hi] = h.id
		local online = h.state == "connected"
		table.insert(segs, {
			text = short_host(h.name) .. (online and "" or "  " .. h.state),
			tone = h.current and "host-on" or "host",
			command = "plugin.chats.host" .. hi,
		})
		-- Meters on the host's own line, right side: cpu · mem · disk as a colored dot and a number.
		-- Green below 80%, amber from 80%, red from 92% (mem is red too once swap passes RAM).
		-- Hidden when the sidebar is too narrow for them beside the name.
		local m = online and meters[h.name]
		if m and (tern.kv.get("width") or 248) >= 220 then
			for _, k in { "cpu", "mem", "disk" } do
				local x = m[k]
				local level = not x and "na" or (x >= 0.92 or (k == "mem" and m.mem_total and m.swap >= m.mem_total)) and "bad" or x >= 0.8 and "warn" or "ok"
				table.insert(segs, {
					text = x and tostring(math.min(99, math.floor(x * 100 + 0.5))) or "–",
					tone = "meter-" .. k .. "-" .. level,
					command = "plugin.chats.host" .. hi,
				})
			end
		end
		if online then
			table.insert(segs, { text = "+", tone = "host-add", command = "plugin.chats.new" .. hi })
		end
		-- Sessions on this host from omp-recent: id by title (to find an open chat's session) and
		-- which ids exist (a fork is indented only when its parent is listed too).
		local sessions = recent[h.name] or {}
		local id_by_title, known = {}, {}
		for _, item in sessions do
			known[item.id] = item
			local t = clean_title(item.title) or base(item.cwd)
			id_by_title[t] = id_by_title[t] or {}
			table.insert(id_by_title[t], item) -- newest first
		end
		-- Fork tree: orders nodes ({id, parent}) so each sits under its nearest *shown* ancestor,
		-- with its depth. A deleted or hidden ancestor is skipped, so the tree rebalances itself:
		-- delete a parent and its forks move up a level. A node with no shown ancestor may name
		-- another node to sit under (`under`: a chat in the same tab as it).
		local function tree(nodes): { { node: any, depth: number } }
			local shown = {}
			for _, x in nodes do
				if x.id then
					shown[x.id] = x
				end
			end
			local function up(x)
				local p, hops = x.parent, 0
				while p and not shown[p] and hops < 50 do
					-- A deleted session is gone from `known`; its remembered parent keeps the chain.
					p = (known[p] and known[p].parent) or lineage[p]
					hops += 1
				end
				return p and shown[p]
			end
			local kids, roots = {}, {}
			for _, x in nodes do
				local p = up(x) or x.under
				if p and p ~= x then
					kids[p] = kids[p] or {}
					table.insert(kids[p], x)
				else
					table.insert(roots, x)
				end
			end
			local out, seen = {}, {}
			local function walk(x, d, last)
				if seen[x] then
					return
				end
				seen[x] = true
				table.insert(out, { node = x, depth = math.min(d, 3), last = last })
				local list = kids[x] or {}
				for j, c in list do
					walk(c, d + 1, j == #list)
				end
			end
			for _, r in roots do
				walk(r, 0, false)
			end
			for _, x in nodes do -- a cycle can't hide anything
				walk(x, 0, false)
			end
			return out
		end
		-- Menu slot for a chat: clicking the open chat, or any closed chat, opens its menu
		-- (Tern sends no right-clicks to the status line, and overlaid buttons pass clicks through).
		local function menu_chip(slot: MenuSlot): number
			nf += 1
			fork_slots[nf] = slot
			return nf
		end
		local w = tern.kv.get("width") or 248
		local list = groups[h.id] or {}
		-- What each tab on this host holds, to show a chat's other panes ("⧉ 2") and the tabs that
		-- hold no chat at all (plain terminals, documents, browsers).
		local tab_panes, is_agent = {}, {}
		for _, a in list do
			is_agent[a.pane] = true
		end
		for _, p in h.panes do
			local info = cx.session:pane(p)
			if info and info.tab and not info.parked then
				tab_panes[info.tab] = tab_panes[info.tab] or {}
				table.insert(tab_panes[info.tab], info)
			end
		end
		table.sort(list, function(a, b)
			return a.pane > b.pane
		end)
		local first_open = #segs + 1
		-- A project mixes machines, so its rows name theirs first ("mac · photon · …").
		local hl = h.kind == "local" and (tern.runtime.os == "macos" and "mac" or "local") or short_host(h.name):lower()
		local entries = {} -- { seg, id, parent } per open chat, to move forks under their parent
		-- Exact pane -> session claims first, so a title guess never takes a session another pane
		-- really holds. Sources: omp-recent asked Tern which pane's process holds which file; or the
		-- pane's command line names it (`omp --resume <id>`, `--restore <file>`), which also works
		-- when Tern runs chats without its session daemon. `--fork <id>` is a new chat under <id>.
		local claim, fork_of, claimed = {}, {}, {}
		-- omp-recent reports the host's own pane id. The window numbers a remote pane differently:
		-- the host's id 0xHHH_LLLLLLLL shows here as 0x<host>_HHH_LLLLLL (observed with Tern 0.9.x).
		-- Unknown layouts just miss, leaving the title guess below.
		local remote = h.kind ~= "local"
		for _, a in list do
			local info = cx.session:pane(a.pane)
			local line = info and info.running and info.running.line or ""
			local flag, id = line:match("%-%-(%a+)[%s=]+%S-(" .. UUID .. ")")
			local own = remote and ((a.pane // 2 ^ 24) % 2 ^ 20) * 2 ^ 32 + a.pane % 2 ^ 24 or a.pane
			for _, it in sessions do
				if it.pane == own or ((flag == "resume" or flag == "restore") and it.id == id) then
					claim[a.pane] = it
				end
			end
			if flag == "fork" and not claim[a.pane] then
				fork_of[a.pane] = id
			end
			-- Forked from the sidebar a moment ago: the first chat pane that wasn't there before is it.
			local pf = pending_fork
			if pf and os.time() - pf.at > 60 then
				pending_fork, pf = nil, nil
			end
			if pf and pf.host == h.id and not claim[a.pane] and not fork_of[a.pane] and not pf.before[a.pane] then
				fork_pane[a.pane] = pf.parent
				pending_fork = nil
			end
			if fork_pane[a.pane] and not claim[a.pane] and not fork_of[a.pane] then
				fork_of[a.pane] = fork_pane[a.pane]
			end
			if claim[a.pane] then
				claimed[claim[a.pane].id] = true
			end
		end
		local free_by_title = {}
		for t, items in id_by_title do
			free_by_title[t] = {}
			for _, it in items do
				if not claimed[it.id] then
					table.insert(free_by_title[t], it)
				end
			end
		end
		for _, a in list do
			if n >= MAX_CHATS then
				break
			end
			n += 1
			local k = key(h.name, a.pane)
			local info = cx.session:pane(a.pane)
			local seen = clean_title(info and info.title)
			if seen and titles[k] ~= seen then
				titles[k] = seen
				titles_changed = true
			end
			local label = names[k] or titles[k] or "New chat"
			local on = a.pane == focused
			if on then
				focused_slot = n
			end
			chat_slots[n] = { pane = a.pane, host = h.id, hostname = h.name, current = h.current, label = label }
			local state = (a.state == "working" or a.state == "waiting_input") and a.state or "idle"
			-- Finished while you were elsewhere: "done-idle" (green) until you open the chat.
			local was = unread[k]
			if on or state ~= "idle" then
				unread[k] = nil
			elseif last_state[k] == "working" then
				unread[k] = true
			end
			if unread[k] ~= was then
				tern.kv.set("unread", unread)
			end
			last_state[k] = state
			if state == "idle" and unread[k] then
				state = "done-idle"
			end
			-- Which session file is this pane? An exact claim (above) wins; a new fork has no file yet
			-- and shows under its parent. Otherwise guess among same-titled sessions nobody claims,
			-- told apart by the start of the last reply, which both Tern and the file know.
			local session = claim[a.pane]
			local same = free_by_title[titles[k] or ""]
			local sure = session ~= nil or (same ~= nil and #same == 1)
			if not session and not fork_of[a.pane] and same then
				local mine = oneline(a.last_message, 60):gsub("…$", "")
				for j, it in same do
					if mine ~= "" and it.last and it.last:sub(1, #mine) == mine then
						session = table.remove(same, j)
						sure = true
						break
					end
				end
				-- No reply match: take a session that no other open pane's reply claims.
				if not session then
					for j, it in same do
						local taken = false
						for _, other in list do
							local o = oneline(other.last_message, 60):gsub("…$", "")
							if o ~= "" and it.last and it.last:sub(1, #o) == o then
								taken = true
							end
						end
						if not taken then
							session = table.remove(same, j)
							break
						end
					end
				end
				session = session or table.remove(same, 1)
			end
			-- One clickable card: the name, then a dim line with the folder and last message.
			-- Lines are cut here (CSS can't ellipsize each line of one element), sized to the sidebar width.
			local sub = oneline(a.last_message, 200)
			sub = oneline(base(a.cwd) .. (sub ~= "" and ("  ·  " .. sub) or ""), math.floor((w - 44) / 6.4))
			-- Text and indent are set in emit() below, once the nesting among open chats is known.
			local seg = { command = "plugin.chats.go" .. n }
			table.insert(segs, seg)
			table.insert(entries, {
				seg = seg, id = session and session.id, parent = session and session.parent or fork_of[a.pane],
				label = label, sub = sub, tone = (on and "on-" or ""), state = state,
				tab = info and info.tab, msg = oneline(a.last_message, 200),
				rank = (state == "working" and 2 or 0) + ((names[k] or titles[k]) and 1 or 0),
				panes = info and info.tab and tab_panes[info.tab] and #tab_panes[info.tab] or 1,
			})
			chat_slots[n].menu = menu_chip({ host = h.id, item = session, chat = n, sure = sure })
		end
		-- Chats sharing a tab: the working one, else a titled one, else the first, is the tab's row
		-- with "⧉ N"; the others sit under it as "same tab", unless they are forks under their parent.
		local main_of = {}
		for _, e in entries do
			if e.tab then
				local m = main_of[e.tab]
				if not m or e.rank > m.rank then
					main_of[e.tab] = e
				end
			end
		end
		for _, e in entries do
			local m = e.tab and main_of[e.tab]
			if m and m ~= e then
				e.under, e.mate = m, true
			end
		end
		-- Open chats as a tree: forks under the chat they came from.
		for j = #segs, first_open, -1 do
			table.remove(segs, j)
		end
		local open_ids = {}
		for _, row in tree(entries) do
			local e, d = row.node, row.depth
			if e.id then
				open_ids[e.id] = true
			end
			local p = project_of(e.id, e.parent)
			local into, sub = segs, e.sub
			if p then
				into, sub = proj_rows[p].open, hl .. "  ·  " .. e.sub
				-- In a project a fork stays indented only under a parent in the same project.
				if d > 0 and project_of(e.parent, nil) ~= p then
					d = 0
				end
			end
			local lvl = d > 0 and ("f" .. d .. (row.last and "L" or "") .. "-") or ""
			local room = w - 44 - 16 * d
			local cut = math.floor(room / 7.4)
			local name = (e.panes > 1 and not e.mate) and (oneline(e.label, cut - 4) .. "  ⧉ " .. e.panes) or oneline(e.label, cut)
			if e.mate then
				local what = e.msg ~= "" and e.msg or (e.state == "working" and "working" or "ready")
				sub = (p and (hl .. "  ·  ") or "") .. "same tab  ·  " .. what
			end
			e.seg.text = name .. "\n" .. oneline(sub, math.floor(room / 6.4))
			e.seg.tone = e.tone .. lvl .. e.state
			table.insert(into, e.seg)
		end
		-- Tabs without a chat: one quiet line each, named by its terminal's folder and what runs
		-- there (else the first pane's title), with "⧉ N" when it holds several panes.
		local others = {}
		for _, ps in tab_panes do
			local chat = false
			for _, info in ps do
				chat = chat or is_agent[info.pane]
			end
			if not chat then
				table.sort(ps, function(a, b)
					return (a.kind == "terminal") and (b.kind ~= "terminal") or ((a.kind == "terminal") == (b.kind == "terminal") and a.pane < b.pane)
				end)
				table.insert(others, ps)
			end
		end
		table.sort(others, function(a, b)
			return a[1].pane < b[1].pane
		end)
		for _, ps in others do
			if n >= MAX_CHATS then
				break
			end
			local main = ps[1]
			n += 1
			local on = false
			for _, info in ps do
				on = on or info.pane == focused
			end
			if on then
				focused_slot = n
			end
			local label, state
			if main.kind == "terminal" then
				local folder = (main.cwd == "" or main.cwd == homes[h.name]) and "~" or base(main.cwd)
				if main.exited then
					label, state = folder .. " · exited", "term-gone"
				elseif main.running and not main.at_prompt then
					label, state = folder .. " · " .. main.running.line, "term-busy"
				else
					label, state = folder, "term-ready"
				end
			else
				label, state = main.title ~= "" and main.title or (main.kind or "pane"), "tab-other"
			end
			chat_slots[n] = { pane = main.pane, host = h.id, hostname = h.name, current = h.current, label = label }
			local cut = math.floor((w - 44) / 7)
			table.insert(segs, {
				text = #ps > 1 and (oneline(label, cut - 4) .. "  ⧉ " .. #ps) or oneline(label, cut),
				tone = (on and "on-" or "") .. state,
				command = "plugin.chats.go" .. n,
			})
		end
		-- Closed chats: every listed session that isn't open (by id, so a fork with its parent's
		-- name still shows), as their own tree.
		local closed, shown = {}, 0
		for _, item in sessions do
			if shown < MAX_RECENT and not opened[item.id] and not open_ids[item.id] then
				shown += 1
				local p = project_of(item.id, item.parent)
				if p then
					-- A closed chat in a project: one dim row in that project.
					nr += 1
					recent_slots[nr] = { host = h.id, hostname = h.name, item = item }
					local room = w - 44
					table.insert(proj_rows[p].closed, {
						text = oneline(clean_title(item.title) or base(item.cwd), math.floor(room / 7.4)) .. "\n"
							.. oneline(hl .. "  ·  " .. base(item.cwd) .. "  ·  " .. ago(item.mtime), math.floor(room / 6.4)),
						tone = "recent",
						command = "plugin.chats.more" .. menu_chip({ host = h.id, item = item, recent = nr }),
					})
				else
					table.insert(closed, { id = item.id, parent = item.parent, item = item, title = clean_title(item.title) or base(item.cwd) })
				end
			end
		end
		local ordered = tree(closed)
		local folded = (tern.kv.get("folded") or {})[h.name]
		if #ordered > 0 then
			table.insert(segs, {
				text = (folded and "▸  " or "▾  ") .. "Closed  " .. #ordered,
				tone = "recent-head",
				command = "plugin.chats.fold" .. hi,
			})
		end
		for _, row in (folded and {} or ordered) do
			local c, d = row.node, row.depth
			local item, title = c.item, c.title
			nr += 1
			recent_slots[nr] = { host = h.id, hostname = h.name, item = item }
			local room = w - 44 - 16 * d
			table.insert(segs, {
				text = oneline(title, math.floor(room / 7.4)) .. "\n" .. oneline(base(item.cwd) .. "  ·  " .. ago(item.mtime), math.floor(room / 6.4)),
				tone = d > 0 and ("recent-f" .. d .. (row.last and "L" or "")) or "recent",
				command = "plugin.chats.resume" .. nr,
			})
			segs[#segs].command = "plugin.chats.more" .. menu_chip({ host = h.id, item = item, recent = nr })
		end
	end
	if titles_changed then
		tern.kv.set("titles", titles)
	end
	-- Projects come first: a header (click folds it, ⋯ opens its menu), its open chats, then its
	-- closed ones. The machines follow with their unassigned chats.
	local top = {}
	proj_slots = {}
	for pi, p in projects do
		if pi > MAX_PROJECTS then
			break
		end
		proj_slots[pi] = p.name
		local rows = proj_rows[p.name]
		local count = #rows.open + #rows.closed
		table.insert(top, {
			text = (p.folded and "▸  " or "▾  ") .. p.name .. (p.folded and count > 0 and ("  " .. count) or ""),
			tone = "proj",
			command = "plugin.chats.proj" .. pi,
		})
		table.insert(top, { text = "⋯", tone = "proj-more", command = "plugin.chats.projmenu" .. pi })
		if not p.folded then
			for _, x in rows.open do
				table.insert(top, x)
			end
			for _, x in rows.closed do
				table.insert(top, x)
			end
		end
	end
	if #top > 0 then
		for _, x in segs do
			table.insert(top, x)
		end
		segs = top
	end
	-- Shortcut legend, pinned to the bottom by chats.css: a label row, then its key chip on the same line.
	for i, row in {
		{ "Hide sidebar", "⌃⌘B", "plugin.chats.toggle" },
		{ "Calm mode", "⌃⌘M", "plugin.chats.calm" },
		{ "Search chats", "⌃⌘C", "plugin.chats.open" },
		{ "Rename chat", "⌃⌘R", "plugin.chats.rename" },
		{ "Fork chat", "⌃⌘F", "plugin.chats.fork_current" },
		{ "Move to project", "⌃⌘G", "plugin.chats.move_current" },
		{ "Delete chat", "⌃⌘⌫", "plugin.chats.delete_current" },
		{ "Close chat", "⌘W ⌘W", "close_pane" },
	} do
		table.insert(segs, { text = row[1], tone = i == 1 and "keys-first" or "keys", command = row[3] })
		table.insert(segs, { text = row[2], tone = "kbd", command = row[3] })
		if i == 1 then
			-- Width: two chips, the left one narrows and the right one widens.
			table.insert(segs, { text = "Width", tone = "keys", command = "plugin.chats.wider" })
			table.insert(segs, { text = "⌃⌘]", tone = "kbd", command = "plugin.chats.wider" })
			table.insert(segs, { text = "⌃⌘[", tone = "kbd-l", command = "plugin.chats.narrower" })
		end
	end
	-- (No hover link between sidebar rows and tabs: it needed `html:has(… :hover)` rules, and with
	-- those every pointer move restyled the whole window, up to ~10k elements a frame.)
	if tabs_css ~= "" then
		tabs_css = ""
		tern.css("tabs", "")
	end
	-- Redraw only on change: a redraw restyles every pane's status line (heavy :has() rules).
	local parts = table.create(#segs)
	for i, s in segs do
		parts[i] = (s.text or "") .. "\1" .. (s.tone or "") .. "\1" .. (s.command or "")
	end
	local sig = table.concat(parts, "\2")
	segments = segs
	if sig ~= segments_sig then
		segments_sig = sig
		tern.chrome.refresh()
	end
end

-- Every pane shows the same sidebar.
tern.chrome.status(function(_pane)
	return segments
end)

local function rename(cx, slot: Slot?)
	if not slot then
		cx:toast("info", "Open a chat first")
		return
	end
	-- Renames the session in omp itself (`/rename`), so the tab, notifications, /resume and this
	-- sidebar all show the same name. Empty asks omp to name it again from the conversation.
	cx:prompt({ value = slot.label, placeholder = "Rename chat  ·  leave empty to let omp name it", icon = "pencil", action = "rename" })
		:next(function(text, _err, cx2)
			if text == nil or not cx2 then
				return
			end
			text = text:gsub("[\r\n]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
			local names = store("names")
			names[key(slot.hostname, slot.pane)] = nil -- drop any sidebar-only name from before
			tern.kv.set("names", names)
			local ok, err = pcall(function()
				cx2:run(slot.pane, "/rename" .. (text ~= "" and (" " .. text) or "") .. "\r")
			end)
			if not ok then
				cx2:toast("error", "Couldn't rename that chat", tostring(err))
			end
			rebuild(cx2)
		end)
end

local function jump(cx, i: number)
	local slot = chat_slots[i]
	if not slot then
		return
	end
	if i == focused_slot and slot.menu then
		runs["more" .. slot.menu](cx)
		return
	end
	if not slot.current then
		cx.hosts:switch(slot.host)
	end
	local ok, err = pcall(function()
		cx.layout:focus(slot.pane)
	end)
	if not ok then
		cx:toast("error", "Couldn't open that chat", tostring(err))
	end
	rebuild(cx)
end

-- The focused pane when it is an idle shell (not an agent, nothing running) on `host`, else nil.
local function idle_shell(cx, host: number): number?
	for _, h in cx.hosts:list() do
		if h.id == host and not h.current then
			return nil
		end
	end
	local focused = cx.session:focused()
	local info = focused and cx.session:pane(focused)
	if not info or info.kind ~= "terminal" or info.busy then
		return nil
	end
	for _, a in cx.agents:list() do
		if a.pane == focused then
			return nil
		end
	end
	return focused
end

local function hidden()
	return false
end

for i = 1, MAX_CHATS do
	command({ id = "go" .. i, title = "Chat " .. i, available = hidden, run = function(cx)
		jump(cx, i)
	end })
end
for i = 1, MAX_HOSTS do
	command({ id = "host" .. i, title = "Host " .. i, available = hidden, run = function(cx)
		if host_slots[i] then
			cx.hosts:switch(host_slots[i])
			rebuild(cx)
		end
	end })
	command({ id = "fold" .. i, title = "Fold closed " .. i, available = hidden, run = function(cx)
		local h
		for _, x in cx.hosts:list() do
			if x.id == host_slots[i] then
				h = x
			end
		end
		if h then
			local folded = tern.kv.get("folded") or {}
			folded[h.name] = not folded[h.name] or nil
			tern.kv.set("folded", folded)
			rebuild(cx)
		end
	end })
	command({ id = "new" .. i, title = "New chat " .. i, available = hidden, run = function(cx)
		local host = host_slots[i]
		if not host then
			return
		end
		local hname
		for _, h in cx.hosts:list() do
			if h.id == host then
				hname = h.name
			end
		end
		-- Ask where: recent chat folders first, then every project folder, then any path.
		local items, seen = {}, {}
		-- Recent: where your last chats ran, with when. Projects: names only (they all live in
		-- the projects root, so the path adds nothing).
		for _, it in recent[hname or ""] or {} do
			local path = it.cwd
			if path and path ~= "" and not seen[path] and #items < 4 then
				seen[path] = true
				local root = roots[hname or ""]
				local inside = root and path:sub(1, #root + 1) == root .. "/"
				table.insert(items, {
					label = base(path), detail = inside and ago(it.mtime) .. " ago" or tilde(path, hname) .. "  ·  " .. ago(it.mtime) .. " ago",
					icon = "clock", group = "Recent", path = path,
				})
			end
		end
		for _, path in folders[hname or ""] or {} do
			if not seen[path] then
				seen[path] = true
				table.insert(items, { label = base(path), icon = "folder", group = "Projects", path = path })
			end
		end
		table.insert(items, { label = "Type a path…", icon = "folder-open", group = " ", other = true })
		local h
		for _, x in cx.hosts:list() do
			if x.id == host then
				h = x
			end
		end
		local function start(cx2, path: string)
			local pane = idle_shell(cx2, host)
			if pane then
				-- An empty shell is selected on that machine: start the chat in it, no new pane.
				cx2:run(pane, "cd " .. string.format("%q", path) .. " && omp\r")
			else
				cx2.hosts:switch(host)
				cx2.hosts:terminal(host, { cwd = path, command = "omp" })
			end
		end
		-- Finder-like walk: a folder's subfolders; ↵ on one goes in, "Start chat here" starts.
		local browse
		browse = function(cx2, dir: string)
			helper(h, { "--ls", dir }, function(res, cx3)
				if not cx3 then
					return
				end
				local here, rows = dir, {}
				for line in res.stdout:gmatch("[^\n]+") do
					local ok, it = pcall(tern.json.decode, line)
					if ok and type(it) == "table" then
						if it.here then
							here = it.here
						elseif it.error then
							cx3:toast("error", "Can't open that folder", it.error)
							return
						elseif it.name then
							table.insert(rows, { label = it.name, icon = "folder", group = "Folders", path = it.path, go = true })
						end
					end
				end
				local pretty = tilde(here, hname)
				local list = {
					{ label = "Start chat here", detail = pretty, icon = "play", act = "start" },
					{ label = "New folder…", icon = "plus", act = "mkdir" },
				}
				local parent = here:match("^(.*)/[^/]+$")
				if parent then
					table.insert(list, { label = "..", detail = "up to " .. (base(parent ~= "" and parent or "/")), icon = "arrow-up", path = parent ~= "" and parent or "/", go = true })
				end
				for _, r in rows do
					table.insert(list, r)
				end
				cx3:pick({ placeholder = short_host(hname or "") .. "  ·  " .. pretty, icon = "folder", action = "open", items = list })
					:next(function(item, _e, cx4)
						if not item or not cx4 then
							return
						end
						if item.go then
							browse(cx4, item.path)
						elseif item.act == "start" then
							start(cx4, here)
						elseif item.act == "mkdir" then
							cx4:prompt({ placeholder = "New folder in " .. pretty, icon = "plus", action = "create" })
								:next(function(name, _e2, cx5)
									if not name or name == "" or not cx5 then
										return
									end
									local path = here .. "/" .. name
									helper(h, { "--mkdir", path }, function(r2, cx6)
										if cx6 then
											if r2.status ~= 0 then
												cx6:toast("error", "Couldn't create the folder", r2.stderr)
											else
												browse(cx6, path)
											end
										end
									end)
								end)
						end
					end)
			end)
		end
		table.insert(items, 1, { label = "Browse…", detail = "any folder, or make one", icon = "folder-open", group = " ", browse = true })
		cx:pick({ placeholder = "Start a chat on " .. short_host(hname or "") .. " in…", icon = "folder", action = "open", items = items })
			:next(function(item, _err, cx2)
				if not item or not cx2 then
					return
				end
				if item.other then
					cx2:prompt({ placeholder = "Folder path on " .. short_host(hname or ""), icon = "folder", action = "open" })
						:next(function(path, _e, cx3)
							if path and path ~= "" and cx3 then
								browse(cx3, path)
							end
						end)
				elseif item.browse then
					browse(cx2, roots[hname or ""] or "~")
				else
					browse(cx2, item.path)
				end
			end)
	end })
end

-- Projects ---------------------------------------------------------------------------------------

local function save_projects()
	tern.kv.set("projects", projects)
	tern.kv.set("assign", assign)
end

local function clean(text: string?): string?
	text = text and (text:gsub("[\r\n]+", " "):gsub("^%s+", ""):gsub("%s+$", ""))
	return text ~= "" and text or nil
end

-- Pick a project for a chat (by session id), make a new one, or send it back to its machine.
function move_to(cx, id: string, title: string)
	local items = {}
	for _, p in projects do
		if assign[id] ~= p.name then
			table.insert(items, { label = p.name, icon = "folder", project = p.name })
		end
	end
	table.insert(items, { label = "New project…", icon = "plus", new = true, group = " " })
	if assign[id] then
		table.insert(items, { label = "Back to its machine", icon = "undo", back = true, group = " " })
	end
	cx:pick({ placeholder = "Move \"" .. oneline(title, 40) .. "\" to", icon = "folder", action = "choose", items = items })
		:next(function(item, _err, cx2)
			if not item or not cx2 then
				return
			end
			if item.new then
				cx2:prompt({ placeholder = "Project name", icon = "folder", action = "create" }):next(function(text, _e, cx3)
					local name = clean(text)
					if not name or not cx3 then
						return
					end
					if not proj_index(name) then
						if #projects >= MAX_PROJECTS then
							cx3:toast("info", "Up to " .. MAX_PROJECTS .. " projects")
							return
						end
						table.insert(projects, { name = name })
					end
					assign[id] = name
					save_projects()
					rebuild(cx3)
				end)
				return
			end
			assign[id] = item.project -- nil: back to its machine
			save_projects()
			rebuild(cx2)
		end)
end

for i = 1, MAX_PROJECTS do
	command({ id = "proj" .. i, title = "Fold project " .. i, available = hidden, run = function(cx)
		local k = proj_index(proj_slots[i])
		if k then
			projects[k].folded = not projects[k].folded or nil
			save_projects()
			rebuild(cx)
		end
	end })
	command({ id = "projmenu" .. i, title = "Project menu " .. i, available = hidden, run = function(cx)
		local name = proj_slots[i]
		local k = proj_index(name)
		if not k then
			return
		end
		local items = { { label = "Rename", icon = "pencil", act = "rename" } }
		if k > 1 then
			table.insert(items, { label = "Move up", icon = "arrow-up", act = "up" })
		end
		if k < #projects then
			table.insert(items, { label = "Move down", icon = "arrow-down", act = "down" })
		end
		table.insert(items, { label = "Delete project", detail = "chats go back to their machine", icon = "trash", act = "delete", tone = "danger", group = " " })
		cx:pick({ placeholder = name, icon = "folder", action = "run", items = items }):next(function(item, _err, cx2)
			k = proj_index(name)
			if not item or not cx2 or not k then
				return
			end
			if item.act == "up" or item.act == "down" then
				local j = item.act == "up" and k - 1 or k + 1
				projects[k], projects[j] = projects[j], projects[k]
			elseif item.act == "delete" then
				table.remove(projects, k)
				for id, v in assign do
					if v == name then
						assign[id] = nil
					end
				end
			elseif item.act == "rename" then
				cx2:prompt({ value = name, placeholder = "Project name", icon = "pencil", action = "rename" }):next(function(text, _e, cx3)
					local new, at = clean(text), proj_index(name)
					if not new or not cx3 or not at or (new ~= name and proj_index(new)) then
						return
					end
					projects[at].name = new
					for id, v in assign do
						if v == name then
							assign[id] = new
						end
					end
					save_projects()
					rebuild(cx3)
				end)
				return
			end
			save_projects()
			rebuild(cx2)
		end)
	end })
end

command({ id = "move_current", title = "Move chat to project…", icon = "folder", keys = { "ctrl+cmd+g" }, run = function(cx)
	rebuild(cx)
	local slot = focused_slot and chat_slots[focused_slot]
	local m = slot and slot.menu and fork_slots[slot.menu]
	if not (m and m.item) then
		cx:toast("info", "Open a chat first", "Or wait a few seconds: a new chat is not saved yet")
		return
	end
	move_to(cx, m.item.id, slot.label)
end })

for i = 1, MAX_HOSTS * MAX_RECENT do
	command({ id = "resume" .. i, title = "Resume " .. i, available = hidden, run = function(cx)
		local r = recent_slots[i]
		if not r then
			return
		end
		local cmd = "omp --resume " .. r.item.id
		-- Same machine and the focused pane is an idle shell: continue the chat right there.
		-- Otherwise (an agent or busy pane, or another machine) open it in a new tab.
		local focused = idle_shell(cx, r.host)
		if focused then
			cx:run(focused, "cd " .. string.format("%q", r.item.cwd) .. " && " .. cmd .. "\r")
		else
			cx.hosts:switch(r.host)
			cx.hosts:terminal(r.host, { cwd = r.item.cwd, command = cmd })
		end
		opened[r.item.id] = true -- hide it now; the open chat takes its place
		fetch_recent(cx)
	end })
	-- ⋯ menu: the actions a right-click would offer. Typing a row's letter filters to it.
	command({ id = "more" .. i, title = "Chat menu " .. i, available = hidden, run = function(cx)
		local m = fork_slots[i]
		if not m then
			return
		end
		local items = {}
		if m.chat then
			table.insert(items, { label = "Rename", detail = "R", icon = "pencil", act = "rename" })
		else
			table.insert(items, { label = "Reopen", detail = "O", icon = "arrow-right", act = "resume" })
		end
		if m.item then
			table.insert(items, { label = "Fork", detail = "F", icon = "branch", act = "fork" })
			table.insert(items, { label = "Move to project…", detail = "G", icon = "folder", act = "move" })
		end
		if m.chat then
			table.insert(items, { label = "Close", detail = "W", icon = "x", act = "close", group = " " })
			-- Delete only when this chat's session file is certain: two sessions with one title (a fork
			-- and its parent) could send the wrong file to the trash.
			if m.item and m.sure then
				table.insert(items, { label = "Delete", detail = "D", icon = "trash", act = "delete-open", tone = "danger", group = " " })
			end
		else
			table.insert(items, { label = "Delete", detail = "D", icon = "trash", act = "delete", tone = "danger", group = " " })
		end
		local title = m.chat and chat_slots[m.chat] and chat_slots[m.chat].label or (m.item and clean_title(m.item.title)) or "Chat"
		local function handle(item, _err, cx2)
			do
				if not item or not cx2 or not item.act then
					return
				end
				-- Delete is permanent: ask once more.
				if item.act:sub(1, 6) == "delete" and not item.confirmed then
					cx2:pick({ placeholder = "Delete \"" .. oneline(title, 40) .. "\" for good? This can't be undone.", icon = "trash", action = "choose", items = {
						{ label = "Cancel", icon = "undo" },
						{ label = "Delete permanently", icon = "trash", group = " ", act = item.act, confirmed = true },
					} }):next(handle)
					return
				end
				if item.act == "open" then
					runs["go" .. m.chat](cx2)
				elseif item.act == "rename" then
					rename(cx2, chat_slots[m.chat])
				elseif item.act == "resume" then
					runs["resume" .. m.recent](cx2)
				elseif item.act == "fork" then
					runs["fork" .. i](cx2)
				elseif item.act == "move" then
					move_to(cx2, m.item.id, title)
				elseif item.act == "close" then
					local slot = chat_slots[m.chat]
					if slot then
						pcall(function()
							cx2.layout:close(slot.pane)
						end)
						fetch_recent(cx2)
					end
				elseif item.act == "delete-open" and m.item then
					-- Close the chat, then move its session file to the trash.
					local slot = chat_slots[m.chat]
					if slot then
						pcall(function()
							cx2.layout:close(slot.pane)
						end)
					end
					forget(cx2, m.host, m.item.id)
					for _, h in cx2.hosts:list() do
						if h.id == m.host then
							helper(h, { "--delete", m.item.id }, function(res, cx3)
								if cx3 then
									if res.status ~= 0 then
										cx3:toast("error", "Couldn't delete that chat", res.stderr)
									end
									fetch_recent(cx3)
								end
							end)
						end
					end
				elseif item.act == "delete" and m.item then
					armed_delete = m.item.id -- chosen from the menu: no second click
					runs["delete" .. m.recent](cx2)
				end
			end
		end
		cx:pick({ placeholder = oneline(title, 48), icon = "sparkle", action = "run", items = items }):next(handle)
	end })
	-- ⑂: a new chat continuing from a copy of this one (omp --fork); the original is untouched.
	command({ id = "fork" .. i, title = "Fork " .. i, available = hidden, run = function(cx)
		local f = fork_slots[i]
		if not f then
			return
		end
		local cmd = "omp --fork " .. f.item.id
		local before = {}
		for _, a in cx.agents:list() do
			before[a.pane] = true
		end
		pending_fork = { host = f.host, parent = f.item.id, at = os.time(), before = before }
		local pane = idle_shell(cx, f.host)
		if pane then
			cx:run(pane, "cd " .. string.format("%q", f.item.cwd) .. " && " .. cmd .. "\r")
		else
			cx.hosts:switch(f.host)
			cx.hosts:terminal(f.host, { cwd = f.item.cwd, command = cmd })
		end
		rebuild(cx)
		refresh_soon()
	end })
	-- × arms; a second click within 3 s moves the session file to ~/.omp/agent/sessions-trash.
	command({ id = "delete" .. i, title = "Delete " .. i, available = hidden, run = function(cx)
		local r = recent_slots[i]
		if not r then
			return
		end
		if armed_delete ~= r.item.id then
			armed_delete = r.item.id
			rebuild(cx)
			local id = r.item.id
			tern.timer(3000, function(cx2)
				if armed_delete == id then
					armed_delete = nil
					if cx2 then
						rebuild(cx2)
					end
				end
			end)
			return
		end
		armed_delete = nil
		local h
		for _, x in cx.hosts:list() do
			if x.id == r.host then
				h = x
			end
		end
		if not h then
			return
		end
		forget(cx, r.host, r.item.id)
		helper(h, { "--delete", r.item.id }, function(res, cx2)
			if cx2 then
				if res.status ~= 0 then
					cx2:toast("error", "Couldn't delete that chat", res.stderr)
				end
				fetch_recent(cx2)
			end
		end)
	end })
end

command({ id = "fork_current", title = "Fork chat", icon = "branch", keys = { "ctrl+cmd+f" }, run = function(cx)
	rebuild(cx)
	local slot = focused_slot and chat_slots[focused_slot]
	local m = slot and slot.menu and fork_slots[slot.menu]
	if not (m and m.item) then
		cx:toast("info", "Open a chat first", "Or wait a few seconds: a new chat is not saved yet")
		return
	end
	runs["fork" .. slot.menu](cx)
end })

command({ id = "delete_current", title = "Delete chat…", icon = "trash", keys = { "ctrl+cmd+backspace" }, run = function(cx)
	rebuild(cx)
	local slot = focused_slot and chat_slots[focused_slot]
	local m = slot and slot.menu and fork_slots[slot.menu]
	if not (m and m.item) then
		cx:toast("info", "Open a chat first", "Or wait a few seconds: a new chat is not saved yet")
		return
	end
	if not m.sure then
		cx:toast("info", "Can't tell this chat's file apart", "Close it, then delete it from Closed")
		return
	end
	cx:pick({ placeholder = "Delete \"" .. oneline(slot.label, 40) .. "\" for good? This can't be undone.", icon = "trash", action = "choose", items = {
		{ label = "Cancel", icon = "undo" },
		{ label = "Delete permanently", icon = "trash", group = " ", go = true },
	} }):next(function(item, _err, cx2)
		if not (item and item.go and cx2) then
			return
		end
		pcall(function()
			cx2.layout:close(slot.pane)
		end)
		forget(cx2, m.host, m.item.id)
		for _, h in cx2.hosts:list() do
			if h.id == m.host then
				helper(h, { "--delete", m.item.id }, function(res, cx3)
					if cx3 then
						if res.status ~= 0 then
							cx3:toast("error", "Couldn't delete that chat", res.stderr)
						end
						fetch_recent(cx3)
					end
				end)
			end
		end
	end)
end })

command({ id = "rename", title = "Rename chat…", icon = "pencil", keys = { "ctrl+cmd+r" }, run = function(cx)
	rebuild(cx)
	rename(cx, focused_slot and chat_slots[focused_slot] or nil)
end })

-- ⌃⌘C: the same chats as a search picker.
command({ id = "open", title = "Chats…", icon = "sparkle", keys = { "ctrl+cmd+c" }, run = function(cx)
	rebuild(cx)
	local items = {}
	for i, slot in chat_slots do
		table.insert(items, { label = slot.label, group = short_host(slot.hostname), icon = "sparkle", i = i })
	end
	cx:pick({ placeholder = "Chats on every machine", icon = "sparkle", action = "open", items = items })
		:next(function(item, _err, cx2)
			if item and cx2 then
				jump(cx2, item.i)
			end
		end)
end })

local function poll_recent()
	tern.timer(RECENT_MS, function(cx)
		if cx then
			fetch_recent(cx)
		end
		poll_recent()
	end)
end
poll_recent()
tern.timer(500, function(cx)
	if cx then
		fetch_recent(cx)
	end
end)

local function poll()
	tern.timer(POLL_MS, function(cx)
		if cx then
			rebuild(cx)
		end
		poll()
	end)
end

-- The sidebar is the widget bar (Tern shows it by default; palette › Edit widgets keeps "status",
-- the plugin widget, in it).
local function start(cx)
	rebuild(cx)
end

tern.on("window_start", start)
tern.timer(0, function(cx)
	if cx then
		start(cx)
	end
end)
-- Sidebar width and collapse: ⌘B hides/shows, ⌃⌘[ / ⌃⌘] narrower/wider; remembered.
local MIN_W, MAX_W, STEP_W = 180, 420, 24

local function apply_layout()
	local w = math.clamp(tern.kv.get("width") or 248, MIN_W, MAX_W)
	if tern.kv.get("collapsed") then
		tern.css("layout", "#widgetbar{display:none !important}#panel{left:3px !important}")
	else
		tern.css("layout", string.format("html:root{--chats-w:%dpx}", w))
	end
end

local function resize(delta: number)
	tern.kv.set("collapsed", nil)
	tern.kv.set("width", math.clamp((tern.kv.get("width") or 248) + delta, MIN_W, MAX_W))
	apply_layout()
end

local function toggle()
	tern.kv.set("collapsed", not tern.kv.get("collapsed") or nil)
	apply_layout()
end

tern.override("toggle_sidebar", function(_cx)
	toggle()
	return true
end)
command({ id = "toggle", title = "Chats: hide/show sidebar", icon = "sidebar", keys = { "ctrl+cmd+b" }, run = function(_cx) toggle() end })
command({ id = "narrower", title = "Chats: narrower sidebar", icon = "sidebar", keys = { "ctrl+cmd+[" }, run = function(_cx) resize(-STEP_W) end })
command({ id = "wider", title = "Chats: wider sidebar", icon = "sidebar", keys = { "ctrl+cmd+]" }, run = function(_cx) resize(STEP_W) end })
apply_layout()

-- Calm mode: no animations or transitions anywhere in the window (spinners, shimmer, the blinking
-- caret, fades). Tern redraws the whole window every frame while anything animates; with calm on
-- it measured about half the frames and a quarter less GPU. The sidebar dots still show who works.
local function apply_calm()
	tern.css("calm", tern.kv.get("calm") and "*, *::before, *::after { animation: none !important; transition: none !important; }" or "")
end
command({ id = "calm", title = "Chats: calm mode (no animations, saves energy)", icon = "sparkle", keys = { "ctrl+cmd+m" }, run = function(cx)
	tern.kv.set("calm", not tern.kv.get("calm") or nil)
	apply_calm()
	cx:toast("info", tern.kv.get("calm") and "Calm mode on" or "Calm mode off", tern.kv.get("calm") and "No animations: fewer redraws, less energy" or "Animations are back")
end })
apply_calm()

-- Closing a block, tab or session that holds an omp chat asks first.
local function agents_in(cx, scope: string): { number }
	local agents = {}
	for _, a in cx.agents:list() do
		-- A chat with no messages yet has nothing to lose: it closes at once.
		local ok, msgs = pcall(function()
			return cx.agents:transcript(a.pane, { last = 1 })
		end)
		local empty = ok and type(msgs) == "table" and #msgs == 0
		if a.state ~= "exited" and not empty then
			agents[a.pane] = true
		end
	end
	local focused = cx.session:focused()
	local tab = focused and cx.session:tab_of(focused)
	local found = {}
	for _, p in cx.session:panes() do
		if agents[p.pane] and (scope == "session" or (scope == "tab" and cx.session:tab_of(p.pane) == tab) or p.pane == focused) then
			table.insert(found, p.pane)
		end
	end
	return found
end

-- First press shows a toast and arms; a second press of the same close within 3 s closes.
local armed: string? = nil
local KEYS = { close_pane = "⌘W", close_tab = "⌥⌘W", close_session = "the same command" }

for id, scope in { close_pane = "pane", close_tab = "tab", close_session = "session" } do
	tern.override(id, function(cx)
		local found = agents_in(cx, scope)
		if #found == 0 then
			return false -- nothing to lose: Tern closes it as usual
		end
		local mark = id .. ":" .. table.concat(found, ",")
		if armed == mark then
			armed = nil
			cx:command(id)
			return true
		end
		armed = mark
		local what = #found == 1 and "this chat" or (#found .. " chats")
		cx:toast("info", KEYS[id] .. " again to close " .. what)
		tern.timer(3000, function(_cx)
			if armed == mark then
				armed = nil
			end
		end)
		return true
	end)
end

-- Tern's events redraw at once. Pane changes and title changes (a chat names itself once its
-- session file exists; a rename) also refetch the session lists, a title burst only once.
local title_fetch = false
for _, name in { "focus", "title", "tab_created", "tab_closed", "pane_created", "pane_closed" } do
	tern.on(name, function(_ev, cx)
		rebuild(cx)
		if name == "pane_created" or name == "pane_closed" then
			refresh_soon()
		elseif name == "title" and not title_fetch then
			title_fetch = true
			tern.timer(5000, function(_cx)
				title_fetch = false -- at most one title-driven fetch per 5 s (each may be an ssh trip)
			end)
			tern.timer(700, function(cx2)
				if cx2 then
					fetch_recent(cx2, true)
				end
			end)
		end
	end)
end
poll()
