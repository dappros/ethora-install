#!/usr/bin/env node
// Prepares a benchmark: a fresh app, ROOMS users each in a room of their own
// (one room per conversation, as in one-to-one support chats), and a
// message.created webhook pointing at receiver.mjs. Writes .state/setup.json
// for load.mjs.
//
//   API=https://api.ethora.localhost   the API (self-signed TLS is accepted)
//   ADMIN_EMAIL / ADMIN_PASSWORD        an owner of the base app (run.sh reads
//                                       them from deploy/compose/.env)
//   BASE_DOMAIN=app                     the base app's domainName (get-config
//                                       finds the base app by it)
//   ROOMS=100                           conversations, one XMPP connection each
//   RECEIVER_URL=http://172.23.0.1:4100/hook
//                                       the receiver as the jobs container sees
//                                       it (the compose network's gateway)

import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0'

const here = path.dirname(fileURLToPath(import.meta.url))
const API = (process.env.API || 'https://api.ethora.localhost').replace(/\/$/, '')
const BASE_DOMAIN = process.env.BASE_DOMAIN || 'app'
const ROOMS = Number(process.env.ROOMS || 100)
const RECEIVER_URL = process.env.RECEIVER_URL || 'http://172.23.0.1:4100/hook'
const { ADMIN_EMAIL, ADMIN_PASSWORD } = process.env
if (!ADMIN_EMAIL || !ADMIN_PASSWORD) throw new Error('ADMIN_EMAIL and ADMIN_PASSWORD are required')

async function call(method, url, { headers = {}, body } = {}) {
  const res = await fetch(`${API}${url}`, {
    method,
    headers: { 'Content-Type': 'application/json', ...headers },
    body: body === undefined ? undefined : JSON.stringify(body),
  })
  const text = await res.text()
  let json = null
  try {
    json = JSON.parse(text)
  } catch {}
  if (!res.ok) throw new Error(`${method} ${url}: ${res.status} ${text.slice(0, 300)}`)
  return json
}

// The API wraps some answers in result or data.
const unwrap = (j) => j?.result ?? j?.data ?? j

async function pool(items, size, fn) {
  const out = new Array(items.length)
  let i = 0
  await Promise.all(Array.from({ length: Math.min(size, items.length) }, async () => {
    while (i < items.length) {
      const k = i++
      out[k] = await fn(items[k], k)
    }
  }))
  return out
}

const runId = Date.now().toString(36)

const cfg = await call('GET', `/v1/apps/get-config?domainName=${encodeURIComponent(BASE_DOMAIN)}`)
const baseAppToken = cfg?.appToken || cfg?.app?.appToken || cfg?.result?.appToken || cfg?.result?.app?.appToken
if (!baseAppToken) throw new Error(`get-config: no appToken for ${BASE_DOMAIN} (set BASE_DOMAIN)`)

const admin = await call('POST', '/v1/users/login-with-email', {
  headers: { Authorization: baseAppToken },
  body: { email: ADMIN_EMAIL, password: ADMIN_PASSWORD },
})
const ownerToken = admin.token
if (!ownerToken) throw new Error('admin login: no token')

const created = unwrap(await call('POST', '/v1/apps', { headers: { Authorization: ownerToken }, body: { displayName: `webhook-bench-${runId}` } }))
const app = created?.app || created
const appId = String(app?._id || '')
const appToken = String(app?.appToken || '')
if (!appId || !appToken) throw new Error('create app: no _id / appToken')
console.log(`[setup] app ${appId}`)

const users = await pool([...Array(ROOMS).keys()], 10, async (i) => {
  const email = `bench-${runId}-u${i}@example.test`
  const password = `Bench-${runId}-${i}-Aa1`
  await call('POST', '/v2/users/sign-up-with-email', {
    headers: { Authorization: appToken },
    body: { email, firstName: 'Bench', lastName: `U${i}`, password, cfToken: '', utm: '' },
  })
  const login = await call('POST', '/v2/users/login-with-email', { headers: { Authorization: appToken }, body: { email, password } })
  const u = login?.user
  if (!u?.xmppUsername || !u?.xmppPassword || !login?.token) throw new Error(`login u${i}: no xmpp credentials`)
  return { email, password, xmppUsername: u.xmppUsername, xmppPassword: u.xmppPassword, token: login.token }
})
console.log(`[setup] ${users.length} users`)

const rooms = await pool(users, 10, async (u, i) => {
  const chat = unwrap(await call('POST', '/v1/chats', {
    headers: { Authorization: `Bearer ${u.token}` },
    body: { title: `bench-${runId}-${i}`, description: 'webhook benchmark', type: 'group', members: [u.xmppUsername] },
  }))
  const name = String(chat?.name || chat?.chat?.name || '')
  if (!name) throw new Error(`room ${i}: no name`)
  return name
})
console.log(`[setup] ${rooms.length} rooms`)

const hook = unwrap(await call('POST', `/v2/apps/${appId}/webhooks`, {
  headers: { Authorization: ownerToken },
  body: { url: RECEIVER_URL, events: ['message.created'], description: 'webhook benchmark' },
}))
if (!hook?.secret) throw new Error('create webhook: no secret')
console.log(`[setup] webhook ${hook.id || hook._id} -> ${RECEIVER_URL}`)

fs.mkdirSync(path.join(here, '.state'), { recursive: true })
const state = {
  runId,
  appId,
  appToken,
  webhookSecret: hook.secret,
  // email and password: load.mjs logs in again for fresh XMPP credentials
  // (the XMPP password is a token that expires).
  clients: users.map((u, i) => ({ email: u.email, password: u.password, xmppUsername: u.xmppUsername, room: rooms[i] })),
}
fs.writeFileSync(path.join(here, '.state', 'setup.json'), JSON.stringify(state, null, 2), { mode: 0o600 })
console.log('[setup] wrote .state/setup.json')
