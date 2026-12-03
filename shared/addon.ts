/**
 * Addon scan uploads: the wire format the companion (or the CLI) posts to `POST /v1/upload`, the
 * compact encoding the addon writes into SavedVariables, and a small Lua table reader for that
 * file. Pure TypeScript so the companion, the API, and the workers all share one definition.
 *
 * Wire format v1 (JSON, optionally gzip with `Content-Encoding: gzip`, at most UPLOAD_MAX_BYTES):
 *   { v: 1, addon, game, region, realm, faction, observedAt, full, build?, auctions: [[...], ...] }
 * Each auction is `[itemId, quantity, buyout, bid, timeLeft]` in copper / units / 0-4.
 *
 * Every request is signed with a per-install key: headers `x-ahl-key`, `x-ahl-ts` (unix seconds),
 * `x-ahl-nonce`, `x-ahl-signature` = hex HMAC-SHA256(secret, uploadSigningString(...)) over the
 * SHA-256 of the raw body bytes exactly as sent (compressed or not).
 */
import type { BlizzardClassicAuction } from './auctions';
import { marketRegionFor, type Region, type Ruleset } from './markets';
import { REALM_BY, type RealmBy } from './realmServers';

export const UPLOAD_VERSION = 1;
export const ADDON_UPLOAD_QUEUE = 'addon-upload';
/** Compressed. A full scan of 600,000 listings gzips to about 5 MB. */
export const UPLOAD_MAX_BYTES = 10 * 1024 * 1024;
/**
 * Listings in one scan. The EU megaserver houses of Forever passed 250,000 within days of the EU
 * launch (EU PvP Horde: 249,456 on 2026-11-07, refused from the next scan on), so the ceiling
 * sits well above the biggest house seen rather than at it.
 */
export const UPLOAD_MAX_AUCTIONS = 600_000;
/**
 * A scan's JSON once inflated, checked by the API and again by the worker: 600,000 listings is
 * about 16 MB, so anything past this is a decompression bomb. Decoding one that size takes
 * about 70 MB.
 */
export const UPLOAD_SCAN_MAX_INFLATED_BYTES = 24 * 1024 * 1024;
/** Accepted clock skew between the uploader and the API. */
export const UPLOAD_SKEW_MS = 5 * 60_000;
/** Nonces are remembered this long; requests older than the skew window are refused anyway. */
export const UPLOAD_NONCE_TTL_S = 15 * 60;
/** Listings priced above this multiple of the item's 30-day median, or below 1/multiple, are dropped. */
export const UPLOAD_OUTLIER_MULTIPLE = 20;
/**
 * A listing with no median to judge by (a new market, a new item) is dropped above this unit
 * price. No item on a Classic economy has ever sold for 50,000 gold; on launch night a Chipped
 * Bear Tooth listed at 999,999g was the whole of one market's value, and the price table the
 * addon downloads told every tooltip so.
 */
export const UPLOAD_NO_HISTORY_CEILING = 50_000 * 10_000;
/**
 * No listing is kept above this a unit, median or no median: 250,000 gold. A joke listing that
 * sits on the house for a day earns itself a median, and against that median it is no longer an
 * outlier; the Chipped Bear Tooth at 999,999g passed the 20x rule on its second day.
 */
export const UPLOAD_UNIT_CEILING = 250_000 * 10_000;
/** Scans observed further back than this are refused at the API (the ingest horizon is 90 days). */
export const UPLOAD_MAX_AGE_S = 7 * 86_400;
/** Bounds for one listing: item ids are int4 in the database; stacks never exceed a few thousand. */
export const UPLOAD_MAX_ITEM_ID = 2_147_483_647;
export const UPLOAD_MAX_QUANTITY = 10_000;
/** Copper. The gold cap is under 1e12; anything above is garbage or an overflow attempt. */
export const UPLOAD_MAX_COPPER = 10_000_000_000_000;
/** Limits for the SavedVariables reader: file size and table nesting. */
export const LUA_MAX_BYTES = 64 * 1024 * 1024;
export const LUA_MAX_DEPTH = 32;

export type UploadAuction = [
  itemId: number,
  quantity: number,
  buyout: number,
  bid: number,
  timeLeft: number,
];

export type UploadFaction = 'alliance' | 'horde';

export interface UploadScan {
  v: typeof UPLOAD_VERSION;
  /** Addon version string, e.g. "0.1.0". */
  addon: string;
  /** Game slug the uploader is playing: "forever", "classic-era". */
  game: string;
  region: Region;
  /**
   * Realm name as the client reports it. Empty since client build 1.60.1.71037, which names no
   * realm; `ruleset` must say which auction house the scan is of then.
   */
  realm: string;
  /** The ruleset of the house scanned, sent only when the realm name is empty. */
  ruleset?: Ruleset;
  /** What said that ruleset: the scan itself (addon 0.15.1) or the market pinned in the addon. */
  rulesetSource?: 'scan' | 'pinned';
  /** The server number from the character's GUID (addon 0.15.1), kept with the raw scan. */
  server?: number;
  /** Where a realm name the game did not give came from; see REALM_BY. */
  realmBy?: RealmBy;
  faction: UploadFaction;
  /** Server time of the scan, unix seconds. */
  observedAt: number;
  /** True when the scan covered the whole auction house. */
  full: boolean;
  /** Client build, e.g. "1.15.7 (58187)". */
  build?: string;
  auctions: UploadAuction[];
}

