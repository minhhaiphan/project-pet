import { atom, read, update } from 'claude-code'
import type { EngineInterface as Engine, Register } from 'claude-code'

import type { PetSession, PetUi, PlanWindow, SessionState, Snapshot } from '../types'

// ---------------------------------------------------------------------------
// Settings
// ---------------------------------------------------------------------------

const PANE = 'pet'
const PANE_TITLE = 'Pet dự án'
/** The desktop app's own session tools, as /mcp names that server. */
const MGMT = 'ccd_session_mgmt'
const TOOL = 'pet_status'
const DEFAULT_CHEAP_MODEL = 'claude-sonnet-5-5'
const HOME_KEY = 'home-session'
/** The home session stamps this each poll; when it goes quiet, a live session takes over. */
const HEARTBEAT_KEY = 'home-heartbeat'
const HOME_STALE_MS = 60_000
const PREFS_KEY = 'prefs'
/** How often the pet's home session refreshes the list; other sessions poll slower. */
const POLL_HOME_MS = 5_000
const POLL_AWAY_MS = 20_000
const PLAN_MS = 60_000
/** After a failed usage read, try again this soon instead of waiting a full PLAN_MS. */
const PLAN_RETRY_MS = 15_000
const DETAIL_MS = 60_000
/** Idle sessions older than this are left out of the list. */
const IDLE_HORIZON_MS = 24 * 60 * 60 * 1000
/** A session finished longer ago than this counts as idle, not "just finished". */
const RECENT_MS = 6 * 60 * 60 * 1000

type Mood = 'alert' | 'busy' | 'happy' | 'sleep'
type Prefs = { notify: boolean; cheapModel: string }

type RawSession = {
  sessionId: string
  title?: string
  label?: string
  cwd?: string
  state?: string
  live?: boolean
  isArchived?: boolean
  lastActivityAt?: string
  link?: string
  nestedUnder?: string
}
type RawDetail = { model?: string; effort?: string }
type RawUsage = {
  plan?: {
    status?: string
    note?: string
    windows?: { label: string; percentUsed: number; resetsIn?: string }[]
  }
  context?: { status?: string; percentUsed?: number }
}

// ---------------------------------------------------------------------------
// State a drawing reads (survives a reload), and module memory (does not)
// ---------------------------------------------------------------------------

const EMPTY: Snapshot = { sessions: [], plan: [], updatedAt: 0 }
const snapshot = atom({ plugin: 'project-pet', key: 'snapshot' } as const, EMPTY, {
  shape: 'snapshot-1',
})
const INITIAL_UI: PetUi = { showIdle: false, notify: true, cheapModel: DEFAULT_CHEAP_MODEL }
const uiState = atom({ plugin: 'project-pet', key: 'ui' } as const, INITIAL_UI, {
  shape: 'ui-1',
})

const details = new Map<string, { at: number; activity?: string; model?: string; effort?: string }>()
const contexts = new Map<string, { at: number; percent?: number }>()
const warnedModel = new Map<string, string>()
let lastStates: Map<string, SessionState> | undefined
let plan: { at: number; windows: PlanWindow[]; note?: string; selfContext?: number } = {
  at: 0,
  windows: [],
}
let isHome = false
let mySessionId = ''
let timer: { cancel: () => void } | undefined
let isPolling = false
let warnedSelfModel: string | undefined
let lastNotify = 'chưa gửi thông báo nào'
let statusPath: string | undefined
let statusNote = 'chưa ghi file trạng thái'

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

const STATES: readonly SessionState[] = ['needs_input', 'failed', 'working', 'unread', 'idle']

function toState(value?: string): SessionState {
  return STATES.find(s => s === value) ?? 'unknown'
}

/** An old unread finish is not news: show it with the idle ones. */
function settle(state: SessionState, activity: string | undefined, now: number): SessionState {
  const at = Date.parse(activity ?? '')

  return state === 'unread' && !Number.isNaN(at) && now - at > RECENT_MS ? 'idle' : state
}

export function isExpensive(model?: string): boolean {
  return !!model && /opus|fable/i.test(model)
}

export function prettyModel(model?: string): string {
  if (!model) return '?'
  const hit = /(opus|fable|sonnet|haiku)[-_ ]?(\d+)(?:[-_.](\d{1,2})(?!\d))?/i.exec(model)
  if (!hit) return model.replace(/^claude-/, '')
  const family = hit[1] ?? ''
  const name = family.charAt(0).toUpperCase() + family.slice(1).toLowerCase()

  return hit[3] ? `${name} ${hit[2]}.${hit[3]}` : `${name} ${hit[2]}`
}

function folderOf(cwd?: string): string {
  if (!cwd) return ''
  if (cwd.includes('/scratch-workspaces/')) return 'không thư mục'

  return cwd.split('/').filter(Boolean).at(-1) ?? cwd
}

function ago(iso: string | number | undefined, now: number): string {
  if (iso === undefined || iso === '' || iso === 0) return ''
  const at = typeof iso === 'number' ? iso : Date.parse(iso)
  if (Number.isNaN(at)) return ''
  const s = Math.max(0, Math.round((now - at) / 1000))
  if (s < 60) return `${s} giây trước`
  const m = Math.round(s / 60)
  if (m < 60) return `${m} phút trước`
  const h = Math.round(m / 60)
  if (h < 24) return `${h} giờ trước`

  return `${Math.round(h / 24)} ngày trước`
}

function errorText(err: unknown): string {
  return err instanceof Error ? err.message : String(err)
}

const NOT_DESKTOP =
  'Pet cần app Claude Desktop (tab Code): không gọi được công cụ quản lý session của app. ' +
  'Trong Claude Code chạy ở terminal, pet không đọc được danh sách session.'

