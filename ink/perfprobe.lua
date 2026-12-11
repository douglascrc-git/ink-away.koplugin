--[[
Perf probe: times the live pen path on a real reader, one summary per stroke.

Off unless the file `inkaway-perf.on` exists in KOReader's data folder (next to
crash.log) when Ink Away's view is first loaded. Summaries are appended to
`inkaway-perf.log` there, a moment after the pen rests, never while it draws.

What a line holds, all times in milliseconds as avg/p95/max:
  lag     pen sample's kernel timestamp -> the moment our handler got it
  frame   the whole stylus-frame handler (onStylusSlot)
  stamp   drawing the segment into the buffers (stampLive)
  paint   the view's paintTo (the blit to the screen buffer)
  repaint UIManager:_repaint as a whole (paints + refresh calls)
  fb.*    each refresh call to the display driver, by waveform, with its area
  seq     how long the panel took to finish an update the helper waited for
  lift.*  the same, for what ran after the pen lifted (finalize and its refreshes)
]]
local Probe = { on = false }

local time, UIManager, Screen, data_dir
local US_PER_MS = 1000
local cur            -- the stroke being measured (kept after its lift, until flushed)
local done = {}      -- finished strokes waiting to be written
local seq = 0
local flush_cb

local function now() return time.now() end
local function ms(d) return d / US_PER_MS end

local function series() return { n = 0 } end
local function add(s, v) local n = s.n + 1; s.n = n; s[n] = v end
local function fmt(s)
    local n = s.n
    if n == 0 then return "-" end
    local sum = 0
    for i = 1, n do sum = sum + s[i] end
    table.sort(s, function(a, b) return a < b end)
    return ("%.1f/%.1f/%.1f(n=%d)"):format(sum / n, s[math.max(1, math.ceil(n * 0.95))], s[n], n)
end

local function newStroke(tool)
    seq = seq + 1
    return {
        id = seq, tool = tool, t0 = now(), mem0 = collectgarbage("count"),
        lag = series(), frame = series(), gap = series(), rects = {},
        extra = {}, counts = {}, notes = {},
        live = { stamp = series(), paint = series(), repaint = series(), flush = 0, fb = {} },
        lift = { stamp = series(), paint = series(), repaint = series(), flush = 0, fb = {},
                 finalize = series(), commit = series() },
    }
end

-- the bucket a measurement belongs to: while the pen is down, or after its lift
local function bucket()
    if not cur then return nil end
    return cur.t_up and cur.lift or cur.live
end

