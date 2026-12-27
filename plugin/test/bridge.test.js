import assert from 'node:assert/strict'
import { once } from 'node:events'
import { createServer } from 'node:http'
import { afterEach, test } from 'node:test'
import { WebSocket } from 'ws'
import { signedInUrl } from '../src/appurl.js'
import { createHostApi } from '../src/hostapi.js'
import { CLOSE_BUSY, CLOSE_UNAUTHORIZED, MAX_PENDING_SOCKETS, SUPPORTED_METHODS } from '../src/protocol.js'
import { SwiftBridgeServer } from '../src/server.js'

const logger = { info() {}, warn() {} }
const cleanup = []
afterEach(async () => { for (const fn of cleanup.splice(0).reverse()) await fn() })

function hostApi(invoke = async () => ({}), extra = {}) {
  return createHostApi({
    gateway: { invoke, wireStream: { failure: error => ({ code: error.code ?? 'internal', message: error.message }) } },
    connection: { createPeer: () => ({}) },
    workspacePath: '',
    logger,
    ...extra,
  })
}

async function bridge(options = {}) {
  const server = new SwiftBridgeServer({
    token: 'secret', hostApi: hostApi(undefined, { appUrl: () => 'http://127.0.0.1:1/?token=x' }),
    methods: SUPPORTED_METHODS, workspacePath: '', tokenFile: '', logger, ...options,
  })
  const http = createServer()
  http.on('upgrade', (req, socket, head) => server.handleUpgrade(req, socket, head))
  http.listen(0, '127.0.0.1')
  await once(http, 'listening')
  cleanup.push(() => { server.close(); http.closeAllConnections(); http.close() })
  const open = async () => {
    const ws = new WebSocket(`ws://127.0.0.1:${http.address().port}`)
    cleanup.push(() => ws.terminate())
    await once(ws, 'open')
    return ws
  }
  return { server, open }
}

async function ask(ws, frame) {
  const reply = once(ws, 'message')
  ws.send(JSON.stringify(frame))
  return JSON.parse((await reply)[0])
}
const hello = (ws, token = 'secret') => ask(ws, { t: 'hello', token })

test('two clients stay connected and both get answers', async () => {
  const { open } = await bridge()
  const [app, page] = [await open(), await open()]
  assert.equal((await hello(app)).t, 'hello.ok')
  assert.equal((await hello(page)).t, 'hello.ok')
  for (const ws of [app, page]) {
    const reply = await ask(ws, { t: 'rpc', id: '1', method: 'menubar.appUrl' })
    assert.deepEqual(reply.value, { url: 'http://127.0.0.1:1/?token=x' })
  }
})

test('the signed-in URL is refused before hello and after a wrong token', async () => {
  const { open } = await bridge()
  const early = await open()
  const closed = once(early, 'close')
  assert.equal((await ask(early, { t: 'rpc', id: '1', method: 'menubar.appUrl' })).code, CLOSE_UNAUTHORIZED)
  assert.equal((await closed)[0], CLOSE_UNAUTHORIZED)
  const wrong = await open()
  assert.equal((await hello(wrong, 'nope')).code, CLOSE_UNAUTHORIZED)
})

test('silent sockets are capped and never disturb a signed-in client', async () => {
  const { open } = await bridge()
  const app = await open()
  await hello(app)
  for (let i = 0; i < MAX_PENDING_SOCKETS; i += 1) await open()
  const extra = await open()
  assert.equal((await once(extra, 'close'))[0], CLOSE_BUSY)
  assert.equal((await ask(app, { t: 'ping' })).t, 'pong')
})

test('a socket that never says hello is closed', async () => {
  const { open, server } = await bridge({ helloTimeoutMs: 30 })
  const ws = await open()
  assert.equal((await once(ws, 'close'))[0], CLOSE_UNAUTHORIZED)
  await new Promise(resolve => setTimeout(resolve, 20))
  assert.equal(server.clients.size, 0)
})

test('session.models falls back only when the new Remote is missing', async () => {
  const calls = []
  const missing = Object.assign(new Error('gone'), { code: 'gateway/invocation-unavailable' })
  const old = hostApi(async ({ namespace, method }) => {
    calls.push(`${namespace}/${method}`)
    if (namespace === 'models') throw missing
    return { groups: [] }
  })
  assert.deepEqual(await old.call({ method: 'session.models' }), { groups: [] })
  assert.deepEqual(calls, ['models/catalog', 'session/modelCatalog'])

  const broken = hostApi(async () => { throw Object.assign(new Error('boom'), { code: 'internal' }) })
  await assert.rejects(broken.call({ method: 'session.models' }), /boom/)
})

test('the signed-in URL comes from either host generation', () => {
  const webServer = { port: 3080, protocol: 'http:' }
  const legacy = { ctx: { webServer }, connection: { authenticatedUrl: base => `${base}?token=old` }, logger }
  assert.equal(signedInUrl(legacy), 'http://127.0.0.1:3080/?token=old')
  const emit = (_self, name, base, entries) => {
    assert.equal(name, 'webserver/entry-url')
    entries.push({ label: 'other', url: 'http://x/', open: false }, { label: 'dsh web', url: `${base}?token=new`, open: true })
  }
  assert.equal(signedInUrl({ ctx: { webServer, emit }, connection: {}, logger }), 'http://127.0.0.1:3080/?token=new')
  assert.equal(signedInUrl({ ctx: { webServer, emit() {} }, connection: {}, logger }), undefined)
})

test('a failure to build the URL never logs it', () => {
  const lines = []
  const ctx = { webServer: { port: 1 }, emit() { throw new Error('bad http://127.0.0.1/?token=leak') } }
  assert.equal(signedInUrl({ ctx, connection: {}, logger: { warn: line => lines.push(line) } }), undefined)
  assert.equal(lines.length, 1)
  assert.doesNotMatch(lines[0], /leak/)
})

test('calls wait for the host to finish booting, and survive a failed boot', async () => {
  let settle
  const boot = new Promise((resolve, reject) => { settle = reject })
  let asked = false
  const api = hostApi(async () => { asked = true; return { items: [] } }, { ready: () => boot })
  const listing = api.call({ method: 'session.list' })
  await new Promise(resolve => setTimeout(resolve, 20))
  assert.equal(asked, false)
  settle(new Error('some other plugin failed'))
  assert.deepEqual(await listing, { items: [] })
})