async function callMgmt($: Engine, tool: string, args: Record<string, unknown> = {}): Promise<unknown> {
  let res: Awaited<ReturnType<Engine['mcp']['call']>>
  try {
    res = await $.mcp.call(MGMT, tool, args)
  } catch (err) {
    // The session tools exist only in the desktop app's Code tab.
    throw new Error(`${NOT_DESKTOP} (${errorText(err).slice(0, 120)})`)
  }
  const text = res.content.map(block => block.text ?? '').join('')
  if (res.isError) throw new Error(text || `${tool} thất bại`)
  try {
    return JSON.parse(text)
  } catch {
    return text
  }
}

async function setNotice($: Engine, notice: string | undefined): Promise<void> {
  await update($, uiState, u => ({ ...u, notice: notice?.slice(0, 600) }))
}

// ---------------------------------------------------------------------------
// What the pet makes of the sessions
// ---------------------------------------------------------------------------

export type Counts = {
  needs: number
  failed: number
  working: number
  unread: number
  idle: number
  expensive: number
}

export function countSessions(sessions: readonly PetSession[]): Counts {
  const c: Counts = { needs: 0, failed: 0, working: 0, unread: 0, idle: 0, expensive: 0 }
  for (const s of sessions) {
    if (s.state === 'needs_input') c.needs++
    else if (s.state === 'failed') c.failed++
    else if (s.state === 'working') c.working++
    else if (s.state === 'unread') c.unread++
    else c.idle++
    if (isExpensive(s.model) && s.state !== 'idle' && s.state !== 'unknown') c.expensive++
  }

  return c
}

export function moodOf(c: Counts): Mood {
  if (c.needs > 0 || c.failed > 0) return 'alert'
  if (c.working > 0) return 'busy'
  if (c.unread > 0) return 'happy'

  return 'sleep'
}

export function speech(c: Counts): string {
  const parts: string[] = []
  if (c.needs) parts.push(`${c.needs} dự án cần bạn`)
  if (c.failed) parts.push(`${c.failed} dự án lỗi`)
  if (c.working) parts.push(`${c.working} đang chạy`)
  if (c.unread) parts.push(`${c.unread} vừa xong`)
  if (parts.length === 0) return 'Mọi thứ yên ắng. Ngủ chút đây 💤'

  return parts.join(' · ')
}

const ICON: Record<SessionState, string> = {
  needs_input: '✋',
  failed: '❌',
  working: '⚙️',
  unread: '✅',
  idle: '💤',
  unknown: '•',
}

const FACE: Record<Mood, string> = { alert: '🙀', busy: '😼', happy: '😸', sleep: '😴' }

/** The pet itself: an original pixel critter, animated per mood (SMIL). */
export function petSvg(mood: Mood): string {
  const body = { alert: '#E07A5F', busy: '#E8955E', happy: '#F0A35E', sleep: '#C99A73' }[mood]
  const foot = { alert: '#B85C45', busy: '#C27445', happy: '#C9823F', sleep: '#A67C5B' }[mood]
  const ink = '#2B2420'
  const bob = {
    alert: '0 0;0 -4;0 0',
    busy: '0 0;0 -2;0 0',
    happy: '0 0;0 -3;0 0',
    sleep: '0 0;0 1;0 0',
  }[mood]
  const dur = { alert: '0.5s', busy: '0.7s', happy: '1.2s', sleep: '3s' }[mood]
  const blink =
    '<animate attributeName="height" values="6;6;1;6" keyTimes="0;0.9;0.95;1" dur="3.5s" repeatCount="indefinite"/>'
  const eyes =
    mood === 'sleep'
      ? `<rect x="17" y="28" width="7" height="2" fill="${ink}"/><rect x="34" y="28" width="7" height="2" fill="${ink}"/>`
      : mood === 'happy'
        ? `<path d="M17 30 l3.5 -4 l3.5 4" stroke="${ink}" stroke-width="2.2" fill="none"/><path d="M34 30 l3.5 -4 l3.5 4" stroke="${ink}" stroke-width="2.2" fill="none"/>`
        : `<rect x="18" y="24" width="5" height="6" fill="${ink}">${blink}</rect><rect x="35" y="24" width="5" height="6" fill="${ink}">${blink}</rect>`
  const mouth = {
    sleep: `<rect x="27" y="35" width="4" height="1.6" fill="${ink}"/>`,
    busy: `<rect x="27" y="34" width="4" height="3" rx="1" fill="${ink}"/>`,
    happy: `<path d="M24.5 33.5 q4.5 4.5 9 0" stroke="${ink}" stroke-width="2" fill="none"/>`,
    alert: `<rect x="26" y="33" width="6" height="5" rx="1.5" fill="${ink}"/>`,
  }[mood]
  const extra = {
    sleep:
      '<text x="56" y="22" font-size="10" font-family="monospace" fill="#8C84A8">z<animate attributeName="y" values="24;6" dur="2.6s" repeatCount="indefinite"/><animate attributeName="opacity" values="0;1;0" dur="2.6s" repeatCount="indefinite"/></text>' +
      '<text x="64" y="22" font-size="13" font-family="monospace" fill="#8C84A8">Z<animate attributeName="y" values="26;8" dur="2.6s" begin="1.3s" repeatCount="indefinite"/><animate attributeName="opacity" values="0;1;0" dur="2.6s" begin="1.3s" repeatCount="indefinite"/></text>',
    alert:
      '<g><circle cx="66" cy="14" r="9" fill="#D94F4F"/><rect x="64.5" y="7" width="3" height="9" fill="#fff"/><rect x="64.5" y="18" width="3" height="3" fill="#fff"/><animate attributeName="opacity" values="1;0.35;1" dur="0.9s" repeatCount="indefinite"/></g>',
    busy: [0, 1, 2]
      .map(
        i =>
          `<circle cx="${58 + i * 7}" cy="40" r="2.6" fill="#6B8AFD"><animate attributeName="opacity" values="0.2;1;0.2" dur="1s" begin="${i * 0.25}s" repeatCount="indefinite"/></circle>`,
      )
      .join(''),
    happy:
      '<path d="M64 6 l1.6 4.4 l4.4 1.6 l-4.4 1.6 l-1.6 4.4 l-1.6 -4.4 l-4.4 -1.6 l4.4 -1.6z" fill="#F5C542"><animate attributeName="opacity" values="1;0.2;1" dur="1.4s" repeatCount="indefinite"/></path>' +
      '<path d="M73 22 l1 2.8 l2.8 1 l-2.8 1 l-1 2.8 l-1 -2.8 l-2.8 -1 l2.8 -1z" fill="#F5C542"><animate attributeName="opacity" values="0.2;1;0.2" dur="1.4s" repeatCount="indefinite"/></path>',
  }[mood]

  return (
    `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 80 56" width="80" height="56">` +
    `<g><animateTransform attributeName="transform" type="translate" values="${bob}" dur="${dur}" repeatCount="indefinite"/>` +
    `<rect x="10" y="9" width="9" height="11" rx="2.5" fill="${body}"/>` +
    `<rect x="39" y="9" width="9" height="11" rx="2.5" fill="${body}"/>` +
    `<rect x="6" y="15" width="46" height="32" rx="12" fill="${body}"/>` +
    `<rect x="16" y="31" width="26" height="13" rx="6.5" fill="#F6D7B0" opacity="0.65"/>` +
    `<circle cx="14" cy="34" r="2.6" fill="#F28B82" opacity="0.75"/>` +
    `<circle cx="44" cy="34" r="2.6" fill="#F28B82" opacity="0.75"/>` +
    eyes +
    mouth +
    `<rect x="13" y="44" width="10" height="7" rx="3.5" fill="${foot}"/>` +
    `<rect x="35" y="44" width="10" height="7" rx="3.5" fill="${foot}"/>` +
    `</g>` +
    extra +
    `</svg>`
  )
}

