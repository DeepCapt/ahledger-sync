/**
 * Net worth and shopping lists (addon 0.15.0, sync 0.2.30): the shapes the addon writes into its
 * saved file, how sync reads them, and how holdings are valued. Shared by sync, the API and the
 * site so all three count the same way.
 *
 * Saved file, per character (AHledgerDB.inventory[<key>]; the key is the character's GUID since
 * addon 0.15.2 and "Name-Realm" before, and is never read here):
 *   { n = "Name", r = "Realm", f = "Horde", m = "forever/pvp/horde/us", g = <copper>,
 *     t = <bags counted at>, bt = <bank counted at>, b = "<bags>", k = "<bank>" }
 * n is the name as the game shows it. On Forever that is first name and surname ("Sneedling
 * Herba") since 0.15.2; older addons wrote the first name alone, so two characters sharing one
 * were a single record. The site moves a first-name character over to its full name when that
 * arrives (firstNameRowFor in the db package).
 * where a holdings string is "id:count:bound" stacks joined by commas. A string, not a table,
 * so a few hundred stacks stay one line and the Lua reader never mistakes the ids for a list.
 *
 * Shopping list progress (AHledgerDB.listProgress["<list>:<item>"] = { b = <bought>, t = <at> }):
 * what the addon counted as bought on the auction house for each item of a list from the site.
 */
import { parseLuaSavedVariables, type LuaValue } from './addon';

/** One item on one side (bags or bank): how many, and how many of those are soulbound. */
export interface SideCount {
  id: number;
  count: number;
  bound: number;
}

/** One item a character holds, both sides together. */
export interface HoldingCount {
  id: number;
  bags: number;
  bank: number;
  bound: number;
}

export interface AddonCharacterInventory {
  name: string;
  realm: string;
  faction: 'alliance' | 'horde' | null;
  /** The addon's market key, e.g. forever/pvp/horde/us; null when it did not know. */
  market: string | null;
  /** Copper. */
  money: number;
  /** Unix seconds; 0 when never counted. */
  bagsAt: number;
  bankAt: number;
  bags: SideCount[];
  bank: SideCount[];
}

export interface ListProgress {
  list: number;
  id: number;
  bought: number;
  at: number;
}

export const INVENTORY_MAX_CHARACTERS = 50;
export const INVENTORY_MAX_ITEMS = 2000;
export const LIST_PROGRESS_MAX = 2000;
export const SHOPPING_LISTS_PER_USER = 20;
export const SHOPPING_ITEMS_PER_LIST = 100;
export const SHOPPING_LIST_NAME_MAX = 40;
/** Most units of one item a list can ask for. */
export const SHOPPING_QTY_MAX = 10_000;
/** A max price above this (copper) is a typo: 100,000 gold. */
export const SHOPPING_MAX_PRICE = 100_000 * 10_000;
const MAX_ITEM_ID = 99_999_999;
const MAX_COUNT = 1_000_000;
const MAX_MONEY = 10_000_000_000_000;

/**
 * A list name made safe to travel anywhere: letters (any script), digits, spaces and a few marks,
 * one space at a time, trimmed, at most SHOPPING_LIST_NAME_MAX characters. The same rule runs on
 * the site and in sync before the name is written into the addon's Lua file.
 */
