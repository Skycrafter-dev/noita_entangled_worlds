-- Respawn system.
--
-- When the local player leaves a Holy Mountain, their whole player entity (health, max health, wands, spells,
-- items, flask contents, perks, gold) is serialized and stored together with the position it was taken at.
-- When they die, the dying entity (and everything it carried) is discarded and the snapshot is deserialized
-- at the stored position. Only the player is rolled back, the world is left as is.
--
-- What the player did to the world since the snapshot (pickups, chests, gold, kills) is undone too, see
-- world_rollback.lua.
--
-- Local health: only the player who died is restored (see local_health.lua).
-- Shared health: when the shared pool hits 0 everyone is restored to their own snapshot and the pool is set
-- back to its value at the last Holy Mountain exit (see damage.lua).

local base64 = dofile_once("mods/quant.ew/files/resource/base64.lua")
local polymorph = dofile_once("mods/quant.ew/files/system/polymorph/polymorph.lua")
local world_rollback = dofile_once("mods/quant.ew/files/system/respawn/world_rollback.lua")

ModLuaFileAppend("data/scripts/items/gold_pickup.lua", "mods/quant.ew/files/system/respawn/append/gold_pickup.lua")
for _, chest_script in ipairs({
    "data/scripts/items/utility_box.lua",
    "data/scripts/items/chest_random.lua",
    "data/scripts/buildings/chest_steel.lua",
    "data/scripts/items/chest_random_super.lua",
    "data/biome_impl/static_tile/chest_darkness.lua",
}) do
    ModLuaFileAppend(chest_script, "mods/quant.ew/files/system/respawn/append/chest_pickup.lua")
end
ModLuaFileAppend(
    "mods/quant.ew/files/system/entity_sync_helper/death_notify.lua",
    "mods/quant.ew/files/system/respawn/append/death_notify.lua"
)

dofile_once("data/scripts/status_effects/status_list.lua")
local status_effects = status_effects

local rpc = net.new_rpc_namespace()

local module = {}

local KEY_DATA = "ew_respawn_snapshot"
local KEY_X = "ew_respawn_x"
local KEY_Y = "ew_respawn_y"
local KEY_POOL_HP = "ew_respawn_pool_hp"
local KEY_POOL_MAX_HP = "ew_respawn_pool_max_hp"

-- Frames to wait after spawning before taking the initial snapshot, so the starting loadout is in place.
local INITIAL_SNAPSHOT_DELAY = 60

local spawn_frame = nil
local was_in_hm = false
local hm_row = nil
local pending_exit = false

function module.active()
    return ctx.proxy_opt.respawn and not ctx.run_ended and not GameHasFlagRun("ending_game_completed")
end

function module.has_snapshot()
    return GlobalsGetValue(KEY_DATA, "") ~= ""
end

local function is_plain_player(ent)
    return ent ~= nil
        and EntityGetIsAlive(ent)
        and EntityGetName(ent) == "DEBUG_NAME:player"
        and not EntityHasTag(ent, "ew_notplayer")
end

local function take_snapshot(announce)
    local ent = ctx.my_player.entity
    if not is_plain_player(ent) then
        return false
    end
    local hp, _, has_hp = util.get_ent_health(ent)
    if has_hp and hp <= 0 then
        return false
    end
    local x, y = EntityGetTransform(ent)
    -- Marks the inventory with a fresh life token before it goes into the snapshot.
    world_rollback.on_snapshot(ent)
    GlobalsSetValue(KEY_DATA, tostring(base64.encode(util.serialize_entity(ent))))
    GlobalsSetValue(KEY_X, tostring(x))
    GlobalsSetValue(KEY_Y, tostring(y))
    rpc.snapshot_taken()
    if announce then
        GamePrint("Respawn point saved")
    end
    return true
end

local function in_holy_mountain(x, y)
    -- Same check vanilla uses (e.g. the homunculus perk) to tell whether the player is in a Holy Mountain.
    return string.find(BiomeMapGetName(x, y), "holymountain") ~= nil
end

function module.on_local_player_spawn()
    spawn_frame = GameGetFrameNum()
end

function module.on_world_update()
    if not module.active() then
        return
    end
    -- While polymorphed (or otherwise not a normal player) nothing is tracked, so leaving a Holy Mountain
    -- as a sheep takes the snapshot as soon as the player is back to normal.
    local ent = ctx.my_player.entity
    if not is_plain_player(ent) then
        return
    end
    world_rollback.update(ent)
    if GameGetFrameNum() % 5 ~= 0 then
        return
    end

    if not module.has_snapshot() then
        spawn_frame = spawn_frame or GameGetFrameNum()
        if GameGetFrameNum() - spawn_frame >= INITIAL_SNAPSHOT_DELAY then
            take_snapshot(false)
        end
    end

    local x, y = EntityGetTransform(ent)
    local row = math.floor(y / 512)
    local inside = in_holy_mountain(x, y)
    if inside then
        hm_row = row
        pending_exit = false
    elseif was_in_hm and hm_row ~= nil and row >= hm_row then
        -- Left through the exit (sideways or down). Going back up the entrance shaft does not count.
        pending_exit = true
    end
    was_in_hm = inside

    if pending_exit and take_snapshot(true) then
        pending_exit = false
    end
end