/** Plain-text report, for the pet session's model (the pet_status tool). */
export function describe(snap: Snapshot, now: number): string {
  const lines: string[] = []
  if (snap.updatedAt === 0) return 'Pet chưa lấy được dữ liệu lần nào.'
  lines.push(`Cập nhật ${ago(snap.updatedAt, now)}.`)
  if (snap.error) lines.push(`Lỗi lần cập nhật cuối: ${snap.error}`)
  if (snap.self?.model) {
    lines.push(
      `Session của pet: ${prettyModel(snap.self.model)}${isExpensive(snap.self.model) ? ' (tốn token)' : ''}.`,
    )
  }
  if (snap.plan.length > 0) {
    lines.push('Hạn mức:')
    for (const w of snap.plan) {
      lines.push(`- ${w.label}: ${w.percentUsed}%${w.resetsIn ? `, reset sau ${w.resetsIn}` : ''}`)
    }
  }
  if (snap.planNote) lines.push(`Hạn mức: ${snap.planNote}`)
  lines.push(`Thông báo gần nhất: ${lastNotify}`)
  lines.push(`File cho pet trên desktop: ${statusNote}`)
  const groups: [string, (s: PetSession) => boolean][] = [
    ['Cần bạn', s => s.state === 'needs_input' || s.state === 'failed'],
    ['Đang chạy', s => s.state === 'working'],
    ['Vừa xong, chưa đọc', s => s.state === 'unread'],
    ['Đang rảnh', s => s.state === 'idle' || s.state === 'unknown'],
  ]
  for (const [name, test] of groups) {
    const rows = snap.sessions.filter(test)
    if (rows.length === 0) continue
    lines.push(`${name} (${rows.length}):`)
    for (const s of rows) {
      const bits = [
        s.state,
        s.folder,
        s.model ? `${prettyModel(s.model)}${isExpensive(s.model) ? ' TỐN TOKEN' : ''}` : '',
        s.effort ? `effort ${s.effort}` : '',
        s.contextPercent !== undefined ? `context ${s.contextPercent}%` : '',
        ago(s.lastActivityAt, now),
      ].filter(Boolean)
      lines.push(`- "${s.title}" [${s.id}] ${bits.join(', ')}`)
    }
  }

  return lines.join('\n')
}

// ---------------------------------------------------------------------------
// Fetching
// ---------------------------------------------------------------------------

