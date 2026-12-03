/**
 * Talents read by the addon (addon 0.16.0, sync 0.2.34): the talents each of the player's own
 * characters has taken, so the build library on the site can show what players run without
 * anyone saving a build by hand. Player-contributed, like scans: nothing here comes from
 * Blizzard's API.
 *
 * Saved file, per character (AHledgerDB.talents[<GUID>]):
 *   { c = "PRIEST", l = <level>, t = <read at>, h = "traits" | "tabs", v = "<picks>",
 *     region = "us", r = "pvp" }
 * No character name is kept or sent. `v` lists the talents with a point in them:
 *   h = "traits":  "<node id>:<spell id>:<rank>" joined by commas (the Forever client keeps
 *                  talents in its trait tables; the spell id is the talent's own spell)
 *   h = "tabs":    "<tab>:<tier>:<column>:<rank>", all counted from 1 (the older talent calls)
 * A string, not a table, for the reason the bags are: one line, and the Lua reader never takes
 * the ids for a list.
 *
 * The site turns the picks into the talent calculator's own build string against the class's
 * trees as it holds them (buildFromPicks), so a build read in game and one made in the
 * calculator are the same string and count as the same build.
 */
import { parseLuaSavedVariables, type LuaValue } from './addon';

export const TALENTS_MAX_CHARACTERS = 30;
/** Talents with a point in them: no class has more than about 55 talents in all. */
export const TALENTS_MAX_PICKS = 80;
export const TALENT_CLASS_TOKENS = [
  'WARRIOR',
  'PALADIN',
  'HUNTER',
  'ROGUE',
  'PRIEST',
  'SHAMAN',
  'MAGE',
  'WARLOCK',
  'DRUID',
] as const;
export type TalentClassToken = (typeof TALENT_CLASS_TOKENS)[number];
export const TALENT_REGIONS = ['us', 'eu', 'kr', 'tw', 'cn'] as const;
export const TALENT_RULESETS = ['normal', 'pvp', 'rp', 'rppvp', 'hardcore'] as const;

/** A character GUID as the client writes it: Player-<server>-<hex>. */
export const TALENT_GUID = /^Player-\d{1,6}-[0-9A-F]{6,12}$/;
/** The picks string of each kind, whole. */
export const TALENT_PICKS = {
  traits: /^(?:\d{1,9}:\d{1,9}:\d{1,2}(?:,|$))*$/,
  tabs: /^(?:\d{1,2}:\d{1,2}:\d{1,2}:\d{1,2}(?:,|$))*$/,
} as const;
const PICKS_MAX_LENGTH = TALENTS_MAX_PICKS * 24;

/** One character of the saved file, as sync sends it. Short keys, as the addon stores them. */
export interface AddonTalentCharacter {
  /** The character's GUID; the site keeps only a hash of it, to tell characters apart. */
  id: string;
  c: TalentClassToken;
  l?: number;
  /** Unix seconds the talents were read. */
  t: number;
  h: 'traits' | 'tabs';
  v: string;
  region?: (typeof TALENT_REGIONS)[number];
  r?: (typeof TALENT_RULESETS)[number];
}

const isOneOf = <T extends string>(list: readonly T[], v: unknown): v is T =>
  typeof v === 'string' && (list as readonly string[]).includes(v);

/** The characters' talents from a SavedVariables file, cleaned; empty when absent. */
export function talentsFromSavedVariables(src: string): AddonTalentCharacter[] {
  const root = parseLuaSavedVariables(src);
  const db = root['AHledgerDB'];
  if (!db || typeof db !== 'object' || Array.isArray(db)) return [];
  const table = (db as Record<string, LuaValue>)['talents'];
  if (!table || typeof table !== 'object' || Array.isArray(table)) return [];
  const out: AddonTalentCharacter[] = [];
  for (const [id, raw] of Object.entries(table as Record<string, LuaValue>)) {
    if (!TALENT_GUID.test(id) || !raw || typeof raw !== 'object' || Array.isArray(raw)) continue;
    const e = raw as Record<string, LuaValue>;
    const c = e['c'];
    const h = e['h'];
    const v = e['v'];
    const t = e['t'];
    if (!isOneOf(TALENT_CLASS_TOKENS, c)) continue;
    if (h !== 'traits' && h !== 'tabs') continue;
    if (typeof v !== 'string' || v.length > PICKS_MAX_LENGTH || !TALENT_PICKS[h].test(v)) continue;
    if (typeof t !== 'number' || !Number.isInteger(t) || t < 1_700_000_000 || t > 4_102_444_800)
      continue;
    const ch: AddonTalentCharacter = { id, c, t, h, v };
    const l = e['l'];
    if (typeof l === 'number' && Number.isInteger(l) && l >= 1 && l <= 80) ch.l = l;
    if (isOneOf(TALENT_REGIONS, e['region'])) ch.region = e['region'];
    if (isOneOf(TALENT_RULESETS, e['r'])) ch.r = e['r'];
    out.push(ch);
  }
  // The most recently read first, so the cap keeps the characters being played.
  return out.sort((a, b) => b.t - a.t || a.id.localeCompare(b.id)).slice(0, TALENTS_MAX_CHARACTERS);
}

/** The body sync sends to /v1/upload/talents, or null when the file holds no talents. Pure. */
export function talentsUploadBody(src: string, game: 'forever' | 'classic-era'): string | null {
  const chars = talentsFromSavedVariables(src);
  if (chars.length === 0) return null;
  return JSON.stringify({ v: 1, game, chars });
}

