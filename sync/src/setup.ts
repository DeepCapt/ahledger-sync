/**
 * The setup checklist at the top of the window (0.2.34).
 *
 * Before it, a first run answered one problem at a time in a status box at the bottom of the
 * window: fix the key and it named the file, fix the file and it named the game, and pressing
 * Save and start changed nothing a player could see without scrolling. The checklist shows every
 * step at once, which are done, and the one thing to do for each that is not.
 *
 * Everything here is pure: the window keeps the steps and calls `setupHtml` to draw them.
 */

export type StepId = 'key' | 'file' | 'scan' | 'prices';
export type StepState = 'todo' | 'ok' | 'fail';

export interface Step {
  title: string;
  state: StepState;
  /** What to do, or what was done. Plain text. */
  text: string;
}

export type Steps = Record<StepId, Step>;

export const STEP_ORDER: readonly StepId[] = ['key', 'file', 'scan', 'prices'];

/** What the native side found on disk (`diagnose_install`). */
export interface InstallState {
  game: boolean;
  addon: boolean;
  saved: boolean;
}

export const TODO_TEXT: Record<StepId, string> = {
  key: 'Press Connect with ahledger.com below, then approve the code in the browser tab that opens.',
  file: 'Press Detect below. The file exists once the AHledger addon is installed and you have logged in to a character, then logged out or typed /reload.',
  scan: 'In the game, open the auction house and type /ahl scan. When the scan finishes, type /reload. Sync sends it within a few seconds.',
  prices: 'Sync does this by itself once steps 1 and 2 are done.',
};

export function initialSteps(): Steps {
  return {
    key: { title: 'Connect to ahledger.com', state: 'todo', text: TODO_TEXT.key },
    file: { title: "Find the addon's saved file", state: 'todo', text: TODO_TEXT.file },
    scan: { title: 'Upload a scan', state: 'todo', text: TODO_TEXT.scan },
    prices: { title: 'Write prices into the addon', state: 'todo', text: TODO_TEXT.prices },
  };
}

/** A copy of the steps with one changed. */
export function withStep(steps: Steps, id: StepId, state: StepState, text: string): Steps {
  return { ...steps, [id]: { ...steps[id], state, text } };
}

export interface SetupSummary {
  done: number;
  total: number;
  /** A step failed: something the player has to fix. */
  failed: boolean;
  headline: string;
}

export function setupSummary(steps: Steps): SetupSummary {
  const total = STEP_ORDER.length;
  const done = STEP_ORDER.filter((id) => steps[id].state === 'ok').length;
  const failed = STEP_ORDER.some((id) => steps[id].state === 'fail');
  if (done === total) {
    return { done, total, failed, headline: 'All set. AHledger sync is running.' };
  }
  // A failed step comes before one not yet started: it is what stops the rest.
  const next =
    STEP_ORDER.find((id) => steps[id].state === 'fail') ??
    STEP_ORDER.find((id) => steps[id].state !== 'ok')!;
  return {
    done,
    total,
    failed,
    headline: `${done} of ${total} steps done. Next: ${steps[next].title.toLowerCase()}.`,
  };
}

function escapeHtml(s: string): string {
  return s
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

const MARK: Record<StepState, string> = { ok: 'Done', todo: 'To do', fail: 'Needs fixing' };

/** The checklist as HTML. Every text is escaped here, so callers pass plain text. */
export function setupHtml(steps: Steps): string {
  const summary = setupSummary(steps);
  const cls = summary.done === summary.total ? 'ok' : summary.failed ? 'err' : '';
  const items = STEP_ORDER.map((id, i) => {
    const step = steps[id];
    return (
      `<li class="step ${step.state}">` +
      `<span class="mark" title="${MARK[step.state]}" aria-label="${MARK[step.state]}"></span>` +
      `<div><b>${i + 1}. ${escapeHtml(step.title)}</b>` +
      `<span class="what">${escapeHtml(step.text)}</span></div></li>`
    );
  }).join('');
  const list = `<ol class="steps">${items}</ol>`;
  const headline = `<p class="headline ${cls}">${escapeHtml(summary.headline)}</p>`;
  // All done: the steps fold away, so a player who is set up sees one line and not a list.
  return summary.done === summary.total
    ? `${headline}<details class="done"><summary>Show the steps</summary>${list}</details>`
    : headline + list;
}

/**
 * What to do when Detect finds no saved file, from what is on disk. Each answer is the one next
 * step, where the old message ("use Browse") left the player to work out which of three things
 * was missing.
 */
export function installAdvice(found: InstallState): string {
  if (!found.game)
    return 'World of Warcraft was not found in the usual folders. If it is installed somewhere else, press Browse, open your World of Warcraft folder, then the game client folder (_forever_ for WoW Forever), then WTF, Account, your account, SavedVariables, and pick AHledger.lua. The file is there once the AHledger addon is installed and you have logged in to a character and typed /reload.';
  if (!found.addon)
    return 'The game is installed, but the AHledger addon is not. Install it from CurseForge or from ahledger.com/addon, start the game, log in to a character, type /reload, then press Detect again. If the game you play is in another folder, press Browse and pick AHledger.lua there.';
  if (!found.saved)
    return 'The addon is installed, but the game has not saved its file yet. Start the game, log in to a character, type /reload (or log out), then press Detect again. If the game you play is in another folder, press Browse and pick AHledger.lua there.';
  return 'The saved file is there, but sync could not open it. Press Browse, pick AHledger.lua by hand, then press Save and start.';
}

/** The last two parts of a path, enough to recognise it in one line of the checklist. */
export function shortPath(path: string): string {
  const parts = path.split(/[\\/]/).filter(Boolean);
  // .../<client>/WTF/Account/<account>/SavedVariables/AHledger.lua: the client names the game.
  const wtf = parts.findIndex((p) => p.toLowerCase() === 'wtf');
  const client = wtf > 0 ? parts[wtf - 1] : null;
  const file = parts[parts.length - 1] ?? path;
  return client ? `${file} in ${client}` : file;
}