async function poll($: Engine, options: { force?: boolean } = {}): Promise<void> {
  if (isPolling) return
  isPolling = true
  try {
    const now = Date.now()
    const raw = await callMgmt($, 'list_sessions', { limit: 40 })
    if (!Array.isArray(raw)) throw new Error(`list_sessions trả về: ${String(raw).slice(0, 200)}`)
    const relevant = (raw as RawSession[]).filter(
      s =>
        !s.isArchived &&
        (s.state === 'needs_input' ||
          s.state === 'working' ||
          s.state === 'failed' ||
          s.live === true ||
          now - Date.parse(s.lastActivityAt ?? '') < IDLE_HORIZON_MS),
    )

    if (isHome) {
      const stale = (at: number | undefined) => options.force === true || now - (at ?? 0) > DETAIL_MS
      const needDetail = relevant
        .filter(s => {
          const d = details.get(s.sessionId)

          return !d || stale(d.at) || (d.activity !== s.lastActivityAt && now - d.at > 10_000)
        })
        .slice(0, 10)
      const needContext = relevant
        .filter(s => s.state === 'working' || s.state === 'needs_input')
        .filter(s => stale(contexts.get(s.sessionId)?.at))
        .slice(0, 6)

      await Promise.all([
        ...needDetail.map(async s => {
          try {
            const d = (await callMgmt($, 'get_session', { session_id: s.sessionId })) as RawDetail
            details.set(s.sessionId, { at: now, activity: s.lastActivityAt, model: d.model, effort: d.effort })
          } catch {
            details.set(s.sessionId, { at: now, activity: s.lastActivityAt })
          }
        }),
        ...needContext.map(async s => {
          try {
            const u = (await callMgmt($, 'get_usage', { session_id: s.sessionId })) as RawUsage
            contexts.set(s.sessionId, {
              at: now,
              percent: u.context?.status === 'ok' ? u.context.percentUsed : undefined,
            })
          } catch {
            contexts.set(s.sessionId, { at: now })
          }
        }),
        (async () => {
          if (!stale(plan.at)) return
          try {
            const u = (await callMgmt($, 'get_usage', {})) as RawUsage
            const windows = (u.plan?.windows ?? []).map(w => ({
              label: w.label,
              percentUsed: w.percentUsed,
              resetsIn: w.resetsIn,
            }))
            const selfContext = u.context?.status === 'ok' ? u.context.percentUsed : plan.selfContext
            if (windows.length > 0) {
              plan = { at: now, windows, note: u.plan?.status === 'ok' ? undefined : (u.plan?.note ?? u.plan?.status), selfContext }
            } else {
              // A failed read keeps the last numbers on screen and tries again sooner.
              plan = { ...plan, at: now - PLAN_MS + PLAN_RETRY_MS, selfContext, note: plan.windows.length > 0 ? undefined : (u.plan?.note ?? u.plan?.status) }
            }
          } catch (err) {
            plan = { ...plan, at: now - PLAN_MS + PLAN_RETRY_MS, note: plan.windows.length > 0 ? undefined : `Không đọc được hạn mức: ${errorText(err)}` }
          }
        })(),
      ])
    }

    const sessions: PetSession[] = relevant.map(s => {
      const d = details.get(s.sessionId)

      return {
        id: s.sessionId,
        title: s.title || 'Không tên',
        label: s.label,
        folder: folderOf(s.cwd),
        state: settle(toState(s.state), s.lastActivityAt, now),
        isLive: s.live === true,
        lastActivityAt: s.lastActivityAt ?? '',
        link: s.link,
        model: d?.model,
        effort: d?.effort,
        contextPercent: contexts.get(s.sessionId)?.percent,
        isNested: !!s.nestedUnder,
      }
    })
    const selfModel = await $.session.model().catch(() => undefined)
    const next: Snapshot = {
      sessions,
      plan: plan.windows,
      planNote: plan.note,
      self: { model: selfModel, contextPercent: plan.selfContext },
      updatedAt: now,
    }
    await update($, snapshot, () => next)
    if (isHome) {
      await writeStatus($, next)
      await announce($, sessions)
    }
  } catch (err) {
    const error = errorText(err)
    const failed = await update($, snapshot, s => ({ ...s, updatedAt: Date.now(), error }))
    if (isHome) await writeStatus($, failed)
  } finally {
    isPolling = false
  }
}

/**
 * The file the desktop pet app reads: written beside the configuration,
 * whole each time (a temporary name, then one rename), by the home session alone.
 */
/** The app's own link to the home session (its id there differs from the engine's). */
let homeLink: string | undefined

const AGENTS_MS = 3_000
const AGENTS_BEAT_MS = 30_000
let agentTimer: { cancel: () => void } | undefined
/** The agent list last written; undefined after a reload, when a file may linger. */
let agentsWritten: string | undefined
let agentsAt = 0
let petDirPath: string | undefined
let mySession: { id: string; title: string; link?: string } | undefined

async function petDir($: Engine): Promise<string | undefined> {
  const info = await $.session.info()
  const fromTranscript = info.transcriptPath.includes('/projects/')
    ? info.transcriptPath.slice(0, info.transcriptPath.indexOf('/projects/'))
    : undefined
  const configRoot = info.configRoot ?? fromTranscript
  return configRoot ? `${configRoot}/project-pet` : undefined
}

/**
 * Every session that loads the pet publishes its own running subagents to
 * <config>/project-pet/agents/<session>.json, so the desktop pet can draw them.
 */
async function publishAgents($: Engine): Promise<void> {
  petDirPath ??= await petDir($)
  if (!petDirPath || !mySessionId) return
  const path = `${petDirPath}/agents/${mySessionId}.json`
  const running = (await $.agent.list())
    .filter(a => a.status === 'running' || a.status === 'pending' || a.status === 'waiting')
    .map(a => ({ id: a.id, type: a.type, description: a.description, status: a.status }))
  const key = JSON.stringify(running)
  const now = Date.now()
  if (running.length === 0) {
    if (agentsWritten !== '') {
      await $.fs.remove(path).catch(() => undefined)
      agentsWritten = ''
    }
    return
  }
  if (key === agentsWritten && now - agentsAt < AGENTS_BEAT_MS) return
  if (mySession === undefined || now - agentsAt >= AGENTS_BEAT_MS) {
    const me = (await callMgmt($, 'get_session', { session_id: 'self' }).catch(() => undefined)) as
      | { sessionId?: string; title?: string; link?: string }
      | undefined
    if (typeof me?.sessionId === 'string') mySession = { id: me.sessionId, title: me.title ?? '', link: me.link }
  }
  await $.fs.write(path, JSON.stringify({ updatedAt: new Date(now).toISOString(), session: mySession, agents: running }))
  agentsWritten = key
  agentsAt = now
}