/** Job the API enqueues for the workers after signature and market checks pass. */
export interface AddonUploadJob {
  /** upload_keys.id */
  uploadKeyId: number;
  /** Public key id; recorded as scans.uploader_id. */
  uploaderId: string;
  marketId: number;
  gameId: number;
  marketSlug: string;
  observedAt: number;
  full: boolean;
  realm: string;
  /** The ruleset the scan carried in place of a realm name; absent when it named one. */
  ruleset?: Ruleset;
  /** What said that ruleset, and the GUID server number, as the upload gave them. */
  rulesetSource?: 'scan' | 'pinned';
  server?: number;
  /** Where a realm name the game did not give came from; see REALM_BY. */
  realmBy?: RealmBy;
  addon: string;
  build: string | null;
  /** SHA-256 of the raw request body; doubles as the scan's payload hash. */
  payloadHash: string;
  /**
   * Base64 of the gzip-compressed upload body (the whole UploadScan JSON), exactly as received.
   * Only when the API has no payload store: a big house's scan is megabytes, and every queued
   * job sits in a 1 GB Valkey that refuses writes when full.
   */
  bodyGz?: string;
  /**
   * Where the API staged the same gzip bytes in the raw archive (uploadPayloadKey), when it has
   * one. The worker reads the body from there and deletes it once the upload is settled.
   */
  bodyKey?: string;
  auctionCount: number;
}

/**
 * The archive key a queued upload's body is staged under until the worker has settled it. The
 * archive stores `<key>.gz`, which holds the gzip bytes the client sent. Keyed by the payload
 * hash, so a resend of the same body lands on the same object.
 */
export function uploadPayloadKey(payloadHash: string): string {
  return `${UPLOAD_PAYLOAD_PREFIX}/${payloadHash}.json`;
}

/** The archive prefix of staged upload bodies; anything older than a week there is an orphan. */
export const UPLOAD_PAYLOAD_PREFIX = 'incoming';

/** BullMQ's largest priority; a larger number waits longer. */
export const UPLOAD_PRIORITY_MAX = 2_097_151;

/**
 * The queue priority of an upload (1 runs first). When the workers fall behind, the scans that
 * keep each market current go first, so "last scan" stays fresh during a backlog:
 *   - a scan newer than any the API has seen for its market (`newestForMarket`) goes in band 1,
 *     the rest in band 2, so a quiet market's newest scan runs ahead of every busy market's
 *     older copies (though behind fresher newest scans of other markets);
 *   - within a band, the younger the scan when it arrived, the sooner it runs (one step a
 *     minute, up to a day), so the newest of a burst of saved scans lands first and the older
 *     ones can then be merged into it (see the worker's supersede rule).
 * Jobs with equal priority keep their arrival order. The priority is fixed at arrival; the worker
 * promotes any upload that has waited half an hour (promoteStaleUploads) to the end of band 1,
 * so a backlog does not hold up the newest scan of any market.
 */
export function uploadPriority(
  observedAtSec: number,
  nowMs: number,
  newestForMarket: boolean,
): number {
  const ageMin = Math.max(0, Math.floor((nowMs / 1000 - observedAtSec) / 60));
  const step = 1 + Math.min(ageMin, 1439);
  return Math.min(UPLOAD_PRIORITY_MAX, (newestForMarket ? 0 : 1440) + step);
}

/**
 * The queue priority of an observations job (vendor, quest and drop tables) on the same queue:
 * level with the start of band 2, so it runs after every market's newest scan and ahead of the
 * older copies. Without one it would go to BullMQ's plain wait list, which runs before every
 * prioritized upload.
 */
export const OBSERVATIONS_PRIORITY = 1441;

export function uploadSigningString(ts: string, nonce: string, bodySha256Hex: string): string {
  return `AHL1\n${ts}\n${nonce}\n${bodySha256Hex}`;
}

export const UPLOAD_NONCE = /^[A-Za-z0-9_-]{8,64}$/;
export const UPLOAD_KEY_ID = /^ahl_[a-z0-9]{16}$/;

const KEY_ALPHABET = 'abcdefghijklmnopqrstuvwxyz0123456789';

function randomBytesWeb(n: number): Uint8Array {
  const out = new Uint8Array(n);
  globalThis.crypto.getRandomValues(out);
  return out;
}