/** One talent with points in it, by the trait node and spell or by its place in a tab. */
export type TalentPick =
  | { kind: 'traits'; node: number; spell: number; rank: number }
  | { kind: 'tabs'; tab: number; tier: number; column: number; rank: number };

/** The picks string into picks; null when it is not whole. Entries of rank 0 are dropped. */
export function parseTalentPicks(h: 'traits' | 'tabs', v: string): TalentPick[] | null {
  if (v.length > PICKS_MAX_LENGTH || !TALENT_PICKS[h].test(v)) return null;
  const out: TalentPick[] = [];
  for (const part of v.split(',')) {
    if (!part) continue;
    const n = part.split(':').map(Number);
    if (h === 'traits') {
      if (n[2]! > 0) out.push({ kind: 'traits', node: n[0]!, spell: n[1]!, rank: n[2]! });
    } else if (n[3]! > 0) {
      out.push({ kind: 'tabs', tab: n[0]!, tier: n[1]!, column: n[2]!, rank: n[3]! });
    }
    if (out.length > TALENTS_MAX_PICKS) return null;
  }
  return out;
}

/** A class's talent trees as the site holds them, in the calculator's order. */
export interface TalentLayout {
  /** The client build the trees were read from; the calculator prefixes its strings with it. */
  build: number | null;
  /** Tabs in the client's order; talents by tier, then column. */
  trees: Array<{
    name: string;
    talents: Array<{
      talentId: number;
      /** The trait node, where the import recorded it. */
      nodeId?: number | null;
      spellId: number;
      tier: number;
      column: number;
      maxRank: number;
    }>;
  }>;
}

export interface BuiltTalents {
  /** The calculator's build string: "<client build>.<digits>-<digits>-<digits>". */
  build: string;
  /** Points per tree, in tab order. */
  points: number[];
  spent: number;
}

/** Most talent points a character can have: one a level from 10 to 60. */
export const TALENT_POINTS_MAX = 51;

/** Points a tree needs for each row down, as the calculator has it. */
export const TALENT_POINTS_PER_TIER = 5;

/**
 * The picks as the calculator's build string, or null when they do not fit the trees: a talent
 * the site does not know (the game is a build ahead of the site), a rank past the talent's
 * most, the same talent twice, a talent in a row its tree has not the points to open, or more
 * points than a character can have. Nothing is guessed or clipped: a build that does not fit
 * is not a build. Pure.
 */
export function buildFromPicks(
  layout: TalentLayout,
  picks: readonly TalentPick[],
  level?: number | null,
): BuiltTalents | null {
  if (layout.trees.length === 0) return null;
  const ranks = layout.trees.map((t) => t.talents.map(() => 0));
  const bySpell = new Map<number, [number, number] | null>();
  const byNode = new Map<number, [number, number]>();
  const byPlace = new Map<string, [number, number]>();
  layout.trees.forEach((tree, i) =>
    tree.talents.forEach((t, j) => {
      // Two talents on one spell cannot be told apart by it.
      bySpell.set(t.spellId, bySpell.has(t.spellId) ? null : [i, j]);
      // A talent Classic Era never had carries its trait node id as its talent id.
      if (!byNode.has(t.talentId)) byNode.set(t.talentId, [i, j]);
      byPlace.set(`${i}:${t.tier}:${t.column}`, [i, j]);
    }),
  );
  // The trait node first, where the import recorded it: it is the talent's own identity.
  const nodeOf = new Map<number, [number, number]>();
  layout.trees.forEach((tree, i) =>
    tree.talents.forEach((t, j) => {
      if (t.nodeId != null) nodeOf.set(t.nodeId, [i, j]);
    }),
  );
  for (const p of picks) {
    const at =
      p.kind === 'traits'
        ? (nodeOf.get(p.node) ?? bySpell.get(p.spell) ?? byNode.get(p.node))
        : byPlace.get(`${p.tab - 1}:${p.tier - 1}:${p.column - 1}`);
    if (!at) return null;
    const [i, j] = at;
    const max = layout.trees[i]!.talents[j]!.maxRank;
    if (p.rank < 1 || p.rank > max || p.rank > 9 || ranks[i]![j] !== 0) return null;
    ranks[i]![j] = p.rank;
  }
  const points = ranks.map((r) => r.reduce((a, b) => a + b, 0));
  const spent = points.reduce((a, b) => a + b, 0);
  if (spent > TALENT_POINTS_MAX) return null;
  // The calculator's rule: a talent in row n needs 5n points in its tree.
  for (let i = 0; i < layout.trees.length; i++) {
    const tree = layout.trees[i]!;
    for (let j = 0; j < tree.talents.length; j++) {
      if (ranks[i]![j]! > 0 && points[i]! < tree.talents[j]!.tier * TALENT_POINTS_PER_TIER)
        return null;
    }
  }
  // The first point comes at level 10. A level the addon could not read rules nothing out.
  if (level != null && spent > Math.max(0, level - 9)) return null;
  const digits = ranks.map((r) => r.join('')).join('-');
  return { build: layout.build != null ? `${layout.build}.${digits}` : digits, points, spent };
}

/** "PRIEST" to "Priest", the class name the site files spells and builds under. */
export function classNameFromToken(token: TalentClassToken): string {
  return token.charAt(0) + token.slice(1).toLowerCase();
}
