--[[
    1701 DeepSpaceScanner - Combat log recorder for BigWigs module development.

    Records combat log events during encounters, deduplicates them,
    and outputs structured data for building BigWigs boss modules.
]]

local PREFIX = "DSS"
local DB_NAME = "DeepSpaceScannerDB"
local MAX_SAMPLES = 3

local TRACKED_EVENTS = {
    -- Creature spell casts
    "CHAT_MSG_SPELL_CREATURE_VS_SELF_DAMAGE",
    "CHAT_MSG_SPELL_CREATURE_VS_PARTY_DAMAGE",
    "CHAT_MSG_SPELL_CREATURE_VS_CREATURE_DAMAGE",
    -- Debuffs applied
    "CHAT_MSG_SPELL_PERIODIC_SELF_DAMAGE",
    "CHAT_MSG_SPELL_PERIODIC_PARTY_DAMAGE",
    "CHAT_MSG_SPELL_PERIODIC_FRIENDLYPLAYER_DAMAGE",
    -- Boss self-buffs
    "CHAT_MSG_SPELL_PERIODIC_CREATURE_BUFFS",
    -- Buff/debuff fades
    "CHAT_MSG_SPELL_AURA_GONE_SELF",
    "CHAT_MSG_SPELL_AURA_GONE_PARTY",
    "CHAT_MSG_SPELL_AURA_GONE_OTHER",
    -- Boss dialogue
    "CHAT_MSG_MONSTER_YELL",
    "CHAT_MSG_MONSTER_EMOTE",
    "CHAT_MSG_RAID_BOSS_EMOTE",
    -- Creature melee
    "CHAT_MSG_COMBAT_CREATURE_VS_SELF_HITS",
    "CHAT_MSG_COMBAT_CREATURE_VS_PARTY_HITS",
    "CHAT_MSG_COMBAT_CREATURE_VS_CREATURE_HITS",
    "CHAT_MSG_COMBAT_CREATURE_VS_SELF_MISSES",
    "CHAT_MSG_COMBAT_CREATURE_VS_PARTY_MISSES",
    "CHAT_MSG_COMBAT_CREATURE_VS_CREATURE_MISSES",
    -- Deaths
    "CHAT_MSG_COMBAT_HOSTILE_DEATH",
}

local db
local frame
local raidRoster = {}
local rosterTimer = 0
local ROSTER_REFRESH_INTERVAL = 10

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

local function GetTime()
    return time()
end

local function GetDefaultSessionName()
    local zone = GetRealZoneText and GetRealZoneText() or "Unknown"
    return date("%Y-%m-%d") .. " " .. zone
end

local function RefreshRaidRoster()
    raidRoster = {}
    local numRaid = GetNumRaidMembers and GetNumRaidMembers() or 0
    for i = 1, numRaid do
        local name = UnitName("raid" .. i)
        if name then
            raidRoster[name] = true
        end
    end
    -- Also add party members if not in a raid
    if numRaid == 0 then
        local numParty = GetNumPartyMembers and GetNumPartyMembers() or 0
        for i = 1, numParty do
            local name = UnitName("party" .. i)
            if name then
                raidRoster[name] = true
            end
        end
    end
    -- Always include self
    local self_name = UnitName("player")
    if self_name then
        raidRoster[self_name] = true
    end
end

local function NormalizeMessage(message)
    if not message then
        return ""
    end

    local normalized = message

    -- Replace known raid member names with <player>
    for name, _ in pairs(raidRoster) do
        -- Replace name that appears as a whole word
        normalized = string.gsub(normalized, "(%W)" .. name .. "(%W)", "%1<player>%2")
        normalized = string.gsub(normalized, "^" .. name .. "(%W)", "<player>%1")
        normalized = string.gsub(normalized, "(%W)" .. name .. "$", "%1<player>")
        if normalized == name then
            normalized = "<player>"
        end
    end

    -- Replace damage/heal numbers: "for 1523" -> "for <N>"
    normalized = string.gsub(normalized, "for %d+", "for <N>")

    -- Replace stack/application counts: "(3)" -> "(<N>)"
    normalized = string.gsub(normalized, "%((%d+)%)", "(<N>)")

    -- Replace standalone numbers that look like damage amounts
    normalized = string.gsub(normalized, " %d+ ", " <N> ")

    return normalized