export function cleanListName(raw: string): string {
  return raw
    .normalize('NFC')
    .replace(/[^\p{L}\p{N} '\-_.,()&+#!?]/gu, '')
    .replace(/\s+/g, ' ')
    .trim()
    .slice(0, SHOPPING_LIST_NAME_MAX)
    .trim();
}

/** "id:count:bound,..." into one row per id, sorted. Junk entries are skipped; repeats add up. */
export function parseHoldingString(s: unknown): SideCount[] {
  const out = new Map<number, SideCount>();
  if (typeof s !== 'string' || s.length === 0) return [];
  for (const part of s.split(',')) {
    const m = /^(\d{1,8}):(\d{1,7})(?::(\d{1,7}))?$/.exec(part.trim());
    if (!m) continue;
    const id = Number(m[1]);
    const count = Number(m[2]);
    const bound = Math.min(count, Number(m[3] ?? 0));
    if (id <= 0 || id > MAX_ITEM_ID || count <= 0 || count > MAX_COUNT) continue;
    const prev = out.get(id);
    out.set(id, {
      id,
      count: Math.min(MAX_COUNT, (prev?.count ?? 0) + count),
      bound: Math.min(MAX_COUNT, (prev?.bound ?? 0) + bound),
    });
    if (out.size >= INVENTORY_MAX_ITEMS) break;
  }
  return [...out.values()].sort((x, y) => x.id - y.id);
}

const num = (v: LuaValue | undefined): number | undefined =>
  typeof v === 'number' && Number.isFinite(v) ? v : undefined;
const text = (v: LuaValue | undefined, max: number): string =>
  typeof v === 'string' ? v.trim().slice(0, max) : '';

/** Bags and bank side by side as one row per item, sorted by id. Pure. */
export function mergeHoldings(
  bags: readonly SideCount[],
  bank: readonly SideCount[],
): HoldingCount[] {
  const rows = new Map<number, HoldingCount>();
  const row = (id: number) => {
    let r = rows.get(id);
    if (!r) {
      r = { id, bags: 0, bank: 0, bound: 0 };
      rows.set(id, r);
    }
    return r;
  };
  for (const c of bags) {
    const r = row(c.id);
    r.bags += c.count;
    r.bound += Math.min(c.count, c.bound);
  }
  for (const c of bank) {
    const r = row(c.id);
    r.bank += c.count;
    r.bound += Math.min(c.count, c.bound);
  }
  return [...rows.values()].sort((x, y) => x.id - y.id);
}

/** The characters' bags, bank and gold from a SavedVariables file; empty when absent. */
export function inventoryFromSavedVariables(src: string): AddonCharacterInventory[] {
  return inventoryFromRoot(parseLuaSavedVariables(src));
}

function inventoryFromRoot(root: Record<string, LuaValue>): AddonCharacterInventory[] {
  const db = root['AHledgerDB'];
  if (!db || typeof db !== 'object' || Array.isArray(db)) return [];
  const table = (db as Record<string, LuaValue>)['inventory'];
  if (!table || typeof table !== 'object' || Array.isArray(table)) return [];
  const out: AddonCharacterInventory[] = [];
  for (const raw of Object.values(table as Record<string, LuaValue>)) {
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) continue;
    const e = raw as Record<string, LuaValue>;
    const name = text(e['n'], 48);
    if (!name) continue;
    const f = text(e['f'], 16).toLowerCase();
    const market = text(e['m'], 64);
    const money = num(e['g']) ?? 0;
    out.push({
      name,
      realm: text(e['r'], 48),
      faction: f === 'alliance' || f === 'horde' ? f : null,
      market: /^[a-z0-9-]+(\/[a-z0-9-]+){3}$/.test(market) ? market : null,
      money: Math.max(0, Math.min(MAX_MONEY, Math.floor(money))),
      bagsAt: Math.max(0, Math.floor(num(e['t']) ?? 0)),
      bankAt: Math.max(0, Math.floor(num(e['bt']) ?? 0)),
      bags: parseHoldingString(e['b']),
      bank: parseHoldingString(e['k']),
    });
    if (out.length >= INVENTORY_MAX_CHARACTERS) break;
  }
  return out;
}

/** What the addon counted as bought for lists from the site; empty when absent. */
export function listProgressFromSavedVariables(src: string): ListProgress[] {
  const root = parseLuaSavedVariables(src);
  const db = root['AHledgerDB'];
  if (!db || typeof db !== 'object' || Array.isArray(db)) return [];
  const table = (db as Record<string, LuaValue>)['listProgress'];
  if (!table || typeof table !== 'object' || Array.isArray(table)) return [];
  const out: ListProgress[] = [];
  for (const [key, raw] of Object.entries(table as Record<string, LuaValue>)) {
    const m = /^(\d{1,9}):(\d{1,8})$/.exec(key);
    if (!m || !raw || typeof raw !== 'object' || Array.isArray(raw)) continue;
    const e = raw as Record<string, LuaValue>;
    const bought = num(e['b']);
    const at = num(e['t']);
    if (bought === undefined || bought < 0 || at === undefined || at <= 0) continue;
    out.push({
      list: Number(m[1]),
      id: Number(m[2]),
      bought: Math.min(SHOPPING_QTY_MAX * 10, Math.floor(bought)),
      at: Math.floor(at),
    });
    if (out.length >= LIST_PROGRESS_MAX) break;
  }
  return out.sort((a, b) => a.list - b.list || a.id - b.id);
}

/**
 * What a stack is worth: tradeable units at the better of the auction median and the vendor
 * price (you would sell to whichever pays more), soulbound units at the vendor price only, since
 * they cannot be listed. Unpriced units count as nothing. Pure; copper in, copper out.
 */
export function holdingValue(
  h: { bags: number; bank: number; bound: number },
  median: number | null | undefined,
  vendor: number | null | undefined,
): number {
  const total = Math.max(0, h.bags) + Math.max(0, h.bank);
  const bound = Math.min(total, Math.max(0, h.bound));
  const tradeable = total - bound;
  const v = vendor && vendor > 0 ? vendor : 0;
  const m = median && median > 0 ? median : 0;
  return tradeable * Math.max(m, v) + bound * v;
}

/** The auction median must beat the vendor by this factor to say "list it". */
export const LIST_OVER_VENDOR = 1.5;

/**
 * Where to sell a stack, the addon's rule: "auction" when the median beats the vendor by 1.5x,
 * "vendor" when the vendor pays more than the median (or nothing is listed), "either" between,
 * null with neither price. Pure.
 */
export function sellVerdict(
  median: number | null | undefined,
  vendor: number | null | undefined,
): 'auction' | 'vendor' | 'either' | null {
  const v = vendor && vendor > 0 ? vendor : null;
  const m = median && median > 0 ? median : null;
  if (m != null && (v == null || m >= v * LIST_OVER_VENDOR)) return 'auction';
  if (v != null && (m == null || m < v)) return 'vendor';
  if (m != null) return 'either';
  return null;
}

/** The import string a player pastes into the addon when sync is not installed. */
export const LIST_IMPORT_PREFIX = 'AHL-LIST:1:';

/**
 * A list as one line the addon can read: AHL-LIST:1:<name>:<id>x<qty>[@<max copper>],...
 * The name has its colons removed; the addon cleans it again on import. Pure.
 */
export function listImportString(
  name: string,
  items: Array<{ id: number; qty: number; maxPrice?: number | null }>,
): string {
  const safe = cleanListName(name).replace(/:/g, '') || 'List';
  const body = items
    .filter((i) => i.id > 0 && i.qty > 0)
    .slice(0, SHOPPING_ITEMS_PER_LIST)
    .map(
      (i) =>
        `${i.id}x${Math.min(SHOPPING_QTY_MAX, Math.floor(i.qty))}${i.maxPrice && i.maxPrice > 0 ? `@${Math.floor(i.maxPrice)}` : ''}`,
    )
    .join(',');
  return `${LIST_IMPORT_PREFIX}${safe}:${body}`;
}

/** Whether the addon's "Send bags and bank to my account" switch (inventorySync) is on. */
function inventorySyncOn(root: Record<string, LuaValue>): boolean {
  const db = root['AHledgerDB'];
  if (!db || typeof db !== 'object' || Array.isArray(db)) return false;
  const s = (db as Record<string, LuaValue>)['settings'];
  if (s && typeof s === 'object' && !Array.isArray(s)) {
    return (s as Record<string, LuaValue>)['inventorySync'] !== false;
  }
  return true;
}

/**
 * The body sync sends to /v1/upload/inventory, or null when the switch is off or the file
 * counts no character. Pure.
 */
export function inventoryUploadBody(src: string, game: 'forever' | 'classic-era'): string | null {
  const root = parseLuaSavedVariables(src);
  if (!inventorySyncOn(root)) return null;
  const characters = inventoryFromRoot(root);
  if (characters.length === 0) return null;
  return JSON.stringify({ game, characters });
}

/** The body sync sends to /v1/upload/lists: what the addon counted as bought. Pure. */
export function listsSyncBody(src: string, game: 'forever' | 'classic-era'): string {
  return JSON.stringify({ game, progress: listProgressFromSavedVariables(src) });
}
