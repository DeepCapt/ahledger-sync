/**
 * The realm table: which region and realm type a character's server number belongs to.
 *
 * Since client build 1.60.1.71037 the game does not tell addons the realm name, so the addon
 * cannot work out the auction house and asks the player (/ahl realm). The number in the
 * character's GUID still identifies the realm. Scans from addons that remember the realm name
 * carry both, and the server keeps what each contributor's named scans say about a number
 * (realm_server_sightings). This file settles those into a table, and writes and reads the text
 * the API serves to sync, which hands it to the addon so the player is not asked.
 *
 * A wrong row files every scan of a realm on the wrong auction house, so the rule is strict and
 * the table is not published until it has been checked against real scans (see
 * REALM_SERVERS_PUBLISHED).
 */
import { REGIONS, rulesetFromRealmName, type Region, type Ruleset } from './markets';

/**
 * Whether the API hands the table out. While false the route answers with an empty table, the
 * addon keeps asking the player, and the server only logs how each realm-less scan compares with
 * the table (the upload job in apps/workers: "realm table check").
 */
export const REALM_SERVERS_PUBLISHED = false;

/**
 * Where an addon got a realm name the game did not give it: `server` is a name it remembered
 * for the server number, `records` one it took from the character's saved bags and bank, which
 * match on character name and faction and so can be a namesake's realm. Kept with each
 * sighting, so the table can weigh them apart before it is published.
 */
export const REALM_BY = ['server', 'records'] as const;
export type RealmBy = (typeof REALM_BY)[number];

/** The most rows the route serves; a table past this is not one players' scans made. */
export const REALM_SERVERS_MAX_ROWS = 5000;
/** The most server numbers one key's sightings may cover. A player has a handful of realms. */
export const REALM_SERVER_MAX_PER_KEY = 40;

const NAME_REGION = /\b(US|EU|KR|TW|CN)\d*\b/;

/**
 * Whether a realm name says what the scan was filed as. A sighting is only kept when it does:
 * the realm type the name spells must be the market's, and a region the name carries ("CAMWOW
 * US1 Realm 10 RP") must be the market's region, so a realm entered wrongly in the realms table
 * or a client sent with the wrong region setting teaches the table nothing. Pure.
 */
export function realmNameAgrees(name: string, region: string, ruleset: string): boolean {
  if (name.trim() === '') return false;
  if (rulesetFromRealmName(name) !== ruleset) return false;
  const said = NAME_REGION.exec(name)?.[1]?.toLowerCase();
  return said === undefined || said === region;
}

/**
 * The realm types a table row may name: the ones Forever has. Every released sync and addon
 * checks rows against this same list and refuses the whole table for one row outside it, so a
 * row of any other type is never settled, served or read here either.
 */
export const REALM_SERVER_RULESETS = ['normal', 'pvp', 'rp', 'rppvp', 'hardcore'] as const;
const isTableRuleset = (r: string): boolean =>
  (REALM_SERVER_RULESETS as readonly string[]).includes(r);

/** Contributors who must agree on a number before it counts. */
export const REALM_SERVER_MIN_CONTRIBUTORS = 2;
/**
 * How many times the contributors who disagree the agreeing ones must outnumber. A character
 * name used on two realms can make one addon remember the wrong realm for a number, so one
 * dissenter among many does not unseat a row, but a number in real dispute is left out.
 */
export const REALM_SERVER_DISSENT_RATIO = 5;

/** What the contributors who named a realm for one server number said. */
export interface RealmServerTally {
  server: number;
  region: Region;
  ruleset: Ruleset;
  /** Distinct contributors (accounts, or keys without one) saying this. */
  contributors: number;
}

export interface RealmServerRow {
  server: number;
  region: Region;
  ruleset: Ruleset;
}

/**
 * The row for one server number, or null when the contributors are too few or do not agree.
 * `tallies` are all for the same number. Pure.
 */