function base64url(bytes: Uint8Array): string {
  let bin = '';
  for (const b of bytes) bin += String.fromCharCode(b);
  const b64 = typeof btoa === 'function' ? btoa(bin) : Buffer.from(bytes).toString('base64');
  return b64.replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

/**
 * `ahl_` + 16 unbiased base-36 characters, and a 256-bit secret shown once. Uses Web Crypto so
 * it runs in Node and in the browser alike.
 */
export function generateUploadKey(): { keyId: string; secret: string } {
  let id = '';
  while (id.length < 16) {
    for (const b of randomBytesWeb(32)) {
      if (b < 252) id += KEY_ALPHABET[b % 36]!; // 252 = 7 * 36: reject the biased tail
      if (id.length === 16) break;
    }
  }
  return { keyId: `ahl_${id}`, secret: base64url(randomBytesWeb(32)) };
}

// ---------------------------------------------------------------------------------------------
// Compact scan encoding (what the addon writes)
// ---------------------------------------------------------------------------------------------

/**
 * "itemID:count:buyout:bid:timeLeft;itemID:..." Malformed entries are skipped, never fatal:
 * one bad listing must not cost a whole scan.
 */
export function parseCompactAuctions(data: string): UploadAuction[] {
  const out: UploadAuction[] = [];
  if (!data) return out;
  for (const entry of data.split(';')) {
    if (!entry) continue;
    const parts = entry.split(':');
    if (parts.length !== 5) continue;
    const nums = parts.map((p) => Number(p));
    if (!nums.every((n) => Number.isSafeInteger(n) && n >= 0)) continue;
    const [itemId, quantity, buyout, bid, timeLeft] = nums as [
      number,
      number,
      number,
      number,
      number,
    ];
    if (itemId <= 0 || itemId > UPLOAD_MAX_ITEM_ID) continue;
    if (quantity <= 0 || quantity > UPLOAD_MAX_QUANTITY) continue;
    if (buyout > UPLOAD_MAX_COPPER || bid > UPLOAD_MAX_COPPER) continue;
    out.push([itemId, quantity, buyout, bid, Math.min(timeLeft, 4)]);
  }
  return out;
}

export function encodeCompactAuctions(auctions: readonly UploadAuction[]): string {
  return auctions.map((a) => a.join(':')).join(';');
}

/** Shape uploads into the Blizzard Classic auction shape the ingest pipeline already speaks. */
export function uploadToBlizzardAuctions(
  auctions: readonly UploadAuction[],
): BlizzardClassicAuction[] {
  return auctions.map(([itemId, quantity, buyout, bid], i) => ({
    id: i + 1,
    item: { id: itemId },
    quantity,
    buyout,
    bid,
  }));
}

/**
 * Structural check for a decoded upload; the API layers zod on top for messages. Bounds keep one
 * crafted listing from overflowing int4 columns or dominating quantity-weighted percentiles.
 */
export function isUploadAuction(v: unknown): v is UploadAuction {
  if (!Array.isArray(v) || v.length !== 5) return false;
  if (!v.every((n) => Number.isSafeInteger(n) && n >= 0)) return false;
  const [itemId, quantity, buyout, bid, timeLeft] = v as number[];
  return (
    itemId! > 0 &&
    itemId! <= UPLOAD_MAX_ITEM_ID &&
    quantity! > 0 &&
    quantity! <= UPLOAD_MAX_QUANTITY &&
    buyout! <= UPLOAD_MAX_COPPER &&
    bid! <= UPLOAD_MAX_COPPER &&
    timeLeft! <= 4
  );
}

// ---------------------------------------------------------------------------------------------
// SavedVariables reader
// ---------------------------------------------------------------------------------------------

/** One scan as the addon stores it in `AHledgerDB.scans`. */
export interface SavedScan {
  /** Empty when the client named no realm (build 1.60.1.71037 on); `ruleset` is set then. */
  realm: string;
  /**
   * Which auction house a scan with no realm name is of, and what said so: the scan itself
   * (addon 0.15.1 writes it once the player has answered /ahl realm), or, for a scan saved by
   * an older addon, the market pinned in the addon options.
   */
  ruleset?: Ruleset;
  rulesetSource?: 'scan' | 'pinned';
  /** The server number from the character's GUID (addon 0.15.1). */
  server?: number;
  /** Where a realm name the game did not give came from (addon 0.15.1); see REALM_BY. */
  realmBy?: RealmBy;
  faction: string;
  region: string;
  /** Unix seconds (GetServerTime). */
  ts: number;
  build?: string;
  addon?: string;
  full?: boolean;
  count?: number;
  data: string;
}

export type LuaValue = null | boolean | number | string | LuaValue[] | { [k: string]: LuaValue };

/**
 * Parse the subset of Lua that WoW writes into SavedVariables files: top-level `Name = value`
 * assignments, table constructors with `[key] =`, `name =`, and positional entries, strings,
 * numbers, booleans, nil, and `--` comments. Tables whose keys are exactly 1..n become arrays.
 */
/**
 * One file text is read by several extractors in a row (scans, item sources, quests, the ledger,
 * the watchlist, the sightings), each of which used to tokenise the whole file again. The last
 * parse is kept while the same text is being handed around; callers only read the result.
 */
let lastParse: { src: string; root: Record<string, LuaValue> } | null = null;

export function parseLuaSavedVariables(src: string): Record<string, LuaValue> {
  if (lastParse && lastParse.src === src) return lastParse.root;
  const root = parseLuaSavedVariablesUncached(src);
  lastParse = { src, root };
  return root;
}

function parseLuaSavedVariablesUncached(src: string): Record<string, LuaValue> {
  if (src.length > LUA_MAX_BYTES) {
    throw new Error(`lua parse error: input exceeds ${LUA_MAX_BYTES} bytes`);
  }
  const p = new LuaParser(src);
  const out: Record<string, LuaValue> = {};
  p.skipTrivia();
  while (!p.eof()) {
    const name = p.identifier();
    p.skipTrivia();
    p.expect('=');
    p.skipTrivia();
    out[name] = p.value();
    p.skipTrivia();
  }
  return out;
}

const NUMBER_RE = /-?(?:0[xX][0-9a-fA-F]+|\d+\.?\d*(?:[eE][+-]?\d+)?|\.\d+(?:[eE][+-]?\d+)?)/y;

class LuaParser {
  private i = 0;
  private depth = 0;
  constructor(private readonly s: string) {}

  eof(): boolean {
    return this.i >= this.s.length;
  }

  private fail(msg: string): never {
    throw new Error(`lua parse error at ${this.i}: ${msg}`);
  }

  skipTrivia(): void {
    const s = this.s;
    for (;;) {
      while (this.i < s.length && /\s/.test(s[this.i]!)) this.i++;
      if (s.startsWith('--', this.i)) {
        const nl = s.indexOf('\n', this.i);
        this.i = nl === -1 ? s.length : nl + 1;
        continue;
      }
      return;
    }
  }

  expect(ch: string): void {
    if (this.s[this.i] !== ch) this.fail(`expected "${ch}"`);
    this.i++;
  }

  identifier(): string {
    const m = /^[A-Za-z_][A-Za-z0-9_]*/.exec(this.s.slice(this.i, this.i + 128));
    if (!m) this.fail('expected identifier');
    this.i += m[0].length;
    return m[0];
  }

  value(): LuaValue {
    const c = this.s[this.i];
    if (c === '{') return this.table();
    if (c === '"' || c === "'") return this.string(c);
    if (c === '[' && this.s[this.i + 1] === '[') return this.longString();
    const rest = this.s.slice(this.i, this.i + 64);
    if (/^true\b/.test(rest)) {
      this.i += 4;
      return true;
    }
    if (/^false\b/.test(rest)) {
      this.i += 5;
      return false;
    }
    if (/^nil\b/.test(rest)) {
      this.i += 3;
      return null;
    }
    NUMBER_RE.lastIndex = this.i;
    const num = NUMBER_RE.exec(this.s);
    if (num) {
      this.i += num[0].length;
      return Number(num[0]);
    }
    return this.fail('unexpected token');
  }

  private string(quote: string): string {
    this.i++;
    let out = '';
    const s = this.s;
    while (this.i < s.length) {
      const c = s[this.i]!;
      if (c === quote) {
        this.i++;
        return out;
      }
      if (c === '\\') {
        const n = s[this.i + 1] ?? '';
        const simple: Record<string, string> = {
          n: '\n',
          t: '\t',
          r: '\r',
          '\\': '\\',
          '"': '"',
          "'": "'",
          '\n': '\n',
          a: '\x07',
          b: '\b',
          f: '\f',
          v: '\v',
        };
        if (n in simple) {
          out += simple[n];
          this.i += 2;
          continue;
        }
        const dec = /^\d{1,3}/.exec(s.slice(this.i + 1, this.i + 4));
        if (dec) {
          out += String.fromCharCode(Number(dec[0]));
          this.i += 1 + dec[0].length;
          continue;
        }
        this.fail('bad escape');
      }
      out += c;
      this.i++;
    }
    return this.fail('unterminated string');
  }

  private longString(): string {
    const end = this.s.indexOf(']]', this.i + 2);
    if (end === -1) this.fail('unterminated long string');
    const out = this.s.slice(this.i + 2, end);
    this.i = end + 2;
    return out;
  }

  private table(): LuaValue {
    if (++this.depth > LUA_MAX_DEPTH) this.fail(`table nesting deeper than ${LUA_MAX_DEPTH}`);
    try {
      return this.tableBody();
    } finally {
      this.depth--;
    }
  }

  private tableBody(): LuaValue {
    this.expect('{');
    const entries: Array<[string | number, LuaValue]> = [];
    let positional = 1;
    for (;;) {
      this.skipTrivia();
      const c = this.s[this.i];
      if (c === '}') {
        this.i++;
        break;
      }
      if (c === undefined) this.fail('unterminated table');
      let key: string | number;
      if (c === '[' && this.s[this.i + 1] !== '[') {
        this.i++;
        this.skipTrivia();
        const k = this.value();
        if (typeof k !== 'string' && typeof k !== 'number') this.fail('bad table key');
        key = k;
        this.skipTrivia();
        this.expect(']');
        this.skipTrivia();
        this.expect('=');
        this.skipTrivia();
      } else {
        const ident = /^[A-Za-z_][A-Za-z0-9_]*\s*=/.exec(this.s.slice(this.i, this.i + 160));
        if (ident && !/^(true|false|nil)\s*=/.test(ident[0])) {
          key = this.identifier();
          this.skipTrivia();
          this.expect('=');
          this.skipTrivia();
        } else {
          key = positional++;
        }
      }
      entries.push([key, this.value()]);
      this.skipTrivia();
      const sep = this.s[this.i];
      if (sep === ',' || sep === ';') this.i++;
    }
    const isArray =
      entries.length > 0 && entries.every(([k], idx) => typeof k === 'number' && k === idx + 1);
    if (isArray) return entries.map(([, v]) => v);
    const obj: { [k: string]: LuaValue } = {};
    for (const [k, v] of entries) obj[String(k)] = v;
    return obj;
  }
}

function str(v: LuaValue | undefined): string | undefined {
  return typeof v === 'string' ? v : undefined;
}

/** Extract the scans the addon saved. Unknown shapes are skipped rather than thrown. */
/** One entry of the addon's auction ledger (AHledgerDB.ledger, addon 0.11.0). */
export interface AddonLedgerEntry {
  /** Unix seconds. */
  t: number;
  k: 'post' | 'sale' | 'buy' | 'expire' | 'cancel';
  id?: number;
  name: string;
  q: number;
  p: number;
  cut?: number;
  dep?: number;
  /** The addon's running sequence number (0.12.1), so two entries alike in the same second stay two. */
  s?: number;
}

export const LEDGER_KINDS = ['post', 'sale', 'buy', 'expire', 'cancel'] as const;
const LEDGER_KIND = new Set(['post', 'sale', 'buy', 'expire', 'cancel']);
export const LEDGER_MAX_ENTRIES = 3000;

/** The addon's ledger from a SavedVariables file, cleaned; empty when absent. */
export function ledgerFromSavedVariables(src: string): AddonLedgerEntry[] {
  const root = parseLuaSavedVariables(src);
  const db = root['AHledgerDB'];
  if (!db || typeof db !== 'object' || Array.isArray(db)) return [];
  const list = (db as Record<string, LuaValue>)['ledger'];
  if (!Array.isArray(list)) return [];
  const out: AddonLedgerEntry[] = [];
  const num = (v: unknown) => (typeof v === 'number' && Number.isFinite(v) ? v : undefined);
  for (const raw of list) {
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) continue;
    const e = raw as Record<string, LuaValue>;
    const t = num(e['t']);
    const k = typeof e['k'] === 'string' ? e['k'] : '';
    const name = typeof e['name'] === 'string' ? e['name'].trim() : '';
    const q = num(e['q']);
    const p = num(e['p']);
    if (t === undefined || t <= 0 || !LEDGER_KIND.has(k) || !name || q === undefined || q <= 0)
      continue;
    const id = num(e['id']);
    const entry: AddonLedgerEntry = {
      t: Math.floor(t),
      k: k as AddonLedgerEntry['k'],
      name: name.slice(0, 120),
      q: Math.floor(q),
      p: Math.max(0, Math.floor(p ?? 0)),
    };
    if (id !== undefined && id > 0) entry.id = Math.floor(id);
    const cut = num(e['cut']);
    const dep = num(e['dep']);
    const seq = num(e['s']);
    if (cut !== undefined && cut > 0) entry.cut = Math.floor(cut);
    if (dep !== undefined && dep > 0) entry.dep = Math.floor(dep);
    if (seq !== undefined && seq > 0) entry.s = Math.floor(seq);
    out.push(entry);
    if (out.length >= LEDGER_MAX_ENTRIES) break;
  }
  return out;
}