end

local function ExtractCreatureName(message)
    if not message then
        return "Unknown"
    end

    -- "Creaturename 's Spell" or "Creaturename's Spell"
    local _, _, name = string.find(message, "^(.-)%'s ")
    if name and name ~= "" then
        return name
    end

    -- "Creaturename begins to cast Spell"
    _, _, name = string.find(message, "^(.-) begins to cast")
    if name and name ~= "" then
        return name
    end

    -- "Creaturename begins to perform Spell"
    _, _, name = string.find(message, "^(.-) begins to perform")
    if name and name ~= "" then
        return name
    end

    -- "Creaturename hits/crits Player for..."
    _, _, name = string.find(message, "^(.-) hits ")
    if name and name ~= "" then
        return name
    end
    _, _, name = string.find(message, "^(.-) crits ")
    if name and name ~= "" then
        return name
    end

    -- "Creaturename misses Player"
    _, _, name = string.find(message, "^(.-) misses ")
    if name and name ~= "" then
        return name
    end

    -- "Creaturename gains Buff"
    _, _, name = string.find(message, "^(.-) gains ")
    if name and name ~= "" then
        return name
    end

    -- "Creaturename attacks Player"
    _, _, name = string.find(message, "^(.-) attacks ")
    if name and name ~= "" then
        return name
    end

    -- "You are afflicted by ..." -> player, not creature
    if string.find(message, "^You ") then
        return "You (self)"
    end

    -- Aura fades: "Spell fades from Player" - not useful for creature name
    if string.find(message, " fades from ") then
        return "Aura Fade"
    end

    -- Death: "Creaturename dies."
    _, _, name = string.find(message, "^(.-) dies%.")
    if name and name ~= "" then
        return name
    end

    return "Unknown"
end

local function MakeVariableName(text)
    if not text then
        return "unknown"
    end

    -- Extract the spell/ability name from common patterns
    local spell

    -- "begins to cast Spell."
    local _, _, s = string.find(text, "begins to cast (.-)%.")
    if s then spell = s end

    -- "begins to perform Spell."
    if not spell then
        _, _, s = string.find(text, "begins to perform (.-)%.")
        if s then spell = s end
    end

    -- "afflicted by Spell"
    if not spell then
        _, _, s = string.find(text, "afflicted by (.-)%.")
        if not s then
            _, _, s = string.find(text, "afflicted by (.+)")
        end
        if s then spell = s end
    end

    -- "gains Spell"
    if not spell then
        _, _, s = string.find(text, "gains (.-)%.")
        if not s then
            _, _, s = string.find(text, "gains (.+)")
        end
        if s then spell = s end
    end

    -- Fallback: use whole text
    if not spell then
        spell = text
    end

    -- Remove trailing periods and parenthetical stack counts
    spell = string.gsub(spell, "%.$", "")
    spell = string.gsub(spell, "%s*%(%d+%)$", "")
    spell = string.gsub(spell, "%s*%(<%w+>%)$", "")

    -- Convert to camelCase variable name
    -- Remove non-alphanumeric except spaces
    spell = string.gsub(spell, "[^%w%s]", "")
    spell = Lib1701.Trim(spell)

    -- Split into words and camelCase
    local result = ""
    local first = true
    for word in string.gfind(spell, "%S+") do
        if first then
            result = string.lower(word)
            first = false
        else
            result = result .. string.upper(string.sub(word, 1, 1)) .. string.lower(string.sub(word, 2))
        end
    end

    if result == "" then
        return "unknown"
    end

    return "trigger_" .. result
