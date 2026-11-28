-- Respawn: tells the mod which chests the local player opened, so a respawn can bring them back.
local ew_rs_item_pickup = item_pickup
if ew_rs_item_pickup ~= nil then
    function item_pickup(entity_item, entity_who_picked, name)
        CrossCall("ew_rs_chest", entity_item, entity_who_picked)
        ew_rs_item_pickup(entity_item, entity_who_picked, name)
    end
end