/** One player the addon saw (AHledgerDB.sightings, addon 0.12.0), keyed by the name shown. */
export interface AddonSighting {
  n: string;
  r?: 'normal' | 'pvp' | 'rp' | 'rppvp' | 'hardcore';
  f?: 'Alliance' | 'Horde';
  c?: string;
  l?: number;
}

export const SIGHTINGS_MAX = 5000;
const SIGHTING_RULESET = new Set(['normal', 'pvp', 'rp', 'rppvp', 'hardcore']);

/** The addon's sightings table from a SavedVariables file, cleaned; empty when absent. */
export function sightingsFromSavedVariables(src: string): AddonSighting[] {
  const root = parseLuaSavedVariables(src);
  const db = root['AHledgerDB'];
  if (!db || typeof db !== 'object' || Array.isArray(db)) return [];
  const table = (db as Record<string, LuaValue>)['sightings'];
  if (!table || typeof table !== 'object' || Array.isArray(table)) return [];
  const out: AddonSighting[] = [];
  for (const [name, raw] of Object.entries(table as Record<string, LuaValue>)) {
    const n = name.trim();
    if (n.length < 2 || n.length > 90 || !raw || typeof raw !== 'object' || Array.isArray(raw))
      continue;
    const e = raw as Record<string, LuaValue>;
    const s: AddonSighting = { n: n.slice(0, 90) };
    if (typeof e['r'] === 'string' && SIGHTING_RULESET.has(e['r']))
      s.r = e['r'] as AddonSighting['r'];
    if (e['f'] === 'Alliance' || e['f'] === 'Horde') s.f = e['f'];
    if (typeof e['c'] === 'string' && e['c'].length <= 20) s.c = e['c'];
    if (typeof e['l'] === 'number' && e['l'] >= 1 && e['l'] <= 80) s.l = Math.floor(e['l']);
    out.push(s);
    if (out.length >= SIGHTINGS_MAX) break;
  }
  return out;
}