-- Remove short lived effects, stains, fire, etc. Permanent effects (perks) are kept.
local function clear_temporary_state(ent)
    for _, child in ipairs(EntityGetAllChildren(ent) or {}) do
        if not EntityHasTag(child, "perk_entity") then
            local com = EntityGetFirstComponentIncludingDisabled(child, "GameEffectComponent")
            local comt = EntityGetFirstComponentIncludingDisabled(child, "LifetimeComponent")
            if
                (
                    com ~= nil
                    and ComponentGetValue2(com, "frames") ~= -1
                    and ComponentGetValue2(com, "frames") < 60 * 60 * 60
                )
                or (comt ~= nil and ComponentGetValue2(comt, "lifetime") ~= -1 and ComponentGetValue2(comt, "lifetime") < 60 * 60 * 60)
                or EntityHasTag(child, "projectile")
            then
                EntityKill(child)
            end
        end
    end
    if EntityGetFirstComponent(ent, "StatusEffectDataComponent") ~= nil then
        for _, effect in pairs(status_effects) do
            EntityRemoveStainStatusEffect(ent, effect.id)
            EntityRemoveIngestionStatusEffect(ent, effect.id)
        end
    end
    local damage_model = EntityGetFirstComponentIncludingDisabled(ent, "DamageModelComponent")
    if damage_model ~= nil then
        ComponentSetValue2(damage_model, "mFireProbability", 0)
        ComponentSetValue2(damage_model, "mFireFramesLeft", 0)
        ComponentSetValue2(damage_model, "air_in_lungs", ComponentGetValue2(damage_model, "air_in_lungs_max"))
    end
end

local function get_wallet(ent)
    return EntityGetFirstComponentIncludingDisabled(ent, "WalletComponent")
end

-- Replaces the local player entity with the last snapshot. Returns false if there is no snapshot.
function module.restore_local_player()
    local data = GlobalsGetValue(KEY_DATA, "")
    if data == "" then
        return false
    end
    local sx = tonumber(GlobalsGetValue(KEY_X, "0")) or 0
    local sy = tonumber(GlobalsGetValue(KEY_Y, "0")) or 0

    local old = ctx.my_player.entity
    local death_x, death_y
    local money
    local had_sampo = false
    if old ~= nil and EntityGetIsAlive(old) then
        death_x, death_y = EntityGetTransform(old)
        local wallet = get_wallet(old)
        if wallet ~= nil then
            money = ComponentGetValue2(wallet, "money")
        end
        for _, item in ipairs(GameGetAllInventoryItems(old) or {}) do
            if EntityHasTag(item, "this_is_sampo") then
                had_sampo = true
            end
        end
        -- Kill game effects first, so that a polymorph effect can't bring back the old player when it goes away.
        for _, child in ipairs(EntityGetAllChildren(old) or {}) do
            if EntityGetFirstComponentIncludingDisabled(child, "GameEffectComponent") ~= nil then
                EntityKill(child)
            end
        end
    end

    local new = util.deserialize_entity(base64.decode(data), sx, sy)
    np.SetPlayerEntity(new)
    if old ~= nil and EntityGetIsAlive(old) then
        EntityKill(old)
    end
    ctx.my_player.entity = new
    polymorph.switch_entity(new)

    clear_temporary_state(new)

    -- With shared gold the wallet belongs to the team, so it is not rolled back.
    if ctx.proxy_opt.share_gold and money ~= nil then
        local wallet = get_wallet(new)
        if wallet ~= nil then
            ComponentSetValue2(wallet, "money", money)
        end
    end

    -- The sampo is needed to finish the run, so it is dropped where the player died instead of being lost.
    if had_sampo and death_x ~= nil then
        EntityLoad("data/entities/animals/boss_centipede/sampo.xml", death_x, death_y)
        async(function()
            wait(1)
            for _, item in ipairs(GameGetAllInventoryItems(ctx.my_player.entity) or {}) do
                if EntityHasTag(item, "this_is_sampo") then
                    EntityKill(item)
                end
            end
        end)
    end

    LoadGameEffectEntityTo(new, "mods/quant.ew/files/system/local_health/notplayer/safe_effect2.xml")
    GameSetCameraPos(sx, sy)
    rpc.respawn_effect(sx, sy)
    world_rollback.on_restore(new)
    return true
end

-- Shared health: the pool value to go back to. Recorded by the host every time a player leaves a Holy
-- Mountain, so it ends up being the pool when the last player left.
function module.pool_snapshot(default_max_hp)
    local max_hp = tonumber(GlobalsGetValue(KEY_POOL_MAX_HP, "")) or default_max_hp
    local hp = tonumber(GlobalsGetValue(KEY_POOL_HP, "")) or max_hp
    if hp <= 0 then
        hp = max_hp
    end
    return hp, max_hp
end

-- Shared health: a player joining adds to the pool. Add it to the saved value too, so a rewind doesn't undo it.
function module.pool_snapshot_add(hp)
    local saved = tonumber(GlobalsGetValue(KEY_POOL_HP, ""))
    local saved_max = tonumber(GlobalsGetValue(KEY_POOL_MAX_HP, ""))
    if saved ~= nil and saved_max ~= nil then
        GlobalsSetValue(KEY_POOL_HP, tostring(saved + hp))
        GlobalsSetValue(KEY_POOL_MAX_HP, tostring(saved_max + hp))
    end
end

rpc.opts_everywhere()
rpc.opts_reliable()
function rpc.snapshot_taken()
    world_rollback.on_peer_snapshot(ctx.rpc_peer_id)
    if ctx.is_host and ctx.proxy_opt.game_mode == "shared_health" and ctx.cap.health ~= nil then
        GlobalsSetValue(KEY_POOL_HP, tostring(ctx.cap.health.health()))
        GlobalsSetValue(KEY_POOL_MAX_HP, tostring(ctx.cap.health.max_health()))
    end
end

rpc.opts_everywhere()
function rpc.respawn_effect(x, y)
    EntityLoad("mods/quant.ew/files/system/local_health/entities/magical_symbol_player.xml", x, y)
    if ctx.proxy_opt.game_mode ~= "shared_health" then
        GamePrint(ctx.rpc_player_data.name .. " respawned at the last Holy Mountain")
    end
end

return module
