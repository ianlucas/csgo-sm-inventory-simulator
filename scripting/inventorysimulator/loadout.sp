/*---------------------------------------------------------------------------------------------
 *  Copyright (c) Ian Lucas. All rights reserved.
 *  Licensed under the MIT License. See License.txt in the project root for license information.
 *--------------------------------------------------------------------------------------------*/

// CS:GO has one weapon per loadout slot, so weapons that share a slot (M4A4
// and M4A1-S, Desert Eagle and R8 Revolver, ...) can't all be in the game's
// loadout at once. The game gives the player's current choice for the slot,
// which starts as the first one in their equipped loadout. The last one bought
// becomes the choice, so rebuy, autobuy and the buy menu keep giving it.
//
// The buy menu checks the client's own CS:GO loadout, and sends nothing when
// the player already carries the weapon it shows or can't afford it. So the
// other weapons of a slot are reached with sm_alt, by pressing use while
// holding reload, or by name ("buy m4a1"). When the menu does let the player
// buy the slot again, that gives the next weapon too.
//
// Switching to a weapon of the same slot refunds the one it replaces if the
// player bought it this round, so a switch costs only the new weapon.

#define INVSIM_LOADOUT_MAX_PURCHASES 8

int g_LoadoutBuyTeam[MAXPLAYERS + 1];
int g_LoadoutBuySlot[MAXPLAYERS + 1];
int g_LoadoutBuyDef[MAXPLAYERS + 1];
bool g_LoadoutBuyRedirecting;
bool g_LoadoutBuyBought;

int g_LoadoutChoice[MAXPLAYERS + 1][2][view_as<int>(Loadout_LastWeapon) + 1];

// Weapons bought this round, with what they cost.
int g_LoadoutPurchaseRef[MAXPLAYERS + 1][INVSIM_LOADOUT_MAX_PURCHASES];
int g_LoadoutPurchasePrice[MAXPLAYERS + 1][INVSIM_LOADOUT_MAX_PURCHASES];

// Money before the buy command of this tick, to price what it bought.
int g_LoadoutAccount[MAXPLAYERS + 1];
int g_LoadoutAccountTick[MAXPLAYERS + 1];

bool g_LoadoutHintShown[MAXPLAYERS + 1];

void Loadout_Initialize()
{
    AddCommandListener(Loadout_OnBuyCommand, "buy");
    AddCommandListener(Loadout_OnOtherBuyCommand, "autobuy");
    AddCommandListener(Loadout_OnOtherBuyCommand, "rebuy");
    AddCommandListener(Loadout_OnOtherBuyCommand, "buyrandom");
    HookEvent("item_purchase", Loadout_OnItemPurchase, EventHookMode_Post);
    HookEvent("round_prestart", Loadout_OnRoundPrestart, EventHookMode_PostNoCopy);
    for (int client = 1; client <= MaxClients; client++)
    {
        Loadout_ResetClient(client);
    }
}

void Loadout_ResetClient(int client)
{
    Loadout_ClearBuy(client);
    Loadout_ClearPurchases(client);
    g_LoadoutAccountTick[client] = -1;
    g_LoadoutHintShown[client] = false;
    for (int team = 0; team < 2; team++)
    {
        for (int slot = 0; slot <= view_as<int>(Loadout_LastWeapon); slot++)
        {
            g_LoadoutChoice[client][team][slot] = 0;
        }
    }
}

void Loadout_ClearPurchases(int client)
{
    for (int index = 0; index < INVSIM_LOADOUT_MAX_PURCHASES; index++)
    {
        g_LoadoutPurchaseRef[client][index] = INVALID_ENT_REFERENCE;
        g_LoadoutPurchasePrice[client][index] = 0;
    }
}

public void Loadout_OnRoundPrestart(Event event, const char[] name, bool dontBroadcast)
{
    for (int client = 1; client <= MaxClients; client++)
    {
        Loadout_ClearPurchases(client);
    }
}

void Loadout_SaveAccount(int client)
{
    if (client >= 1 && client <= MaxClients && IsClientInGame(client))
    {
        g_LoadoutAccount[client] = GetEntProp(client, Prop_Send, "m_iAccount");
        g_LoadoutAccountTick[client] = GetGameTickCount();
    }
}

public Action Loadout_OnOtherBuyCommand(int client, const char[] command, int argc)
{
    Loadout_SaveAccount(client);
    return Plugin_Continue;
}