/**
 * One reading of a character's own Rank Points (addon 0.13.0): the client's raw numbers. Short
 * keys, as the addon stores them: lv/e/th the hidden "PvP Rank Points" renown (level, points into
 * it, points it needs), cs its reputation standing, cq/ct/cw the Rank Points currency (held, ever
 * earned, earned this week), rr the rank currency, h honor, m the battleground map, w 1 for a win.
 */
export interface AddonPvpReading {
  t: number;
  ev: 'login' | 'change' | 'start' | 'end' | 'after';
  lv?: number;
  e?: number;
  th?: number;
  cs?: number;
  cq?: number;
  ct?: number;
  cw?: number;
  rr?: number;
  h?: number;
  m?: number;
  w?: 0 | 1;
}

/** A character the addon read Rank Points on, with what the client said about it. */
export interface AddonPvpCharacter {
  n: string;
  region: 'us' | 'eu';
  r?: AddonSighting['r'];
  f?: 'Alliance' | 'Horde';
  c?: string;
  l?: number;
  log: AddonPvpReading[];
}

export const PVP_POINTS_MAX_CHARACTERS = 30;
export const PVP_POINTS_MAX_READINGS = 400;
const PVP_EVENTS = new Set(['login', 'change', 'start', 'end', 'after']);
const PVP_NUMBER_KEYS = ['lv', 'e', 'th', 'cs', 'cq', 'ct', 'cw', 'rr', 'h', 'm'] as const;