local function fbLine(fb)
    local parts = {}
    for mode, e in pairs(fb) do
        parts[#parts + 1] = ("fb.%s=%s area=%dpx"):format(mode, fmt(e.t), e.area / math.max(1, e.t.n))
    end
    table.sort(parts)
    return table.concat(parts, " ")
end

local function line(s)
    local dur = ms((s.t_up or now()) - s.t0)
    local out = {
        ("#%d tool=%s dur=%.0fms samples=%d (%.0f/s) mem=%+.0fKB"):format(
            s.id, tostring(s.tool), dur, s.frame.n, s.frame.n * 1000 / math.max(1, dur),
            (s.mem1 or collectgarbage("count")) - s.mem0),
        ("  lag=%s gap=%s frame=%s"):format(fmt(s.lag), fmt(s.gap), fmt(s.frame)),
        ("  live: stamp=%s flushes=%d paint=%s repaint=%s %s"):format(
            fmt(s.live.stamp), s.live.flush, fmt(s.live.paint), fmt(s.live.repaint), fbLine(s.live.fb)),
        ("  lift: finalize=%s commit=%s paint=%s repaint=%s %s"):format(
            fmt(s.lift.finalize), fmt(s.lift.commit), fmt(s.lift.paint), fmt(s.lift.repaint),
            fbLine(s.lift.fb)),
    }
    if #s.rects > 0 then out[#out + 1] = "  slow refreshes while down: " .. table.concat(s.rects, "; ") end
    local ex = {}
    for k, v in pairs(s.extra) do ex[#ex + 1] = ("%s=%s"):format(k, fmt(v)) end
    for k, v in pairs(s.counts) do ex[#ex + 1] = ("%s=%d"):format(k, v) end
    for _, v in ipairs(s.notes) do ex[#ex + 1] = "[" .. v .. "]" end
    if #ex > 0 then out[#out + 1] = "  " .. table.concat(ex, " ") end
    return table.concat(out, "\n")
end

local function flush()
    if cur and cur.t_up then done[#done + 1] = cur; cur = nil end
    if #done == 0 then return end
    local f = io.open(data_dir .. "/inkaway-perf.log", "a")
    if f then
        for i = 1, #done do f:write(line(done[i]), "\n") end
        f:close()
    end
    done = {}
end

-- Extra figures from the code under test, kept with the current stroke.
function Probe.sample(key, v)
    if not cur then return end
    local e = cur.extra[key]
    if not e then e = series(); cur.extra[key] = e end
    add(e, v)
end
function Probe.count(key)
    if not cur then return end
    cur.counts[key] = (cur.counts[key] or 0) + 1
end
function Probe.note(text)
    if not Probe.on then return end
    if cur then cur.notes[#cur.notes + 1] = text end
end

-- While comparing ways of doing something by eye: each call takes the next of
-- `sets` (nil when the probe is off, or without a line `cycle` in inkaway-perf.on).
local turns = {}
function Probe.cycle(name, sets)
    if not Probe.on then return nil end
    local f = io.open(data_dir .. "/inkaway-perf.on", "r")
    local text = f and f:read("*a") or ""
    if f then f:close() end
    if not text:find("cycle", 1, true) then return nil end
    local n = (turns[name] or 0) % #sets + 1
    turns[name] = n
    Probe.note(name .. "=" .. n)
    return sets[n], n
end
function Probe.toast(text)
    if not Probe.on then return end
    UIManager:scheduleIn(0.8, function()
        local ok, Notification = pcall(require, "ui/widget/notification")
        if ok then UIManager:show(Notification:new{ text = text, timeout = 3 }) end
    end)
end

local function wrap(tbl, name, fn)
    local orig = tbl[name]
    if type(orig) ~= "function" then return end
    tbl[name] = fn(orig)
end

-- Time a method into the current bucket's series `key`.
local function timed(key)
    return function(orig)
        return function(...)
            local b = bucket()
            if not b then return orig(...) end
            local t = now()
            local r1, r2, r3, r4 = orig(...)
            add(b[key], ms(now() - t))
            return r1, r2, r3, r4
        end
    end
end

-- The clock a pen sample's timestamp is on is found from the first sample: the
-- one (monotonic or wall) that puts it a plausible moment in the past.
local lag_base
local function sampleLag(slot)
    local tv = slot and slot.timev
    if type(tv) ~= "number" then return nil end
    if lag_base == nil then
        local m, r = time.monotonic() - tv, time.realtime() - tv
        if m >= 0 and m < 5e6 then lag_base = "monotonic"
        elseif r >= 0 and r < 5e6 then lag_base = "realtime"
        else lag_base = false end
    end
    if not lag_base then return nil end
    return ms(time[lag_base]() - tv)
end

function Probe.install(View)
    if Probe.installed then return end
    Probe.installed = true
    local ok, DataStorage = pcall(require, "datastorage")
    if not ok then return end
    data_dir = DataStorage:getDataDir()
    local flag = io.open(data_dir .. "/inkaway-perf.on", "r")
    if not flag then return end
    flag:close()
    time = require("ui/time")
    UIManager = require("ui/uimanager")
    Screen = require("device").screen
    US_PER_MS = time.s(1) / 1000
    Probe.on = true
    flush_cb = function() flush() end

    -- A restart asked for from outside, so new code can be loaded without the
    -- reader in hand: a file named inkaway-restart put beside the log (over
    -- SSH) is taken as KOReader's own Restart, after everything is saved.
    local restart_flag = data_dir .. "/inkaway-restart"
    os.remove(restart_flag)
    local function watch()
        local asked = io.open(restart_flag, "r")
        if asked then
            asked:close()
            os.remove(restart_flag)
            local Event = require("ui/event")
            UIManager:broadcastEvent(Event:new("FlushSettings"))
            UIManager:broadcastEvent(Event:new("Restart"))
            return
        end
        UIManager:scheduleIn(3, watch)
    end
    UIManager:scheduleIn(3, watch)

    local f = io.open(data_dir .. "/inkaway-perf.log", "a")
    if f then
        f:write(("== probe on, %s, screen %dx%d ==\n"):format(os.date("%Y-%m-%d %H:%M:%S"),
            Screen:getWidth(), Screen:getHeight()))
        f:close()
    end

    wrap(View, "onStylusSlot", function(orig)
        return function(self, inp, slot)
            local t = now()
            local was = cur
            local r = orig(self, inp, slot)
            -- counted only for frames of a stroke already open (penDown opens it)
            if cur and cur == was and not cur.t_up then
                local lag = sampleLag(slot)
                if lag then add(cur.lag, lag) end
                if cur.t_last then add(cur.gap, ms(t - cur.t_last)) end
                cur.t_last = t
                add(cur.frame, ms(now() - t))
            end
            return r
        end
    end)
    wrap(View, "penDown", function(orig)
        return function(self, ...)
            if cur then done[#done + 1] = cur end
            UIManager:unschedule(flush_cb)
            cur = newStroke((self.tool or "?") .. "/" .. tostring(self.pen_style or "-")
                .. "/" .. tostring(self._live_mode or "?"))
            return orig(self, ...)
        end
    end)
    wrap(View, "penUp", function(orig)
        return function(self, ...)
            if cur and not cur.t_up then
                cur.t_up = now()
                cur.tool = cur.tool .. ">" .. tostring(self._live_mode or "?")
            end
            local r = orig(self, ...)
            if cur then cur.mem1 = collectgarbage("count") end
            UIManager:unschedule(flush_cb)
            UIManager:scheduleIn(1.5, flush_cb)
            return r
        end
    end)
    wrap(View, "stampLive", timed("stamp"))
    wrap(View, "paintTo", timed("paint"))
    wrap(View, "finalizeStroke", function(orig)
        return function(...)
            if not cur then return orig(...) end
            local t = now()
            local r = orig(...)
            add(cur.lift.finalize, ms(now() - t))
            return r
        end
    end)
    wrap(View, "flushPending", function(orig)
        return function(...)
            if not cur then return orig(...) end
            local t = now()
            local r = orig(...)
            add(cur.lift.commit, ms(now() - t))
            return r
        end
    end)
    wrap(View, "liveFlush", function(orig)
        return function(self, ...)
            local b = bucket()
            if b and self._live_pend then b.flush = b.flush + 1 end
            return orig(self, ...)
        end
    end)
    wrap(UIManager, "_repaint", timed("repaint"))
    -- how long the panel takes to finish an update, when someone waits for it
    wrap(Screen, "refreshWaitForLastImp", function(orig)
        return function(fb)
            local b = bucket()
            if not b then return orig(fb) end
            local t = now()
            local r = orig(fb)
            local e = b.fb.Wait
            if not e then e = { t = series(), area = 0 }; b.fb.Wait = e end
            add(e.t, ms(now() - t))
            return r
        end
    end)
    for _, mode in ipairs({ "Fast", "UI", "Partial", "Full", "FlashUI", "FlashPartial", "A2",
                            "NoMergeUI", "NoMergePartial" }) do
        wrap(Screen, "refresh" .. mode .. "Imp", function(orig)
            return function(fb, x, y, w, h, d)
                local b = bucket()
                if not b then return orig(fb, x, y, w, h, d) end
                local t = now()
                local r = orig(fb, x, y, w, h, d)
                local e = b.fb[mode]
                if not e then e = { t = series(), area = 0 }; b.fb[mode] = e end
                add(e.t, ms(now() - t))
                if mode ~= "Fast" and b == cur.live and #cur.rects < 6 then
                    cur.rects[#cur.rects + 1] = ("%s@%d,%d %dx%d"):format(mode, x or 0, y or 0, w or 0, h or 0)
                end
                e.area = e.area + (w or Screen:getWidth()) * (h or Screen:getHeight())
                return r
            end
        end)
    end
end

return Probe