end

-- ---------------------------------------------------------------------------
-- Session management
-- ---------------------------------------------------------------------------

local function GetActiveSession()
    if not db or not db.activeSession then
        return nil
    end
    return db.sessions[db.activeSession]
end

local function CountEvents(session)
    if not session or not session.events then
        return 0
    end
    local count = 0
    for _ in pairs(session.events) do
        count = count + 1
    end
    return count
end

local function TotalEventOccurrences(session)
    if not session or not session.events then
        return 0
    end
    local total = 0
    for _, entry in pairs(session.events) do
        total = total + (entry.count or 0)
    end
    return total
end

-- ---------------------------------------------------------------------------
-- Event recording
-- ---------------------------------------------------------------------------

local function RecordEvent(eventType, message)
    local session = GetActiveSession()
    if not session then
        return
    end

    local normalized = NormalizeMessage(message)
    local key = eventType .. "|" .. normalized
    local now = GetTime()

    if session.events[key] then
        local entry = session.events[key]
        entry.count = entry.count + 1
        entry.lastSeen = now
        if table.getn(entry.samples) < MAX_SAMPLES then
            table.insert(entry.samples, message)
        end
    else
        session.events[key] = {
            event = eventType,
            pattern = normalized,
            firstSeen = now,
            lastSeen = now,
            count = 1,
            samples = { message },
        }
    end
end

-- ---------------------------------------------------------------------------
-- Event frame
-- ---------------------------------------------------------------------------

local function RegisterEvents()
    if not frame then
        return
    end
    for i = 1, table.getn(TRACKED_EVENTS) do
        frame:RegisterEvent(TRACKED_EVENTS[i])
    end
end

local function UnregisterEvents()
    if not frame then
        return
    end
    for i = 1, table.getn(TRACKED_EVENTS) do
        frame:UnregisterEvent(TRACKED_EVENTS[i])
    end
end

local function OnEvent()
    -- In vanilla WoW, event/arg1 are globals set by the event system
    local eventType = event
    local message = arg1 or ""

    -- Periodic roster refresh during recording
    if eventType == "CHAT_MSG_COMBAT_HOSTILE_DEATH" or rosterTimer < GetTime() - ROSTER_REFRESH_INTERVAL then
        RefreshRaidRoster()
        rosterTimer = GetTime()
    end

    RecordEvent(eventType, message)
end

-- ---------------------------------------------------------------------------
-- Slash commands
-- ---------------------------------------------------------------------------

local function ShowStatus()
    if db.activeSession then
        local session = GetActiveSession()
        local unique = CountEvents(session)
        local total = TotalEventOccurrences(session)
        Lib1701.Success(PREFIX, "Recording: |cFFFFFFFF" .. db.activeSession)
        Lib1701.Message(PREFIX, "Unique events: |cFFFFFFFF" .. unique .. "|r  Total occurrences: |cFFFFFFFF" .. total)
    else
        Lib1701.Warn(PREFIX, "Not recording. Use /dss start [name] to begin.")
    end
end

local function StartRecording(name)
    if db.activeSession then
        Lib1701.Error(PREFIX, "Already recording session: " .. db.activeSession .. ". Use /dss stop first.")
        return
    end

    local sessionName = name and name ~= "" and name or GetDefaultSessionName()

    if not db.sessions[sessionName] then
        db.sessions[sessionName] = {
            startTime = GetTime(),
            events = {},
        }
    end

    db.activeSession = sessionName

    RefreshRaidRoster()
    rosterTimer = GetTime()
    RegisterEvents()

    local rosterCount = 0
    for _ in pairs(raidRoster) do
        rosterCount = rosterCount + 1
    end

    Lib1701.Success(PREFIX, "Started recording: |cFFFFFFFF" .. sessionName)
    Lib1701.Message(PREFIX, "Raid roster cached: |cFFFFFFFF" .. rosterCount .. "|r members.")
    Lib1701.Message(PREFIX, "Tracking |cFFFFFFFF" .. table.getn(TRACKED_EVENTS) .. "|r event types.")