public void Loadout_OnItemPurchase(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (client == 0 || IsFakeClient(client))
    {
        return;
    }

    char weaponName[64];
    event.GetString("weapon", weaponName, sizeof(weaponName));
    Address definition = NativeItems_GetDefinitionByName(weaponName);
    if (definition == Address_Null)
    {
        return;
    }
    int def = NativeItems_GetDefinitionIndex(definition);

    int price = -1;
    if (g_LoadoutAccountTick[client] == GetGameTickCount())
    {
        int account = GetEntProp(client, Prop_Send, "m_iAccount");
        price = g_LoadoutAccount[client] - account;
        g_LoadoutAccount[client] = account;
    }

    int weapon = Loadout_FindUntrackedWeapon(client, def);
    if (weapon != -1 && price > 0)
    {
        Loadout_TrackPurchase(client, weapon, price);
    }

    if (g_LoadoutBuyRedirecting && g_LoadoutBuyDef[client] == def)
    {
        g_LoadoutBuyBought = true;
    }

    int team = event.GetInt("team");
    int slot = event.GetInt("loadout");
    PlayerInventory inventory;
    if ((team == INVSIM_TEAM_T || team == INVSIM_TEAM_CT)
        && Loadout_IsWeaponSlot(slot)
        && InventorySimulator_GetClientInventory(client, inventory)
        && inventory.HasLoadoutDef(team, slot, def))
    {
        g_LoadoutChoice[client][team - INVSIM_TEAM_T][slot] = def;
        if (!g_LoadoutHintShown[client]
            && price > 0
            && g_CvarLoadoutEnabled.BoolValue
            && Loadout_GetNextDefinition(client, inventory, team, slot, def) != 0)
        {
            g_LoadoutHintShown[client] = true;
            InventorySimulator_PrintSimple(client, "LoadoutSwapHint");
        }
    }
}

int Loadout_FindUntrackedWeapon(int client, int def)
{
    int size = GetEntPropArraySize(client, Prop_Send, "m_hMyWeapons");
    for (int index = 0; index < size; index++)
    {
        int weapon = GetEntPropEnt(client, Prop_Send, "m_hMyWeapons", index);
        if (Loadout_GetWeaponDefinition(weapon) == def
            && Loadout_FindPurchase(client, weapon) == -1)
        {
            return weapon;
        }
    }
    return -1;
}

int Loadout_GetWeaponDefinition(int weapon)
{
    if (weapon <= MaxClients
        || !IsValidEntity(weapon)
        || !HasEntProp(weapon, Prop_Send, "m_iItemDefinitionIndex"))
    {
        return 0;
    }
    return GetEntProp(weapon, Prop_Send, "m_iItemDefinitionIndex");
}

int Loadout_FindPurchase(int client, int weapon)
{
    for (int index = 0; index < INVSIM_LOADOUT_MAX_PURCHASES; index++)
    {
        if (EntRefToEntIndex(g_LoadoutPurchaseRef[client][index]) == weapon)
        {
            return index;
        }
    }
    return -1;
}

void Loadout_TrackPurchase(int client, int weapon, int price)
{
    int free = -1;
    for (int index = 0; index < INVSIM_LOADOUT_MAX_PURCHASES; index++)
    {
        if (EntRefToEntIndex(g_LoadoutPurchaseRef[client][index]) == INVALID_ENT_REFERENCE)
        {
            free = index;
            break;
        }
    }
    if (free == -1)
    {
        return;
    }
    g_LoadoutPurchaseRef[client][free] = EntIndexToEntRef(weapon);
    g_LoadoutPurchasePrice[client][free] = price;
}

// The player's choice for a slot, falling back to the first weapon of their
// loadout for it.
int Loadout_GetChoice(int client, PlayerInventory inventory, int team, int slot)
{
    int choice = g_LoadoutChoice[client][team - INVSIM_TEAM_T][slot];
    if (choice != 0 && inventory.HasLoadoutDef(team, slot, choice))
    {
        return choice;
    }
    return inventory.GetLoadoutDef(team, slot);
}

void Loadout_ClearBuy(int client)
{
    g_LoadoutBuyTeam[client] = 0;
    g_LoadoutBuySlot[client] = view_as<int>(Loadout_Invalid);
    g_LoadoutBuyDef[client] = 0;
}

bool Loadout_IsWeaponSlot(int slot)
{
    return slot >= view_as<int>(Loadout_FirstWheelWeapon)
        && slot <= view_as<int>(Loadout_LastWeapon);
}

// The definition index the game should give for a loadout slot, or 0 to keep
// the game's own.
int Loadout_GetDefinitionForSlot(int client, int team, int slot)
{
    if (!g_CvarLoadoutEnabled.BoolValue || !Loadout_IsWeaponSlot(slot))
    {
        return 0;
    }
    if (g_LoadoutBuyDef[client] != 0
        && g_LoadoutBuySlot[client] == slot
        && g_LoadoutBuyTeam[client] == team)
    {
        return g_LoadoutBuyDef[client];
    }

    if (team != INVSIM_TEAM_T && team != INVSIM_TEAM_CT)
    {
        return 0;
    }

    PlayerInventory inventory;
    if (!InventorySimulator_GetClientInventory(client, inventory))
    {
        return 0;
    }
    return Loadout_GetChoice(client, inventory, team, slot);
}

