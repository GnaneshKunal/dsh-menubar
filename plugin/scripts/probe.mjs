/**
 * Read-only check of a running bridge: sign in, then call every method that
 * only reads. It creates no session and sends no prompt.
 *
 *   node plugin/scripts/probe.mjs [port]
 */
import { readFile } from 'node:fs/promises'
import { homedir } from 'node:os'
import { join } from 'node:path'
import { WebSocket } from 'ws'

const port = process.argv[2] ?? '3080'
const token = (await readFile(join(homedir(), '.dsh', 'menubar-token'), 'utf8')).trim()
const ws = new WebSocket(`ws://127.0.0.1:${port}/menubar/bridge`)
const pending = new Map()
let failed = false

function rpc(method, payload = {}) {
  const id = `probe-${method}`
  return new Promise((resolve, reject) => {
    pending.set(id, { resolve, reject })
    ws.send(JSON.stringify({ t: 'rpc', id, method, payload }))
    setTimeout(() => reject(new Error('timed out')), 20_000).unref()
  })
}

/** Run one call and print the shape of its answer, never its contents. */
async function check(method, payload) {
  try {
    const value = await rpc(method, payload)
    const shape = Object.entries(value ?? {})
      .map(([key, entry]) => (Array.isArray(entry) ? `${key}[${entry.length}]` : entry === null ? `${key}=null` : key))
    console.log(`ok    ${method}  ${shape.join(', ')}`)
    return value
  } catch (error) {
    failed = true
    console.log(`FAIL  ${method}  ${error.message}`)
    return undefined
  }
}

ws.on('open', () => ws.send(JSON.stringify({ t: 'hello', token, client: 'probe' })))
ws.on('error', (error) => { console.error(`cannot connect: ${error.message}`); process.exit(1) })
ws.on('close', (code, reason) => { console.error(`closed: ${code} ${reason}`); process.exit(1) })
ws.on('message', async (raw) => {
  const frame = JSON.parse(raw.toString())
  if (frame.t === 'rpc.result') {
    const slot = pending.get(frame.id)
    if (frame.ok) slot?.resolve(frame.value)
    else slot?.reject(new Error(`${frame.error?.code}: ${frame.error?.message}`))
    return
  }
  if (frame.t !== 'hello.ok') return
  await check('menubar.prefs')
  const app = await check('menubar.appUrl')
  if (app && !app.url) { failed = true; console.log('FAIL  menubar.appUrl  the host offers no signed-in URL') }
  await check('workspace.list')
  await check('session.models')
  const sessions = await check('session.list')
  const sessionId = sessions?.items?.[0]?.sessionId
  if (sessionId) await check('session.history', { sessionId, maxMessages: 2 })
  process.exit(failed ? 1 : 0)
})