/**
 * The addon's Rank Points log (AHledgerDB.pvpPoints, keyed by character name) from a
 * SavedVariables file, cleaned; empty when absent. Numbers outside what the client can hold
 * are dropped, never clamped, so a garbled one cannot pass as real.
 */
export function pvpPointsFromSavedVariables(src: string): AddonPvpCharacter[] {
  const root = parseLuaSavedVariables(src);
  const db = root['AHledgerDB'];
  if (!db || typeof db !== 'object' || Array.isArray(db)) return [];
  const table = (db as Record<string, LuaValue>)['pvpPoints'];
  if (!table || typeof table !== 'object' || Array.isArray(table)) return [];
  const out: AddonPvpCharacter[] = [];
  for (const [name, raw] of Object.entries(table as Record<string, LuaValue>)) {
    const n = name.trim();
    if (n.length < 2 || n.length > 90 || !raw || typeof raw !== 'object' || Array.isArray(raw))
      continue;
    const c = raw as Record<string, LuaValue>;
    const region = c['region'];
    if (region !== 'us' && region !== 'eu') continue;
    const logRaw = c['log'];
    if (!Array.isArray(logRaw)) continue;
    const log: AddonPvpReading[] = [];
    for (const item of logRaw) {
      if (!item || typeof item !== 'object' || Array.isArray(item)) continue;
      const e = item as Record<string, LuaValue>;
      const t = e['t'];
      const ev = e['ev'];
      if (typeof t !== 'number' || !Number.isInteger(t) || t < 1_700_000_000 || t > 4_102_444_800)
        continue;
      if (typeof ev !== 'string' || !PVP_EVENTS.has(ev)) continue;
      const r: AddonPvpReading = { t, ev: ev as AddonPvpReading['ev'] };
      for (const k of PVP_NUMBER_KEYS) {
        const v = e[k];
        if (typeof v === 'number' && Number.isInteger(v) && v >= 0 && v <= 10_000_000) r[k] = v;
      }
      if (e['w'] === 0 || e['w'] === 1) r.w = e['w'];
      log.push(r);
    }
    if (log.length === 0) continue;
    const ch: AddonPvpCharacter = {
      n: n.slice(0, 90),
      region,
      log: log.slice(-PVP_POINTS_MAX_READINGS),
    };
    if (typeof c['r'] === 'string' && SIGHTING_RULESET.has(c['r']))
      ch.r = c['r'] as AddonSighting['r'];
    if (c['f'] === 'Alliance' || c['f'] === 'Horde') ch.f = c['f'];
    if (typeof c['c'] === 'string' && c['c'].length <= 20) ch.c = c['c'];
    if (typeof c['l'] === 'number' && c['l'] >= 1 && c['l'] <= 80) ch.l = Math.floor(c['l']);
    out.push(ch);
    if (out.length >= PVP_POINTS_MAX_CHARACTERS) break;
  }
  return out;
}

/** The rulesets a Forever scan can be of; "era" is Classic Era's and names no Forever house. */
const SCAN_RULESETS: readonly Ruleset[] = ['normal', 'pvp', 'rp', 'rppvp', 'hardcore'];

function scanRuleset(v: LuaValue | undefined): Ruleset | undefined {
  return typeof v === 'string' && (SCAN_RULESETS as readonly string[]).includes(v)
    ? (v as Ruleset)
    : undefined;
}

function luaTable(v: LuaValue | undefined): Record<string, LuaValue> | undefined {
  return v && typeof v === 'object' && !Array.isArray(v) ? v : undefined;
}

/**
 * The ruleset of the market pinned in the addon options, for a scan of this faction and region
 * saved by an addon older than 0.15.1. The pin is one setting for the whole account and was made
 * to show another market's prices, so it speaks for a scan only when it is a Forever market of
 * the scan's own faction and region; a pin on anything else says nothing about the scan.
 */
function pinnedRuleset(
  db: Record<string, LuaValue>,
  faction: string,
  region: string,
): Ruleset | undefined {
  const market = str(luaTable(db['settings'])?.['market'])?.trim().toLowerCase();
  const m = market?.match(/^forever\/([a-z]+)\/([a-z]+)\/([a-z]+)$/);
  if (!m) return undefined;
  const scanRegion = REGION_ALIASES[region.toLowerCase()];
  // Taiwan and Korea are separate houses; addons up to 0.15.1 pinned and tagged Taiwan as "kr".
  const marketRegion = scanRegion;
  if (m[2] !== faction.toLowerCase() || !marketRegion || m[3] !== marketRegion) return undefined;
  return scanRuleset(m[1]);
}