end

local function StopRecording()
    if not db.activeSession then
        Lib1701.Warn(PREFIX, "Not currently recording.")
        return
    end

    local session = GetActiveSession()
    local unique = CountEvents(session)
    local total = TotalEventOccurrences(session)

    UnregisterEvents()

    Lib1701.Success(PREFIX, "Stopped recording: |cFFFFFFFF" .. db.activeSession)
    Lib1701.Message(PREFIX, "Captured |cFFFFFFFF" .. unique .. "|r unique events (" .. total .. " total occurrences).")
    db.activeSession = nil
end

local function ShowReport()
    local session = GetActiveSession()
    if not session then
        -- Try to show the most recent session
        local latestName = nil
        local latestTime = 0
        for name, s in pairs(db.sessions) do
            if s.startTime and s.startTime > latestTime then
                latestTime = s.startTime
                latestName = name
            end
        end
        if latestName then
            session = db.sessions[latestName]
            Lib1701.Message(PREFIX, "Showing last session: |cFFFFFFFF" .. latestName)
        else
            Lib1701.Warn(PREFIX, "No sessions found.")
            return
        end
    end

    if CountEvents(session) == 0 then
        Lib1701.Warn(PREFIX, "No events recorded yet.")
        return
    end

    -- Group events by creature
    local creatures = {}
    for key, entry in pairs(session.events) do
        local sample = entry.samples[1] or entry.pattern
        local creature = ExtractCreatureName(sample)
        if not creatures[creature] then
            creatures[creature] = {}
        end
        table.insert(creatures[creature], entry)
    end

    -- Print report
    for creature, entries in pairs(creatures) do
        Lib1701.Message(PREFIX, "")
        Lib1701.Message(PREFIX, "|cFFFF8800=== " .. creature .. " ===|r")
        for _, entry in ipairs(entries) do
            local sample = entry.samples[1] or entry.pattern
            Lib1701.Message(PREFIX, "  |cFF888888" .. entry.event .. "|r (" .. entry.count .. "x)")
            Lib1701.Message(PREFIX, "    \"" .. sample .. "\"")
        end
    end
end

local function ShowExport()
    local session = GetActiveSession()
    if not session then
        local latestName = nil
        local latestTime = 0
        for name, s in pairs(db.sessions) do
            if s.startTime and s.startTime > latestTime then
                latestTime = s.startTime
                latestName = name
            end
        end
        if latestName then
            session = db.sessions[latestName]
            Lib1701.Message(PREFIX, "Exporting last session: |cFFFFFFFF" .. latestName)
        else
            Lib1701.Warn(PREFIX, "No sessions found.")
            return
        end
    end

    if CountEvents(session) == 0 then
        Lib1701.Warn(PREFIX, "No events recorded yet.")
        return
    end

    -- Group events by creature
    local creatures = {}
    for key, entry in pairs(session.events) do
        local sample = entry.samples[1] or entry.pattern
        local creature = ExtractCreatureName(sample)
        if not creatures[creature] then
            creatures[creature] = {}
        end
        table.insert(creatures[creature], entry)
    end

    -- Print export
    for creature, entries in pairs(creatures) do
        Lib1701.Message(PREFIX, "")
        Lib1701.Message(PREFIX, "|cFFFF8800=== " .. creature .. " ===|r")
        for _, entry in ipairs(entries) do
            local sample = entry.samples[1] or entry.pattern
            local varName = MakeVariableName(sample)
            Lib1701.Message(PREFIX, "-- " .. entry.event .. " (" .. entry.count .. "x)")
            Lib1701.Message(PREFIX, "-- \"" .. sample .. "\"")
            Lib1701.Message(PREFIX, varName .. " = \"" .. sample .. "\",")
            Lib1701.Message(PREFIX, "")
        end
    end