// The buy menu sends "buy <unused> <loadout slot>"; buy binds and the console
// send "buy <weapon name>".
public Action Loadout_OnBuyCommand(int client, const char[] command, int argc)
{
    Loadout_SaveAccount(client);
    if (g_LoadoutBuyRedirecting
        || !g_CvarLoadoutEnabled.BoolValue
        || client < 1
        || client > MaxClients
        || !IsClientInGame(client)
        || IsFakeClient(client))
    {
        return Plugin_Continue;
    }

    int team = GetClientTeam(client);
    if (team != INVSIM_TEAM_T && team != INVSIM_TEAM_CT)
    {
        return Plugin_Continue;
    }

    PlayerInventory inventory;
    if (!InventorySimulator_GetClientInventory(client, inventory)
        || !inventory.HasLoadout(team))
    {
        return Plugin_Continue;
    }

    char argument[64];
    int slot;
    int def;
    if (argc == 2)
    {
        GetCmdArg(2, argument, sizeof(argument));
        if (!Json_ParseMapKey(argument, slot))
        {
            return Plugin_Continue;
        }
        def = Loadout_SelectNextDefinition(client, inventory, team, slot);
    }
    else if (argc == 1)
    {
        GetCmdArg(1, argument, sizeof(argument));
        def = Loadout_FindWeaponDefinition(argument, slot);
        if (def != 0 && !inventory.HasLoadoutDef(team, slot, def))
        {
            def = 0;
        }
    }

    if (def == 0)
    {
        return Plugin_Continue;
    }

    Loadout_Buy(client, inventory, team, slot, def);
    return Plugin_Handled;
}

// Buying a slot again while owning its current choice would fail as already
// carried. Instead, buy the next weapon of the loadout that shares the slot.
int Loadout_SelectNextDefinition(
    int client,
    PlayerInventory inventory,
    int team,
    int slot
)
{
    if (!Loadout_IsWeaponSlot(slot))
    {
        return 0;
    }

    int choice = Loadout_GetChoice(client, inventory, team, slot);
    if (!Loadout_ClientOwnsDefinition(client, choice))
    {
        // The game buys the choice anyway.
        return 0;
    }
    return Loadout_GetNextDefinition(client, inventory, team, slot, choice);
}

// The loadout weapon after the given one in a slot that the player doesn't
// carry, or 0 if there is none.
int Loadout_GetNextDefinition(
    int client,
    PlayerInventory inventory,
    int team,
    int slot,
    int current
)
{
    int defs[INVSIM_LOADOUT_MAX_DEFS_PER_SLOT];
    int count = inventory.GetLoadoutDefs(team, slot, defs, sizeof(defs));
    int start = 0;
    for (int index = 0; index < count; index++)
    {
        if (defs[index] == current)
        {
            start = index;
            break;
        }
    }
    for (int offset = 1; offset < count; offset++)
    {
        int def = defs[(start + offset) % count];
        if (!Loadout_ClientOwnsDefinition(client, def))
        {
            return def;
        }
    }
    return 0;
}

// Runs outside of the player's movement, as it can remove their active weapon.
void Loadout_RequestSwap(int client)
{
    RequestFrame(Loadout_OnSwapFrame, GetClientUserId(client));
}

public void Loadout_OnSwapFrame(int userId)
{
    int client = GetClientOfUserId(userId);
    if (client != 0 && IsClientInGame(client))
    {
        Loadout_Swap(client);
    }
}

// Exchanges a weapon the player bought this round for the next weapon of the
// loadout that shares its slot, preferring the one in their hands. The game
// still enforces the buy zone, buy time and money.
bool Loadout_Swap(int client)
{
    if (!g_CvarLoadoutEnabled.BoolValue || !IsPlayerAlive(client))
    {
        return false;
    }
    int active = GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon");
    if (active > MaxClients && Loadout_SwapWeapon(client, active))
    {
        return true;
    }
    for (int index = 0; index < INVSIM_LOADOUT_MAX_PURCHASES; index++)
    {
        int weapon = EntRefToEntIndex(g_LoadoutPurchaseRef[client][index]);
        if (weapon != INVALID_ENT_REFERENCE
            && weapon != active
            && Loadout_SwapWeapon(client, weapon))
        {
            return true;
        }
    }
    return false;
}

