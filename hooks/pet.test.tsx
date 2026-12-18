import { expect, mock, test } from 'claude-code/testing'

import type { PetUi, Snapshot } from '../types'
import { countSessions, moodOf, prettyModel, speech } from './register'

const PANE = {
  plugin: 'project-pet',
  component: 'Pane',
  requestId: 'pet',
  props: {
    title: 'Pet dự án',
    isFocused: false,
    bodyColumns: 60,
    placement: 'dock',
    scroll: { offset: 0, bodyRows: 40 },
    view: {},
  },
} as const

const NOW = Date.parse('2026-12-15T05:00:00Z')

const SNAP: Snapshot = {
  updatedAt: NOW - 3000,
  plan: [{ label: '5-hour limit', percentUsed: 23, resetsIn: '1h 9m' }],
  self: { model: 'claude-opus-5-5' },
  sessions: [
    {
      id: 'local_a',
      title: 'Ứng dụng ghi chú',
      folder: 'notes-app',
      state: 'working',
      isLive: true,
      lastActivityAt: new Date(NOW - 60_000).toISOString(),
      link: 'claude://claude.ai/epitaxy/local_a',
      model: 'claude-opus-5-5',
      effort: 'xhigh',
      isNested: false,
    },
    {
      id: 'local_b',
      title: 'Báo cáo tháng',
      folder: 'reports',
      state: 'needs_input',
      isLive: true,
      lastActivityAt: new Date(NOW - 120_000).toISOString(),
      model: 'claude-sonnet-5-5',
      isNested: false,
    },
    {
      id: 'local_c',
      title: 'Trang giới thiệu',
      folder: 'landing-page',
      state: 'idle',
      isLive: true,
      lastActivityAt: new Date(NOW - 3_600_000).toISOString(),
      isNested: false,
    },
  ],
}

const UI: PetUi = { showIdle: false, notify: true, cheapModel: 'claude-sonnet-5-5' }

test('model names read as people say them', () => {
  expect(prettyModel('claude-opus-5-5')).toBe('Opus 5.5')
  expect(prettyModel('claude-fable-5-2')).toBe('Fable 5.2')
  expect(prettyModel('claude-sonnet-5-5[1m]')).toBe('Sonnet 5.5')
  expect(prettyModel('claude-haiku-5-5-20261001')).toBe('Haiku 5.5')
})

test('the pet sums the sessions up', () => {
  const c = countSessions(SNAP.sessions)
  expect(c.working).toBe(1)
  expect(c.needs).toBe(1)
  expect(c.expensive).toBe(1)
  expect(moodOf(c)).toBe('alert')
  expect(speech(c)).toBe('1 dự án cần bạn · 1 đang chạy')
})

test('the pane lists what needs you and flags the expensive model', async ($, on) => {
  on('state.get', (_, e) =>
    e.key === 'snapshot'
      ? { value: { value: { shape: 'snapshot-1', value: SNAP }, version: 1 } }
      : { value: { value: { shape: 'ui-1', value: UI }, version: 1 } },
  )

  const ui = await $.ui.mount({ ...PANE, surface: 'desktop' })

  expect((await ui.find({ type: 'Text', text: /cần bạn · 1 đang chạy/ }))?.text).toBe(
    '1 dự án cần bạn · 1 đang chạy',
  )
  expect(await ui.find({ type: 'Text', text: /Cần bạn \(1\)/ })).toBeTruthy()
  expect(await ui.find({ type: 'Button', key: 'cheap-local_a' })).toBeTruthy()
  expect(await ui.find({ type: 'Button', key: 'cheap-local_b' })).toBeFalsy()
  expect(await ui.find({ type: 'Button', key: 'cheap-self' })).toBeTruthy()
  expect(await ui.find({ type: 'Text', text: /Trang giới thiệu/ })).toBeFalsy()
  await ui.unmount()
})

test('the terminal gets a face instead of the drawing', async ($, on) => {
  on('state.get', (_, e) =>
    e.key === 'snapshot'
      ? { value: { value: { shape: 'snapshot-1', value: SNAP }, version: 1 } }
      : { value: { value: { shape: 'ui-1', value: UI }, version: 1 } },
  )

  const ui = await $.ui.mount({ ...PANE, surface: 'terminal' })

  expect((await ui.find({ type: 'Text', text: /🙀/ }))?.text).toBe('🙀')
  await ui.unmount()
})

test('starting up reads the sessions through the app and draws them', async ($, on) => {
  mock.store(on)
  const clock = mock.clock(on, { now: NOW })
  const calls: string[] = []
  const reply = (value: unknown) => ({
    value: { content: [{ type: 'text', text: JSON.stringify(value) }], isError: false },
  })

  on('command.register', () => ({ value: { command: 'pet' } }))
  on('tool.register', () => ({ value: { tool: 'mcp__project-pet__pet_status' } }))
  on('session.id', () => ({ value: 'session-1' }))
  on('session.model', () => ({ value: 'claude-opus-5-5' }))
  on('ui.open', () => ({ value: { isPlaced: true } }))
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('mcp.call', (_, e) => {
    calls.push(`${e.server}/${e.tool}`)
    if (e.tool === 'list_sessions') {
      return reply([
        {
          sessionId: 'local_a',
          title: 'Ứng dụng ghi chú',
          cwd: '/Users/x/notes-app',
          state: 'working',
          live: true,
          lastActivityAt: new Date(NOW - 5000).toISOString(),
        },
      ])
    }
    if (e.tool === 'get_session') return reply({ model: 'claude-fable-5-2', effort: 'high' })

    return reply({
      plan: { status: 'ok', windows: [{ label: 'Weekly · all models', percentUsed: 3, resetsIn: '6d' }] },
      context: { status: 'ok', percentUsed: 41 },
    })
  })

  await $.session.start({ cwd: '/', surface: 'desktop', isInteractive: true })
  await clock.settle()

  expect(calls).toContain('ccd_session_mgmt/list_sessions')
  expect(calls).toContain('ccd_session_mgmt/get_session')

  const ui = await $.ui.mount({ ...PANE, surface: 'desktop' })
  expect((await ui.find({ type: 'Text', text: /1 đang chạy/ }))?.text).toBe('1 đang chạy')
  expect(await ui.find({ type: 'Button', key: 'cheap-local_a' })).toBeTruthy()
  expect(await ui.find({ type: 'Text', text: /Fable 5.2/ })).toBeTruthy()
  await ui.unmount()
})
