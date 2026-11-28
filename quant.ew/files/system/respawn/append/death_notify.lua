-- Respawn: tells the mod who killed an enemy, so a respawn of that player can bring it back.
local ew_rs_death = death
function death(damage_type_bit_field, damage_message, entity_thats_responsible, drop_items)
    local ent = GetUpdatedEntityID()
    local x, y = EntityGetTransform(ent)
    CrossCall("ew_rs_death", ent, x, y, EntityGetFilename(ent), entity_thats_responsible)
    ew_rs_death(damage_type_bit_field, damage_message, entity_thats_responsible, drop_items)
end
