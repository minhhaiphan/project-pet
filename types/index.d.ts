export type SessionState =
  | 'needs_input'
  | 'failed'
  | 'working'
  | 'unread'
  | 'idle'
  | 'unknown'

export type PetSession = {
  id: string
  title: string
  label?: string
  folder: string
  state: SessionState
  isLive: boolean
  lastActivityAt: string
  link?: string
  model?: string
  effort?: string
  contextPercent?: number
  isNested: boolean
}

export type PlanWindow = { label: string; percentUsed: number; resetsIn?: string }

export type Snapshot = {
  sessions: PetSession[]
  plan: PlanWindow[]
  planNote?: string
  self?: { model?: string; contextPercent?: number }
  updatedAt: number
  error?: string
}

export type Composer =
  | { kind: 'message'; targetId: string; targetTitle: string }
  | { kind: 'new' }

export type PetUi = {
  showIdle: boolean
  notify: boolean
  cheapModel: string
  /** The saved language preference; absent in state saved before the setting existed. */
  language?: 'auto' | 'vi' | 'en'
  composer?: Composer
  notice?: string
}

declare module 'claude-code' {
  interface PluginState {
    'project-pet': { snapshot: Shaped<Snapshot>; ui: Shaped<PetUi> }
  }
}