export function settleRealmServer(tallies: RealmServerTally[]): RealmServerRow | null {
  let top: RealmServerTally | null = null;
  let tied = false;
  let total = 0;
  for (const t of tallies) {
    // Still counted as a voice against the others, but never the answer.
    if (!(t.contributors > 0)) continue;
    total += t.contributors;
    if (!top || t.contributors > top.contributors) {
      top = t;
      tied = false;
    } else if (t.contributors === top.contributors) {
      tied = true;
    }
  }
  if (!top || tied) return null;
  const dissent = total - top.contributors;
  if (top.contributors < REALM_SERVER_MIN_CONTRIBUTORS) return null;
  if (top.contributors < dissent * REALM_SERVER_DISSENT_RATIO) return null;
  if (!isTableRuleset(top.ruleset)) return null;
  return { server: top.server, region: top.region, ruleset: top.ruleset };
}

/** Every settled row, by server number. Pure. */
export function settleRealmServers(tallies: RealmServerTally[]): RealmServerRow[] {
  const by = new Map<number, RealmServerTally[]>();
  for (const t of tallies) {
    if (!Number.isInteger(t.server) || t.server <= 0) continue;
    const list = by.get(t.server);
    if (list) list.push(t);
    else by.set(t.server, [t]);
  }
  const out: RealmServerRow[] = [];
  for (const list of by.values()) {
    const row = settleRealmServer(list);
    if (row) out.push(row);
  }
  return out.sort((a, b) => a.server - b.server);
}

/**
 * The table's text. Plain lines, digits and lower-case letters only, because sync writes them
 * into a Lua file the game runs:
 *   AHR1|<game>|<built, unix seconds>|<rows>
 *   <server number>:<region>:<ruleset>
 */
export function realmServersBody(game: string, rows: RealmServerRow[], built: Date): string {
  const at = Math.floor(built.getTime() / 1000);
  const lines = rows.map((r) => `${r.server}:${r.region}:${r.ruleset}`);
  return [`AHR1|${game}|${at}|${lines.length}`, ...lines, ''].join('\n');
}

const HEADER = /^AHR1\|([a-z0-9-]{1,40})\|(\d{1,12})\|(\d{1,6})$/;
const LINE = /^([1-9]\d{0,9}):([a-z]{2}):([a-z]{2,10})$/;

export interface RealmServersTable {
  game: string;
  at: number;
  rows: RealmServerRow[];
}

/**
 * Reads the table text back, or null when anything about it is off: a line that is not a row, a
 * region or realm type this code does not know, a number listed twice, or a row count that does
 * not match the header. All or nothing, so half a table is never used. Pure.
 */
export function parseRealmServers(text: string): RealmServersTable | null {
  const lines = text.split('\n');
  if (lines.at(-1) === '') lines.pop();
  const head = HEADER.exec(lines[0] ?? '');
  if (!head) return null;
  const rows: RealmServerRow[] = [];
  const seen = new Set<number>();
  for (const line of lines.slice(1)) {
    const m = LINE.exec(line);
    if (!m) return null;
    const server = Number(m[1]);
    const region = m[2] as Region;
    const ruleset = m[3] as Ruleset;
    if (!Number.isSafeInteger(server) || server > 2_000_000_000) return null;
    if (!REGIONS.includes(region) || !isTableRuleset(ruleset)) return null;
    if (seen.has(server)) return null;
    seen.add(server);
    rows.push({ server, region, ruleset });
  }
  if (rows.length !== Number(head[3])) return null;
  return { game: head[1]!, at: Number(head[2]), rows };
}

/** How a realm-less scan's own region and realm type compare with the table. */
export type RealmServerVerdict = 'agree' | 'differ' | 'unknown';

/** Pure. */
export function realmServerVerdict(
  row: RealmServerRow | null,
  said: { region: string; ruleset: string },
): RealmServerVerdict {
  if (!row) return 'unknown';
  return row.region === said.region && row.ruleset === said.ruleset ? 'agree' : 'differ';
}