async function writeStatus($: Engine, snap: Snapshot): Promise<void> {
  try {
    if (homeLink === undefined) {
      const me = (await callMgmt($, 'get_session', { session_id: 'self' }).catch(() => undefined)) as { link?: string } | undefined
      homeLink = typeof me?.link === 'string' ? me.link : undefined
    }
    if (statusPath === undefined) {
      const info = await $.session.info()
      // Transcripts live under <config>/projects/…, so that names the folder too.
      const fromTranscript = info.transcriptPath.includes('/projects/')
        ? info.transcriptPath.slice(0, info.transcriptPath.indexOf('/projects/'))
        : undefined
      const configRoot = info.configRoot ?? fromTranscript
      if (!configRoot) {
        statusNote = 'không biết thư mục cấu hình để ghi file trạng thái'
        return
      }
      statusPath = `${configRoot}/project-pet/status.json`
    }
    const c = countSessions(snap.sessions)
    const status = {
      home: homeLink === undefined ? undefined : { id: mySessionId, link: homeLink },
      version: 1,
      updatedAt: snap.updatedAt,
      mood: moodOf(c),
      speech: speech(c),
      counts: c,
      error: snap.error,
      plan: snap.plan,
      planNote: snap.planNote,
      self: snap.self?.model
        ? { model: prettyModel(snap.self.model), isExpensive: isExpensive(snap.self.model) }
        : undefined,
      sessions: snap.sessions.map(s => ({
        id: s.id,
        title: s.title,
        folder: s.folder,
        state: s.state,
        model: s.model ? prettyModel(s.model) : undefined,
        isExpensive: isExpensive(s.model),
        effort: s.effort,
        contextPercent: s.contextPercent,
        link: s.link,
        lastActivityAt: s.lastActivityAt,
        isNested: s.isNested,
      })),
    }
    await $.fs.write(`${statusPath}.tmp`, JSON.stringify(status))
    await $.fs.rename(`${statusPath}.tmp`, statusPath)
    statusNote = `đã ghi ${statusPath}`
  } catch (err) {
    statusNote = `không ghi được file trạng thái: ${errorText(err)}`
  }
}

/** Tells the person what changed since the last poll: a toast, and a native notification. */
async function announce($: Engine, sessions: readonly PetSession[]): Promise<void> {
  const prev = lastStates
  lastStates = new Map(sessions.map(s => [s.id, s.state]))
  if (!prev) {
    // First look after a load: remember what is there, say nothing.
    for (const s of sessions) if (s.model) warnedModel.set(s.id, s.model)

    return
  }
  const lines: string[] = []
  for (const s of sessions) {
    const was = prev.get(s.id)
    if (was !== undefined && s.state !== was) {
      if (s.state === 'needs_input') lines.push(`✋ Cần bạn: ${s.title}`)
      else if (s.state === 'failed') lines.push(`❌ Lỗi: ${s.title}`)
      else if (was === 'working' && (s.state === 'unread' || s.state === 'idle')) lines.push(`✅ Xong: ${s.title}`)
    }
    if (s.state === 'working' && s.model && isExpensive(s.model) && warnedModel.get(s.id) !== s.model) {
      warnedModel.set(s.id, s.model)
      lines.push(`💸 ${s.title} đang chạy ${prettyModel(s.model)}, tốn token`)
    }
  }
  if (lines.length === 0) return
  for (const line of lines) $.ui.toast(line, { timeoutMs: 7000 })
  const { notify } = await read($, uiState)
  if (!notify) return
  try {
    const sent = await $.ui.notify(lines.join('\n'), { title: PANE_TITLE })
    lastNotify = sent.isSent ? `đã gửi (${lines.length} dòng)` : `không gửi được: ${sent.reason}`
  } catch (err) {
    lastNotify = `không gửi được: ${errorText(err)}`
  }
}

// ---------------------------------------------------------------------------
// Actions from the pane
// ---------------------------------------------------------------------------

async function switchModel($: Engine, target: { id: string; title: string; label?: string }, model: string) {
  await setNotice($, `Đang xin đổi “${target.title}” sang ${prettyModel(model)}… App có thể hỏi bạn xác nhận.`)
  try {
    const result = await callMgmt($, 'set_session_model', {
      session_id: target.id,
      model,
      ...(target.label ? { session: target.label } : {}),
    })
    details.delete(target.id)
    await setNotice($, `Đổi model “${target.title}”: ${typeof result === 'string' ? result : JSON.stringify(result)}`)
    void poll($, { force: true })
  } catch (err) {
    await setNotice($, `Không đổi được model “${target.title}”: ${errorText(err)}`)
  }
}

async function sendMessage($: Engine, targetId: string, title: string, text: string) {
  const message = text.trim()
  if (!message) return
  await update($, uiState, u => ({ ...u, composer: undefined, notice: `Đang gửi tới “${title}”…` }))
  try {
    const result = await callMgmt($, 'send_message', { session_id: targetId, message })
    await setNotice($, `Gửi tới “${title}”: ${typeof result === 'string' ? result : JSON.stringify(result)}`)
  } catch (err) {
    await setNotice($, `Không gửi được tới “${title}”: ${errorText(err)}`)
  }
}