/** What a saved file holds: the scans that can be placed, and how many cannot. */
export interface SavedScans {
  scans: SavedScan[];
  /**
   * The unplaced scans by what they wait for. `needAddon`: saved by an addon older than 0.15.1,
   * with no server number, so nothing will ever say where they are from; the addon must be
   * updated and the auction house scanned again. `needAnswer`: saved by 0.15.1 or newer, which
   * asks the player which kind of realm the character is on; they are sent once it is answered.
   * The two add up to `unplaced`.
   */
  needAddon: number;
  needAnswer: number;
  /**
   * The addon version that wrote the file: AHledgerDB.addon (0.15.2 and newer), else the
   * version the newest scan carries. Undefined when the file says neither.
   */
  addonVersion?: string;
  /**
   * Scans with no realm name and nothing that says which auction house they are of, newer than
   * every scan of their faction and region that could be placed. They stay in the file; the player answers /ahl realm in
   * the addon (0.15.1) and they are marked and sent. Older ones are not counted: a newer scan
   * of the same player has gone out since, so nothing is waiting on them.
   */
  unplaced: number;
}

/**
 * Extract the scans the addon saved. Unknown shapes are skipped rather than thrown. A scan
 * with no realm name (client build 1.60.1.71037 gives none) is placed by the ruleset it carries;
 * one saved by an addon older than 0.15.1, which wrote no ruleset and no server number, by the
 * pinned market when that is of the scan's own faction and region. With neither it is left out.
 * Nothing is inferred from the rest of the file: a scan does not say which character took it,
 * and a guess files one auction house's prices on another.
 */
export function readSavedScans(src: string): SavedScans {
  const root = parseLuaSavedVariables(src);
  const db = root['AHledgerDB'];
  const none: SavedScans = { scans: [], unplaced: 0, needAddon: 0, needAnswer: 0 };
  if (!db || typeof db !== 'object' || Array.isArray(db)) return none;
  const wrote = plainVersion(str(db['addon']));
  const scans = db['scans'];
  if (!Array.isArray(scans)) return wrote ? { ...none, addonVersion: wrote } : none;
  const out: SavedScan[] = [];
  const unplacedAt: Array<{ ts: number; where: string; answer: boolean }> = [];
  let newest: { ts: number; addon: string } | undefined;
  const whereOf = (faction: string, region: string) =>
    `${faction.toLowerCase()}|${region.toLowerCase()}`;
  for (const s of scans) {
    if (!s || typeof s !== 'object' || Array.isArray(s)) continue;
    const rawRealm = str(s['realm']);
    // A name of spaces only is no name; a real one is kept exactly as the client gave it.
    const realm = rawRealm === undefined ? undefined : rawRealm.trim() === '' ? '' : rawRealm;
    const faction = str(s['faction']);
    const region = str(s['region']);
    const data = str(s['data']);
    const ts = typeof s['ts'] === 'number' ? s['ts'] : undefined;
    if (realm === undefined || !faction || !region || data === undefined || ts === undefined)
      continue;
    const scan: SavedScan = {
      realm,
      faction,
      region,
      ts,
      data,
      build: str(s['build']),
      addon: str(s['addon']),
      full: typeof s['full'] === 'boolean' ? s['full'] : undefined,
      count: typeof s['count'] === 'number' ? s['count'] : undefined,
    };
    const server = s['server'];
    if (typeof server === 'number' && Number.isInteger(server) && server > 0) scan.server = server;
    const by = plainVersion(scan.addon);
    if (by && (!newest || ts > newest.ts)) newest = { ts, addon: by };
    // Where a name the game did not give came from; only a named scan has one.
    const realmBy = str(s['realmBy']);
    if (realm && realmBy && (REALM_BY as readonly string[]).includes(realmBy)) {
      scan.realmBy = realmBy as RealmBy;
    }
    if (!realm) {
      const own = scanRuleset(s['ruleset']);
      // A scan with a server number is from addon 0.15.1, which asks the player; the pin is
      // not put in place of an answer the player has not given.
      const pinned =
        own || scan.server !== undefined ? undefined : pinnedRuleset(db, faction, region);
      const ruleset = own ?? pinned;
      if (!ruleset) {
        // 0.15.1 and newer ask the player. The server number says so, and so does the version
        // for the rare scan saved before the client had named the character.
        const asks =
          scan.server !== undefined || (by !== undefined && !versionBehind(by, '0.15.1'));
        unplacedAt.push({ ts, where: whereOf(faction, region), answer: asks });
        continue;
      }
      scan.ruleset = ruleset;
      scan.rulesetSource = own ? 'scan' : 'pinned';
    }
    out.push(scan);
  }
  // Per faction and region: a newer Alliance scan sent says nothing about a Horde one waiting.
  const newestPlaced = new Map<string, number>();
  for (const s of out) {
    const where = whereOf(s.faction, s.region);
    newestPlaced.set(where, Math.max(newestPlaced.get(where) ?? 0, s.ts));
  }
  const waiting = unplacedAt.filter((u) => u.ts > (newestPlaced.get(u.where) ?? 0));
  const needAnswer = waiting.filter((u) => u.answer).length;
  const addonVersion = wrote ?? newest?.addon;
  return {
    scans: out,
    unplaced: waiting.length,
    needAddon: waiting.length - needAnswer,
    needAnswer,
    ...(addonVersion ? { addonVersion } : {}),
  };
}

