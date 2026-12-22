-- Lofi Radio: keep playback at the LIVE point of the stream.
-- "Behind" = distance between what is being heard and the newest audio received.
-- Normal is 5-20 s. If it grows (pause, network stall, or the player opening the stream at the
-- start of YouTube's 1-hour replay window), jump forward to the newest audio.
local MAX_BEHIND = 40       -- seconds
local TARGET = 12           -- where to land behind the newest audio
local base_wall, base_pos = nil, nil
local utils = require "mp.utils"
local opts = { state = "" }   -- file that tells the tray app whether we are paused
require("mp.options").read_options(opts, "live")
local normal_bytes = mp.get_property_native("demuxer-max-bytes")

local function tell_app(paused)
    if opts.state == "" then return end
    local f = io.open(opts.state, "w")
    if f then
        f:write(utils.getpid() .. (paused and " paused" or " playing"))
        f:close()
    end
end
local last_jump, last_report = 0, 0

local function newest()
    local st = mp.get_property_native("demuxer-cache-state")
    return st and st["cache-end"] or nil
end

local function rebase()
    local t = mp.get_property_number("time-pos")
    if t then base_wall, base_pos = os.time(), t else base_wall = nil end
end
mp.register_event("file-loaded", function() base_wall = nil end)
mp.register_event("playback-restart", rebase)

local function reload(why)
    mp.msg.info("lofi-live: " .. why .. ", reopening at live")
    base_wall, last_jump = nil, os.time()
    mp.commandv("loadfile", mp.get_property("path"), "replace")
end

local function check()
    -- base_wall is set once sound has really started; before that time-pos reads 0
    if not base_wall or mp.get_property_bool("pause") then return end
    local pos, new = mp.get_property_number("time-pos"), newest()
    if not pos then return end
    local now = os.time()
    if new then
        local behind = new - pos
        if behind > MAX_BEHIND and now - last_jump >= 2 then
            last_jump = now
            mp.msg.info(string.format("lofi-live: %.0fs behind, jumping to live", behind))
            mp.commandv("seek", tostring(new - TARGET), "absolute+exact")
            return
        end
        if now - last_report >= 60 then
            last_report = now
            mp.msg.info(string.format("lofi-live: ok, %.0fs behind newest audio", behind))
        end
    end
    -- real time vs played time: catches computer sleep and long stalls
    if base_wall and (now - base_wall) - (pos - base_pos) > MAX_BEHIND and now - last_jump >= 10 then
        reload(string.format("lost %.0fs", (now - base_wall) - (pos - base_pos)))
    end
end
mp.add_periodic_timer(1, check)

-- Pause can come from the app, a media key, headphones or the Windows media panel. Whatever the
-- source: tell the app, and stop downloading while paused. Long pause -> resume at live.
local paused_at = nil
mp.observe_property("pause", "bool", function(_, paused)
    tell_app(paused)
    if paused then
        paused_at = os.time()
        mp.set_property_native("demuxer-max-bytes", 1024)
    elseif paused_at then
        local d = os.time() - paused_at
        paused_at = nil
        mp.set_property_native("demuxer-max-bytes", normal_bytes)
        if d > MAX_BEHIND then reload("resumed after " .. d .. "s pause") else rebase() end
    end
end)