async function newSession($: Engine, text: string) {
  const task = text.trim()
  if (!task) return
  await update($, uiState, u => ({
    ...u,
    composer: undefined,
    notice: 'Đã nhờ pet tạo phiên mới; xem trả lời trong khung chat của session này.',
  }))
  await $.prompt.submit({
    text: `Tạo một session mới cho việc sau (dùng start_session, initiation user_asked; nếu tôi có ghi thư mục thì chạy ở thư mục đó), rồi báo lại ngắn gọn: ${task}`,
    asUser: true,
    consent: 'Bạn gõ yêu cầu tạo phiên mới trong khung Pet dự án',
  })
}

async function loadPrefs($: Engine): Promise<Prefs> {
  const stored = (await $.store.get(PREFS_KEY).catch(() => undefined)) as Partial<Prefs> | undefined

  return {
    notify: typeof stored?.notify === 'boolean' ? stored.notify : true,
    cheapModel: typeof stored?.cheapModel === 'string' ? stored.cheapModel : DEFAULT_CHEAP_MODEL,
  }
}

async function savePrefs($: Engine, change: Partial<Prefs>) {
  const prefs = { ...(await loadPrefs($)), ...change }
  await $.store.set(PREFS_KEY, prefs)
  await update($, uiState, u => ({ ...u, ...prefs }))
}

/** The first session to load the pet becomes its home: the pane opens there and it notifies. */
/** (Re)starts the poll timer at the pace this session's role calls for. */
function schedule($: Engine): void {
  timer?.cancel()
  timer = $.clock.every(isHome ? POLL_HOME_MS : POLL_AWAY_MS, () => {
    void tick($)
  })
}

async function beat($: Engine): Promise<void> {
  await $.store.set(HEARTBEAT_KEY, { id: mySessionId, at: Date.now() })
}

/** One period: keep the home's heartbeat, step down or take over, then poll. */
type InboxRequest = { kind?: string; text?: string; sessionId?: string; title?: string }

/**
 * Carries out what the desktop app asked for: it writes one JSON file per request into
 * <config>/project-pet/inbox/, and the home session handles and removes each one.
 */
async function drainInbox($: Engine): Promise<void> {
  if (!isHome || statusPath === undefined) return
  const dir = statusPath.replace(/status\.json$/, 'inbox')
  const entries = await $.fs.list(dir).catch(() => [])
  for (const entry of entries.filter(e => e.kind === 'file' && e.name.endsWith('.json')).sort((a, b) => a.mtimeMs - b.mtimeMs)) {
    const path = `${dir}/${entry.name}`
    let request: InboxRequest = {}
    try {
      request = JSON.parse(await $.fs.read(path)) as InboxRequest
    } catch {
      // Caught mid-write: the next tick reads it whole.
      if (Date.now() - entry.mtimeMs < 10_000) continue
    }
    await $.fs.remove(path).catch(() => undefined)
    const text = (request.text ?? '').trim()
    if (!text) continue
    if (request.kind === 'chat') {
      await $.prompt.submit({ text, asUser: true, consent: 'Bạn gõ tin nhắn cho pet trong app Pet dự án trên desktop' })
    } else if (request.kind === 'new') {
      await newSession($, text)
    } else if (request.kind === 'message' && request.sessionId) {
      await sendMessage($, request.sessionId, request.title ?? 'session', text)
    }
  }
}

async function tick($: Engine): Promise<void> {
  try {
    const home = await $.store.get(HOME_KEY, { isVersioned: true })
    if (isHome && home.value !== mySessionId) {
      // Someone typed /pet home elsewhere.
      isHome = false
      schedule($)
    } else if (isHome) {
      await beat($)
    } else {
      const last = (await $.store.get(HEARTBEAT_KEY)) as { at?: number } | undefined
      if (typeof last?.at !== 'number' || Date.now() - last.at > HOME_STALE_MS) {
        const claimed = await $.store.set(HOME_KEY, mySessionId, { ifVersion: home.version })
        if (claimed.isSet) {
          isHome = true
          lastStates = undefined
          await beat($)
          schedule($)
        }
      }
    }
  } catch {
    // The store is shared by every session; a lost race just waits for the next tick.
  }
  await poll($)
  await drainInbox($).catch(() => undefined)
}

async function claimHome($: Engine, id: string, force = false): Promise<boolean> {
  if (force) {
    await $.store.set(HOME_KEY, id)

    return true
  }
  const current = await $.store.get(HOME_KEY, { isVersioned: true })
  if (current.value === id) return true
  if (current.value === undefined) {
    const result = await $.store.set(HOME_KEY, id, { ifVersion: 0 })

    return result.isSet
  }

  return false
}