/**
 * What marks a saved scan as sent in sync's list of sent scans. A scan with no realm name is
 * placed by the realm type it carries, and that can be put right after the scan went out (the
 * player corrects /ahl realm, or the addon learns the realm from the site): the same scan under
 * another realm type is another upload, for another auction house, so the realm type is part of
 * the mark (sync 0.2.33). Only when the scan itself carries it: a realm type read from the
 * pinned market changes whenever the player looks at another market's prices, and that must
 * not send old scans again. A named scan is marked as it always was. Pure.
 */
export function savedScanKey(s: SavedScan): string {
  const base = `${s.region}|${s.realm}|${s.faction}|${s.ts}`;
  return s.realm === '' && s.ruleset && s.rulesetSource === 'scan' ? `${base}|${s.ruleset}` : base;
}

/** A dotted version of digits ("0.15.2"), or undefined for anything else. */
function plainVersion(v: string | undefined): string | undefined {
  return v !== undefined && /^\d{1,4}(\.\d{1,4}){1,3}$/.test(v) ? v : undefined;
}

/**
 * True when `installed` is an older version than `latest`. Both must be dotted digits; anything
 * else is never "behind", so a malformed value cannot tell a player to update. Pure.
 */
export function versionBehind(installed: string | undefined, latest: string | undefined): boolean {
  const a = plainVersion(installed);
  const b = plainVersion(latest);
  if (!a || !b) return false;
  const x = a.split('.').map(Number);
  const y = b.split('.').map(Number);
  for (let i = 0; i < Math.max(x.length, y.length); i++) {
    const d = (x[i] ?? 0) - (y[i] ?? 0);
    if (d !== 0) return d < 0;
  }
  return false;
}

/**
 * What sync tells a player whose file holds scans it cannot send, or null when there are none.
 * The two cases need different things from the player, so each is said on its own. Pure.
 */
export function heldScansNote(held: { needAddon: number; needAnswer: number }): string | null {
  const parts: string[] = [];
  if (held.needAnswer > 0) {
    parts.push(
      `${held.needAnswer} scan(s) are waiting for an answer in the game. The game no longer tells addons the realm, so the AHledger addon asks which kind of realm the character is on. Log in on the character that scanned and pick it in the box the addon opens (addon 0.15.2 or newer), or type the one that fits: /ahl realm normal (a PvE realm), /ahl realm pvp, /ahl realm rp, /ahl realm rppvp or /ahl realm hardcore. Then type /reload. The scans are sent once it is answered.`,
    );
  }
  if (held.needAddon > 0) {
    parts.push(
      `${held.needAddon} scan(s) in the file cannot be sent. An older AHledger addon saved them, and since the game stopped naming the realm nothing says which auction house they are from. Update the addon to 0.15.2 or newer, log in, scan the auction house again and type /reload.`,
    );
  }
  return parts.length ? parts.join(' ') : null;
}

/** The scans in a saved file that can be placed on a market (see readSavedScans). */
export function scansFromSavedVariables(src: string): SavedScan[] {
  return readSavedScans(src).scans;
}

/** How a log line names where a scan is from: its realm, or its house when it has no name. */
export function scanPlaceLabel(scan: { realm: string; ruleset?: Ruleset }): string {
  if (scan.realm) return scan.realm;
  return scan.ruleset ? `${scan.ruleset} auction house (no realm name)` : 'unnamed realm';
}

const REGION_ALIASES: Record<string, Region> = { us: 'us', eu: 'eu', kr: 'kr', tw: 'tw', cn: 'cn' };

/**
 * Build an upload from a saved scan. Returns null when the scan cannot map onto a market. Beta
 * and PTR clients may record the region as "unknown"; `defaultRegion` fills that in.
 */
export function savedScanToUpload(
  scan: SavedScan,
  game: string,
  defaultRegion?: Region,
): UploadScan | null {
  const reported = REGION_ALIASES[scan.region.toLowerCase()] ?? defaultRegion;
  const faction = scan.faction.toLowerCase();
  if (!reported || (faction !== 'alliance' && faction !== 'horde')) return null;
  // A beta realm is a US realm whatever the client or the region setting said, and so is any
  // Forever realm scanned before its region's servers open.
  const region = marketRegionFor(game, reported, scan.realm, scan.ts * 1000);
  return {
    v: UPLOAD_VERSION,
    addon: scan.addon ?? 'unknown',
    game,
    region,
    realm: scan.realm,
    // Only a scan with no realm name says its ruleset: a name says it better, and a server
    // from before this field refuses nothing it already took.
    ...(scan.realm === '' && scan.ruleset
      ? { ruleset: scan.ruleset, rulesetSource: scan.rulesetSource ?? 'scan' }
      : {}),
    ...(scan.server !== undefined ? { server: scan.server } : {}),
    ...(scan.realm !== '' && scan.realmBy ? { realmBy: scan.realmBy } : {}),
    faction,
    observedAt: Math.floor(scan.ts),
    full: scan.full ?? true,
    build: scan.build,
    auctions: parseCompactAuctions(scan.data),
  };
}