end

local function ShowSessions()
    local count = 0
    for name, session in pairs(db.sessions) do
        count = count + 1
        local unique = CountEvents(session)
        local total = TotalEventOccurrences(session)
        local active = (db.activeSession == name) and " |cFF00FF00[RECORDING]|r" or ""
        Lib1701.Message(PREFIX, "  |cFFFFFFFF" .. name .. "|r - " .. unique .. " unique events (" .. total .. " total)" .. active)
    end
    if count == 0 then
        Lib1701.Warn(PREFIX, "No saved sessions.")
    else
        Lib1701.Message(PREFIX, count .. " session(s) total.")
    end
end

local function ClearSession(clearAll)
    if clearAll then
        if db.activeSession then
            UnregisterEvents()
            db.activeSession = nil
        end
        db.sessions = {}
        Lib1701.Success(PREFIX, "All sessions cleared.")
    else
        if db.activeSession then
            local name = db.activeSession
            db.sessions[name] = {
                startTime = GetTime(),
                events = {},
            }
            Lib1701.Success(PREFIX, "Current session cleared: " .. name)
        else
            Lib1701.Warn(PREFIX, "No active session to clear. Use /dss clear all to clear everything.")
        end
    end
end

local function ShowHelp()
    Lib1701.Message(PREFIX, "DeepSpaceScanner - Combat Log Recorder")
    Lib1701.Message(PREFIX, "  |cFFFFFFFF/dss|r - Show recording status")
    Lib1701.Message(PREFIX, "  |cFFFFFFFF/dss start [name]|r - Start recording (name defaults to date + zone)")
    Lib1701.Message(PREFIX, "  |cFFFFFFFF/dss stop|r - Stop recording")
    Lib1701.Message(PREFIX, "  |cFFFFFFFF/dss report|r - Print session summary grouped by creature")
    Lib1701.Message(PREFIX, "  |cFFFFFFFF/dss export|r - Print BigWigs trigger format output")
    Lib1701.Message(PREFIX, "  |cFFFFFFFF/dss sessions|r - List all saved sessions")
    Lib1701.Message(PREFIX, "  |cFFFFFFFF/dss clear|r - Clear current session events")
    Lib1701.Message(PREFIX, "  |cFFFFFFFF/dss clear all|r - Clear all sessions")
end

local function HandleSlashCommand(command, rest)
    if command == "" then
        ShowStatus()
    elseif command == "start" then
        StartRecording(rest)
    elseif command == "stop" then
        StopRecording()
    elseif command == "report" then
        ShowReport()
    elseif command == "export" then
        ShowExport()
    elseif command == "sessions" then
        ShowSessions()
    elseif command == "clear" then
        local sub = Lib1701.Trim(rest)
        ClearSession(string.lower(sub) == "all")
    elseif command == "help" then
        ShowHelp()
    else
        Lib1701.Error(PREFIX, "Unknown command: " .. command)
        ShowHelp()
    end
end

-- ---------------------------------------------------------------------------
-- Initialization
-- ---------------------------------------------------------------------------

frame = CreateFrame("Frame")
frame:RegisterEvent("VARIABLES_LOADED")
frame:SetScript("OnEvent", function()
    if event == "VARIABLES_LOADED" then
        db = Lib1701.MigrateSavedVariables(DB_NAME, {}, {
            sessions = {},
            activeSession = nil,
        })

        -- If we were recording when the client exited, stop gracefully
        if db.activeSession then
            Lib1701.Warn(PREFIX, "Previous session was interrupted: |cFFFFFFFF" .. db.activeSession)
            db.activeSession = nil
        end

        Lib1701.RegisterSlash({
            id = "DeepSpaceScanner",
            aliases = { "/dss", "/deepscan" },
            handler = HandleSlashCommand,
        })

        Lib1701.Loaded(PREFIX, "/dss")
        return
    end

    -- All other events are combat log events during recording
    OnEvent()
end)