// ---------------------------------------------------------------------------
// The mod
// ---------------------------------------------------------------------------

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    mySessionId = await $.session.id()
    isHome = await claimHome($, mySessionId).catch(() => false)
    agentTimer?.cancel()
    agentTimer = $.clock.every(AGENTS_MS, () => {
      void publishAgents($).catch(() => undefined)
    })

    await $.command.register({
      name: 'pet',
      description: 'Mở khung Pet dự án; "/pet home" đặt session này làm nhà của pet',
    })
    await $.tool.register({
      name: TOOL,
      description:
        'Trạng thái mọi session Claude Code đang mở mà pet theo dõi: cần input, lỗi, đang chạy, vừa xong, rảnh; model và effort từng session (Opus/Fable là loại tốn token), context đã dùng, và hạn mức usage của tài khoản. Không tốn lệnh gọi nào khác.',
      inputSchema: { type: 'object', properties: {} },
      isReadOnly: true,
      // Only the pet's home keeps it in the prompt; elsewhere it waits behind ToolSearch.
      isDeferred: !isHome,
      whenToUse:
        'Khi người dùng hỏi dự án/session nào đang chạy, xong, cần họ, đang dùng model gì, hoặc usage còn bao nhiêu.',
    })

    const prefs = await loadPrefs($)
    await update($, uiState, u => ({ ...u, ...prefs }))
    if (isHome) void $.ui.open({ id: PANE, title: PANE_TITLE })

    if (isHome) await beat($).catch(() => undefined)
    void poll($, { force: true })
    schedule($)

    return next(e)
  })

  on('command.run', { command: 'pet' }, async ($, e) => {
    if (e.args.trim() === 'home') {
      isHome = await claimHome($, mySessionId || (await $.session.id()), true)
      await beat($)
      schedule($)
      void poll($, { force: true })
    }
    await $.ui.open({ id: PANE, title: PANE_TITLE })

    return {
      text: isHome
        ? 'Khung Pet dự án đã mở. Session này là nhà của pet: nó cập nhật mỗi 5 giây và gửi thông báo.'
        : 'Khung Pet dự án đã mở. Gõ "/pet home" để pet ở hẳn session này.',
    }
  })

  on('tool.run', { tool: 'mcp__project-pet__pet_status' }, async $ => {
    const snap = await read($, snapshot)

    return { result: describe(snap, Date.now()) }
  }).catch(() => ({ deny: 'Pet chưa đọc được dữ liệu, thử lại sau vài giây.' }))

  // Reminder in the session itself: an expensive model, once per model.
  on('prompt.submit', async ($, e, next) => {
    try {
      const model = await $.session.model()
      if (isExpensive(model) && warnedSelfModel !== model) {
        warnedSelfModel = model
        $.ui.toast(
          `💸 Session này đang dùng ${prettyModel(model)}, loại tốn token. Việc nhẹ thì đổi sang Sonnet hoặc Haiku ở ô chọn model.`,
          { timeoutMs: 10_000 },
        )
      }
    } catch {
      // Reading the model is a nicety; never block a prompt over it.
    }

    return next(e)
  }).catch(($, e, next) => next(e))

  // The little pet beside the prompt, in every session that loads the mod.
  on('ui.render', { component: 'BesidePrompt' }, async ($, e, next) => {
    const snap = await read($, snapshot)
    if (snap.updatedAt === 0 || e.props.maxColumns < 8) return next(e)
    const c = countSessions(snap.sessions)
    const { Text } = $.ui.resolve(e)
    const bits = [
      c.needs + c.failed ? `✋${c.needs + c.failed}` : '',
      c.working ? `⚙${c.working}` : '',
      c.unread ? `✓${c.unread}` : '',
    ]
      .filter(Boolean)
      .join(' ')

    return (
      <Text>
        {FACE[moodOf(c)]}
        {bits ? ` ${bits}` : ''}
      </Text>
    )
  })

  on('ui.render', { component: 'Pane', requestId: PANE }, async ($, e) => {
    const table = $.ui.resolve(e)
    const { Box, Text, Button, Input, Link, Progress } = table
    const Svg = e.surface !== 'terminal' && 'Svg' in table ? table.Svg : undefined
    const snap = await read($, snapshot)
    const ui = await read($, uiState)
    const now = Date.now()
    const c = countSessions(snap.sessions)
    const mood = moodOf(c)
    const isWidget = e.props.placement === 'widget'

    const pet = Svg ? (
      <Svg source={petSvg(mood)} alt={`Pet: ${speech(c)}`} width={isWidget ? 56 : 80} height={isWidget ? 40 : 56} isInteractive />
    ) : (
      <Text>{FACE[mood]}</Text>
    )

    const header = (
      <Box flexDirection="row" gap={1} alignItems="center">
        {pet}
        <Box flexDirection="column" flexShrink={1}>
          <Text weight="semibold">{snap.updatedAt === 0 ? 'Đang đánh thức pet…' : speech(c)}</Text>
          {snap.updatedAt > 0 && (
            <Text dimColor size="footnote">
              {c.expensive > 0 ? `💸 ${c.expensive} dự án đang chạy model tốn token · ` : ''}cập nhật {ago(snap.updatedAt, now)}
            </Text>
          )}
        </Box>
      </Box>
    )

    if (isWidget) return header

    const cheap = ui.cheapModel
    const row = (s: PetSession) => {
      const pricey = isExpensive(s.model)
      const meta = [s.folder, ago(s.lastActivityAt, now)].filter(Boolean).join(' · ')

      return (
        <Box key={`row-${s.id}`} flexDirection="column">
          <Box flexDirection="row" gap={1} alignItems="center">
            <Text>
              {s.isNested ? '↳ ' : ''}
              {ICON[s.state]}
            </Text>
            {s.link ? <Link href={s.link} label={s.title} /> : <Text weight="medium">{s.title}</Text>}
          </Box>
          <Box flexDirection="row" gap={1} flexWrap="wrap" alignItems="center" paddingLeft={3}>
            {meta !== '' && (
              <Text dimColor size="footnote">
                {meta}
              </Text>
            )}
            {s.model !== undefined && (
              <Text size="footnote" color={pricey ? 'warning' : 'success'}>
                {pricey ? '💸 ' : ''}
                {prettyModel(s.model)}
                {s.effort ? ` · ${s.effort}` : ''}
              </Text>
            )}
            {s.contextPercent !== undefined && (
              <Text size="footnote" dimColor>
                context {s.contextPercent}%
              </Text>
            )}
            {pricey && (
              <Button
                key={`cheap-${s.id}`}
                label={`→ ${prettyModel(cheap)}`}
                onPress={() => {
                  void switchModel($, s, cheap)
                }}
              />
            )}
            <Button
              key={`msg-${s.id}`}
              label="Nhắn"
              dimColor
              onPress={() =>
                update($, uiState, u => ({
                  ...u,
                  composer: { kind: 'message' as const, targetId: s.id, targetTitle: s.title },
                }))
              }
            />
          </Box>
        </Box>
      )
    }

    const section = (title: string, rows: PetSession[]) =>
      rows.length > 0 && (
        <Box key={`sec-${title}`} flexDirection="column" gap={1}>
          <Text weight="semibold">
            {title} ({rows.length})
          </Text>
          {rows.map(row)}
        </Box>
      )

    const needs = snap.sessions.filter(s => s.state === 'needs_input' || s.state === 'failed')
    const working = snap.sessions.filter(s => s.state === 'working')
    const unread = snap.sessions.filter(s => s.state === 'unread')
    const idle = snap.sessions.filter(s => s.state === 'idle' || s.state === 'unknown')

    const usage = (snap.plan.length > 0 || snap.planNote !== undefined) && (
      <Box flexDirection="column" gap={1}>
        <Text weight="semibold">Hạn mức usage</Text>
        {snap.plan.map(w => (
          <Progress
            label={w.label}
            value={Math.min(100, Math.max(0, w.percentUsed))}
            max={100}
            valueText={`${w.percentUsed}%${w.resetsIn ? ` · reset sau ${w.resetsIn}` : ''}`}
            color={w.percentUsed >= 80 ? 'error' : w.percentUsed >= 50 ? 'warning' : 'success'}
          />
        ))}
        {snap.planNote !== undefined && <Text dimColor>{snap.planNote}</Text>}
      </Box>
    )

    const selfModel = snap.self?.model
    const selfRow = selfModel !== undefined && (
      <Box flexDirection="row" gap={1} flexWrap="wrap" alignItems="center">
        <Text size="footnote" color={isExpensive(selfModel) ? 'warning' : 'success'}>
          Pet (session này): {isExpensive(selfModel) ? '💸 ' : ''}
          {prettyModel(selfModel)}
          {snap.self?.contextPercent !== undefined ? ` · context ${snap.self.contextPercent}%` : ''}
        </Text>
        {isExpensive(selfModel) && (
          <Button
            key="cheap-self"
            label={`Chat với pet bằng ${prettyModel(cheap)} cho rẻ`}
            onPress={() => {
              void switchModel($, { id: 'self', title: 'Pet' }, cheap)
            }}
          />
        )}
      </Box>
    )

    const composer = ui.composer
    const composerBox =
      composer?.kind === 'message' ? (
        <Box flexDirection="column" gap={1}>
          <Input
            key={`composer-msg-${composer.targetId}`}
            label={`Nhắn tới “${composer.targetTitle}”`}
            placeholder="Ví dụ: chạy lại test rồi báo mình"
            submitLabel="Gửi"
            autoFocus
            onSubmit={value => {
              void sendMessage($, composer.targetId, composer.targetTitle, value)
            }}
          />
          <Button key="composer-cancel" label="Huỷ" dimColor onPress={() => update($, uiState, u => ({ ...u, composer: undefined }))} />
        </Box>
      ) : composer?.kind === 'new' ? (
        <Box flexDirection="column" gap={1}>
          <Input
            key="composer-new"
            label="Phiên mới: mô tả việc, ghi kèm thư mục dự án nếu có"
            placeholder="Ví dụ: sửa lỗi đăng nhập trong ~/code/my-app"
            submitLabel="Tạo"
            rows={2}
            autoFocus
            onSubmit={value => {
              void newSession($, value)
            }}
          />
          <Button key="composer-cancel" label="Huỷ" dimColor onPress={() => update($, uiState, u => ({ ...u, composer: undefined }))} />
        </Box>
      ) : undefined

    return (
      <Box flexDirection="column" gap={2}>
        {header}
        {snap.error !== undefined && (
          <Text color="error">
            Pet không đọc được danh sách session: {snap.error}
          </Text>
        )}
        {ui.notice !== undefined && (
          <Box flexDirection="row" gap={1} alignItems="center" flexWrap="wrap">
            <Text dimColor>{ui.notice}</Text>
            <Button key="notice-close" label="Ẩn" dimColor onPress={() => setNotice($, undefined)} />
          </Box>
        )}
        <Box flexDirection="row" gap={1} flexWrap="wrap">
          <Button
            key="new-session"
            label="＋ Phiên mới"
            variant="primary"
            onPress={() => update($, uiState, u => ({ ...u, composer: { kind: 'new' as const } }))}
          />
          <Button
            key="toggle-notify"
            label={ui.notify ? '🔔 Thông báo: bật' : '🔕 Thông báo: tắt'}
            onPress={() => savePrefs($, { notify: !ui.notify })}
          />
          <Button key="refresh" label="↻ Làm mới" dimColor onPress={() => poll($, { force: true })} />
        </Box>
        {composerBox}
        {usage}
        {selfRow}
        {section('Cần bạn', needs)}
        {section('Đang chạy', working)}
        {section('Vừa xong', unread)}
        {idle.length > 0 && (
          <Box flexDirection="column" gap={1}>
            <Button
              key="toggle-idle"
              label={ui.showIdle ? `Ẩn ${idle.length} dự án đang rảnh` : `Hiện ${idle.length} dự án đang rảnh`}
              dimColor
              onPress={() => update($, uiState, u => ({ ...u, showIdle: !u.showIdle }))}
            />
            {ui.showIdle && idle.slice(0, 20).map(row)}
          </Box>
        )}
        {snap.updatedAt > 0 && snap.sessions.length === 0 && snap.error === undefined && (
          <Text dimColor>Chưa có session nào khác đang mở.</Text>
        )}
      </Box>
    )
  })
}