bool Loadout_SwapWeapon(int client, int weapon)
{
    int team = GetClientTeam(client);
    PlayerInventory inventory;
    if ((team != INVSIM_TEAM_T && team != INVSIM_TEAM_CT)
        || Loadout_FindPurchase(client, weapon) == -1
        || GetEntPropEnt(weapon, Prop_Send, "m_hOwnerEntity") != client
        || !InventorySimulator_GetClientInventory(client, inventory))
    {
        return false;
    }

    int current = Loadout_GetWeaponDefinition(weapon);
    Address definition = NativeItems_GetDefinitionByIndex(current);
    if (current == 0 || definition == Address_Null)
    {
        return false;
    }
    int slot = NativeItems_GetLoadoutSlot(definition);
    if (!Loadout_IsWeaponSlot(slot) || !inventory.HasLoadoutDef(team, slot, current))
    {
        return false;
    }
    int def = Loadout_GetNextDefinition(client, inventory, team, slot, current);
    if (def == 0)
    {
        return false;
    }
    Loadout_Buy(client, inventory, team, slot, def);
    return true;
}

int Loadout_FindWeaponDefinition(const char[] name, int &slot)
{
    char classname[64];
    if (StrContains(name, "weapon_", false) == 0)
    {
        strcopy(classname, sizeof(classname), name);
    }
    else
    {
        Format(classname, sizeof(classname), "weapon_%s", name);
    }

    Address definition = NativeItems_GetDefinitionByName(classname);
    if (definition == Address_Null)
    {
        return 0;
    }

    slot = NativeItems_GetLoadoutSlot(definition);
    if (!Loadout_IsWeaponSlot(slot))
    {
        return 0;
    }
    return NativeItems_GetDefinitionIndex(definition);
}

bool Loadout_ClientOwnsDefinition(int client, int def)
{
    int size = GetEntPropArraySize(client, Prop_Send, "m_hMyWeapons");
    for (int index = 0; index < size; index++)
    {
        int weapon = GetEntPropEnt(client, Prop_Send, "m_hMyWeapons", index);
        if (Loadout_GetWeaponDefinition(weapon) == def)
        {
            return true;
        }
    }
    return false;
}

// A weapon the player carries and bought this round that shares the slot
// with the one being bought, which the purchase will replace.
int Loadout_FindRefundablePurchase(
    int client,
    PlayerInventory inventory,
    int team,
    int slot,
    int def
)
{
    for (int index = 0; index < INVSIM_LOADOUT_MAX_PURCHASES; index++)
    {
        int weapon = EntRefToEntIndex(g_LoadoutPurchaseRef[client][index]);
        if (weapon == INVALID_ENT_REFERENCE
            || GetEntPropEnt(weapon, Prop_Send, "m_hOwnerEntity") != client)
        {
            continue;
        }
        int weaponDef = Loadout_GetWeaponDefinition(weapon);
        if (weaponDef != 0
            && weaponDef != def
            && inventory.HasLoadoutDef(team, slot, weaponDef))
        {
            return index;
        }
    }
    return -1;
}

// Buys the slot like the buy menu does, while GetItemInLoadout returns the
// requested weapon for it. FakeClientCommand runs the command immediately.
void Loadout_Buy(int client, PlayerInventory inventory, int team, int slot, int def)
{
    // Give the money back first so it counts toward the new weapon. The game
    // drops the replaced weapon, which is then removed so it can't be kept.
    int refund = 0;
    int refundWeapon = -1;
    int purchase = Loadout_FindRefundablePurchase(client, inventory, team, slot, def);
    if (purchase != -1)
    {
        refund = g_LoadoutPurchasePrice[client][purchase];
        refundWeapon = EntRefToEntIndex(g_LoadoutPurchaseRef[client][purchase]);
        Loadout_AddAccount(client, refund);
    }
    Loadout_SaveAccount(client);

    g_LoadoutBuyTeam[client] = team;
    g_LoadoutBuySlot[client] = slot;
    g_LoadoutBuyDef[client] = def;
    g_LoadoutBuyBought = false;
    g_LoadoutBuyRedirecting = true;
    FakeClientCommand(client, "buy unused %d", slot);
    g_LoadoutBuyRedirecting = false;
    bool bought = g_LoadoutBuyBought;
    Loadout_ClearBuy(client);

    if (purchase == -1)
    {
        return;
    }
    if (!bought)
    {
        Loadout_AddAccount(client, -refund);
        return;
    }

    g_LoadoutPurchaseRef[client][purchase] = INVALID_ENT_REFERENCE;
    g_LoadoutPurchasePrice[client][purchase] = 0;
    if (refundWeapon != INVALID_ENT_REFERENCE && IsValidEntity(refundWeapon))
    {
        if (GetEntPropEnt(refundWeapon, Prop_Send, "m_hOwnerEntity") == client)
        {
            RemovePlayerItem(client, refundWeapon);
        }
        RemoveEntity(refundWeapon);
    }
}

void Loadout_AddAccount(int client, int amount)
{
    int account = GetEntProp(client, Prop_Send, "m_iAccount");
    SetEntProp(client, Prop_Send, "m_iAccount", account + amount);
}
