-- Optional single-player adapter for Tali's New Music. Only handles SQMusic
-- carriers. Uses the original True Music sounds and New Music's own transport.
require "SQMusic/Core"
require "SQMusic/NewMusicDurations"
local M, C = SQMusic, SQMusic.Catalog
if M.newMusicAdapter or isClient() or isServer() then return end

local adapter = { build = "2026.08.23.1" }
M.newMusicAdapter = adapter
local cache, cachedCount = {}, 0
local carrier

-- Only the ordered IDs go into the playback key. The real item type is kept
-- in mediaEjectFullType. No item data or source names enter the track cache.
local function parts(key)
    if type(key) ~= "string" or string.sub(key, 1, 8) ~= "SQMusic." then return nil end
    local sep = string.find(key, "~", 1, true)
    local full = sep and string.sub(key, 1, sep - 1) or key
    return C.albumsByType[full], full, sep
end

local function idsFromKey(key, sep)
    local ids = {}
    while sep do
        local start = sep + 1
        sep = string.find(key, "~", start, true)
        local id = string.sub(key, start, sep and sep - 1 or -1)
        if id == "" or not C.tracks[id] then return nil end
        ids[#ids + 1] = id
    end
    return ids
end

local function resolve(key, info, sep)
    if cache[key] then return cache[key] end
    local ids, curated
    if sep then
        ids = idsFromKey(key, sep)
    elseif not info.custom and C.artists[info.artist] then
        ids = C.artists[info.artist].tracks
        curated = true
    end
    if not ids then return nil end
    local rows = {}
    for _, id in ipairs(ids) do
        if M.available(id, info.kind) then
            local entry = C.byItem[C.tracks[id][info.kind]]
            local sound = entry.sound
            if not sound or sound == "" then return nil end
            rows[#rows + 1] = {sound = sound, label = M.trackTitle(id),
                trackNumber = #rows + 1, durationMs = M.NewMusicDurations[sound]}
        elseif not curated then
            -- Never shorten or silently substitute a saved playlist.
            return nil
        end
    end
    if #rows == 0 then return nil end
    if cachedCount >= 96 then cache, cachedCount = {}, 0 end
    cachedCount = cachedCount + 1
    local album = {carrier = carrier[info.kind], tracks = rows}
    cache[key] = album
    return album
end

local function playbackKey(full, s)
    local info = C.albumsByType[full]
    if not info or not M.valid(s) or info.kind ~= s.kind then return nil end
    if info.custom then
        if s.origin ~= "collected" or type(s.sources) ~= "table" or #s.sources ~= #s.tracks then return nil end
    elseif s.artist ~= info.artist or s.origin ~= "premade" then return nil end
    for i, id in ipairs(s.tracks) do
        if type(id) ~= "string" or string.find(id, "~", 1, true) or not M.available(id, s.kind) then return nil end
        if info.custom then
            local src = s.sources[i]
            local row = type(src) == "table" and C.byItem[src.fullType]
            if not row or row.id ~= id or row.kind ~= s.kind then return nil end
        end
    end
    local key = full .. "~" .. table.concat(s.tracks, "~")
    if #key > 16000 then return nil end
    if resolve(key, info, #full + 1) then return key end
end

local function snapshot(item, full)
    if not item or item:getFullType() ~= full then return nil end
    local s = M.state(item)
    local key = playbackKey(full, s)
    if not key then return nil end
    return { full = full, key = key, album = M.copy(s), condition = item:getCondition(),
        name = item:isCustomName() and item:getName() or nil, favorite = item:isFavorite() }
end

local function restore(item, record)
    if not item or item:getFullType() ~= record.full or not M.setState(item, record.album) then return false end
    if record.condition then item:setCondition(record.condition) end
    if record.name then item:setName(record.name); item:setCustomName(true) end
    if record.favorite and item.setFavorite then item:setFavorite(true) end
    return true
end

local function installCatalog()
    local oldCarrier = NMMediaContract.resolveMediaCarrier
    -- New Music normalizes legacy GlobalMusic values in place. True Music
    -- compares the legacy strings literally. Return the NM token without writing.
    function NMMediaContract.resolveMediaCarrier(key)
        if type(key) == "string" then
            local info = parts(key)
            if not info then
                if not string.find(key, ".", 1, true) then
                    info = C.albumsByType["SQMusic." .. key] or C.byItem["Tsarcraft." .. key]
                else
                    info = C.byItem[key]
                end
            end
            if info then return carrier[info.kind] end
        end
        return oldCarrier(key)
    end
    local oldTracks = NMMusic.resolveTracks
    function NMMusic.resolveTracks(key)
        local info, _, sep = parts(key)
        if info then return resolve(key, info, sep) end
        return oldTracks(key)
    end
end

-- NMDeviceState backs inventory items, placed devices and vehicle parts.
-- Export/import also handles New Music's own transaction rollback.
local function installState()
    local export, importState = NMDeviceState.export, NMDeviceState.import
    function NMDeviceState.export(state)
        local out = export(state)
        if out and state.sqMusicMedia then out.sqMusicMedia = state.sqMusicMedia end
        return out
    end
    function NMDeviceState.import(state, data)
        importState(state, data)
        if state and data then state.sqMusicMedia = data.sqMusicMedia end
    end

    local apply = NMDeviceTransitions.apply
    function NMDeviceTransitions.apply(profile, state, action, payload)
        local inserting = action == "insert_media"
        local full = inserting and payload and payload.mediaFullType
        if action == "eject_media" and state then full = state.mediaEjectFullType or state.mediaFullType end
        if action == "eject_media" and state and state.sqMusicMedia and not C.albumsByType[full] then
            return false, "sqm_missing_carrier", nil
        end
        if not state or not C.albumsByType[full] then return apply(profile, state, action, payload) end
        if inserting then
            if not payload.mediaItemId or (payload.mediaEjectFullType and payload.mediaEjectFullType ~= full)
                or state.sqMusicMedia then return false, "missing_media", nil end
        elseif state.sqMusicMedia then
            local rec = state.sqMusicMedia
            if rec.full ~= full or rec.key ~= state.mediaFullType or not M.valid(rec.album) then
                return false, "sqm_inconsistent_album", nil
            end
        elseif state.mediaFullType ~= full then
            -- A bridge key must never become a replacement item without its record.
            return false, "sqm_missing_album_data", nil
        else
            -- Unmodified pre-bridge devices retain native ejection. A playlist
            -- already discarded by old code cannot be recovered from its type.
            return apply(profile, state, action, payload)
        end
        local before = NMDeviceState.export(state)
        local changed, reason, ops = apply(profile, state, action, payload)
        if changed and ops then
            -- This reference lives only between the SP transition and inventory
            -- commit. The device never references an inventory or a Lua function.
            ops.sqMusicMove = {device = state, before = before, full = full, inserting = inserting}
        end
        return changed, reason, ops
    end
end

local function installMoves()
    local inventoryOps = NMIntentInventoryOps
    local commit = inventoryOps.applyTransitionOps
    function inventoryOps.applyTransitionOps(player, inv, ops, hooks)
        local move = ops and ops.sqMusicMove
        if not move then return commit(player, inv, ops, hooks) end
        ops.sqMusicMove = nil
        local device, before = move.device, move.before
        local function abort(reason)
            NMDeviceState.import(device, before)
            return false, reason
        end
        local wrapped = {}
        for k, v in pairs(hooks or {}) do wrapped[k] = v end
        local record = before.sqMusicMedia
        if move.inserting then
            local source = NMInventoryHelpers.findItemById(inv, ops.consumeMediaItemId)
            if not source or device.mediaEjectFullType ~= move.full then return abort("sqm_source_changed") end
            record = snapshot(source, move.full)
            if not record then return abort("sqm_invalid_playlist") end
            local remove = wrapped.removeItemById or inventoryOps.removeItemById
            function wrapped.removeItemById(container, id)
                if NMInventoryHelpers.findItemById(container, id) ~= source then return false, "sqm_source_moved" end
                local parent = source:getContainer()
                local ran, ok, err, actual, consumed = pcall(remove, container, id)
                if parent and parent:contains(source) then return false, "sqm_source_not_removed" end
                if not ran or not ok then
                    if parent and not source:getContainer() then parent:AddItem(source) end
                    return false, "sqm_source_remove_failed"
                end
                return ok, err, actual, consumed
            end
        else
            if ops.produceMediaFullType ~= move.full or not record then return abort("sqm_wrong_output") end
            local add = wrapped.addItemByFullType or inventoryOps.addItemByFullType
            function wrapped.addItemByFullType(container, full)
                local ran, item, err, actual = pcall(add, container, full)
                if not ran then return nil, "sqm_add_failed" end
                if not item then return nil, err end
                local ok, restored = pcall(restore, item, record)
                if not ok or not restored then
                    local parent = item:getContainer()
                    if parent then parent:DoRemoveItem(item) end
                    return nil, "sqm_restore_failed"
                end
                return item, err, actual
            end
        end
        local applied, err = commit(player, inv, ops, wrapped)
        if err or not applied then return abort(err or "sqm_transfer_failed") end
        if move.inserting then
            device.sqMusicMedia = record
            device.mediaFullType = record.key
            device.trackIndex = record.album.index
        else
            device.sqMusicMedia = nil
        end
        return applied, err
    end
end

-- Disassembly produces only a new item by type and bypasses the eject action.
-- Require normal ejection first for this one case; leave other devices alone.
local function installDisassembly()
    local d = NMDeviceDisassembly
    if adapter.protecting then return end
    adapter.protecting = true
    local can, plan = d.canDisassembleItem, d.buildPlan
    local function protected(state)
        return state and (state.sqMusicMedia or parts(state.mediaFullType))
    end
    function d.canDisassembleItem(item, profile)
        if protected(NMDeviceState.peek(item)) then return false end
        return can(item, profile)
    end
    function d.buildPlan(player, item, profile, state)
        if protected(state or NMDeviceState.peek(item)) then return nil, "eject_media" end
        return plan(player, item, profile, state)
    end
end

local function install()
    if adapter.active or isClient() or isServer() or not NMMediaHelpers then return end
    if not adapter.guarded and NMMediaHelpers.isInsertableMediaItem then
        local check = NMMediaHelpers.isInsertableMediaItem
        function NMMediaHelpers.isInsertableMediaItem(item)
            local info = item and item.getFullType and C.albumsByType[item:getFullType()]
            if info and (not adapter.active or not M.state(item)) then return false end
            return check(item)
        end
        adapter.guarded = true
    end
    -- Guard records left in devices across a New Music update, even if the
    -- current build cannot be verified. Never recreate one as a blank tape.
    if not adapter.ejectGuard and NMDeviceTransitions and NMDeviceTransitions.apply then
        local apply = NMDeviceTransitions.apply
        adapter.ejectGuard = true
        function NMDeviceTransitions.apply(profile, state, action, payload)
            if not adapter.active and action == "eject_media" and state and state.sqMusicMedia then
                return false, "sqm_unverified_version", nil
            end
            return apply(profile, state, action, payload)
        end
    end
    if NMDeviceState and NMDeviceState.peek and NMDeviceDisassembly and
        NMDeviceDisassembly.canDisassembleItem and NMDeviceDisassembly.buildPlan then installDisassembly() end
    if not (adapter.guarded and NMRuntimeConfig and NMRuntimeConfig.getBuildContentToken
        and NMRuntimeConfig.getBuildContentToken() == adapter.build
        and NMCore and NMCore.StateVersion == 4 and M.schema == 1
        and NMMediaContract and NMMediaContract.getCarrierKeys and NMMediaContract.resolveMediaCarrier
        and NMMusic and NMMusic.resolveTracks and M.NewMusicDurations
        and NMDeviceState and NMDeviceState.peek and NMDeviceState.export and NMDeviceState.import
        and NMDeviceTransitions and NMDeviceTransitions.apply
        and NMIntentInventoryOps and NMIntentInventoryOps.applyTransitionOps
        and NMIntentInventoryOps.removeItemById and NMIntentInventoryOps.addItemByFullType
        and NMInventoryHelpers and NMInventoryHelpers.findItemById
        and NMDeviceDisassembly and NMDeviceDisassembly.canDisassembleItem and NMDeviceDisassembly.buildPlan) then
        if not adapter.warned then
            print("[SQMusic] New Music build or interface not verified. Album insertion paused.")
            adapter.warned = true
        end
        return
    end
    carrier = NMMediaContract.getCarrierKeys()
    if not carrier or not carrier.cassette or not carrier.vinyl then return end
    installCatalog()
    installState()
    installMoves()
    adapter.active = true
    print("[SQMusic] New Music SP bridge installed " .. adapter.build)
end

Events.OnGameBoot.Add(install)
Events.OnGameStart.Add(install)
Events.OnCreatePlayer.Add(install)
install()
