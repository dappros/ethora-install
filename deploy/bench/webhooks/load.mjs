#!/usr/bin/env node
// Sends chat messages through ejabberd at a set rate and reads from
// receiver.mjs how fast they come out as message.created webhooks.
// Needs .state/setup.json (setup.mjs) and a running receiver.
//
//   RATES=100,300,600,800   messages a second, one step each
//   DURATION=60             seconds of sending per step
//   DRAIN=300               seconds a step waits at most for the last webhooks
//   STOP_AFTER_BACKLOG=0    stop after a step whose last webhook came more than
//                           this many seconds after sending ended (0: run every
//                           step): the higher steps would only queue more
//   XMPP_SERVICE=wss://xmpp.ethora.localhost/ws
//   XMPP_HOST=xmpp.ethora.localhost   the XMPP domain (MUC: conference.<host>)
//   RECEIVER=http://127.0.0.1:4100   receiver.mjs
//   SAMPLER=http://127.0.0.1:4200    sampler.mjs, next to the stack: peak
//                                    queue backlog and container CPU
//   LABEL=...               free text kept with the results (e.g. the
//                           concurrency and receiver delay of this run)
//
// Every message goes to a room of its own client, round robin over the rooms,
// so the load is spread the way many conversations spread it. Writes
// results/<time>.json and prints one table row per step.

import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0'
const here = path.dirname(fileURLToPath(import.meta.url))

const RATES = String(process.env.RATES || '100,300,600,800').split(',').map(Number).filter((n) => n > 0)
const DURATION = Number(process.env.DURATION || 60)
const DRAIN = Number(process.env.DRAIN || 300)
const STOP_AFTER_BACKLOG = Number(process.env.STOP_AFTER_BACKLOG || 0)
const XMPP_SERVICE = process.env.XMPP_SERVICE || 'wss://xmpp.ethora.localhost/ws'
const XMPP_HOST = process.env.XMPP_HOST || 'xmpp.ethora.localhost'
const MUC = process.env.XMPP_MUC || `conference.${XMPP_HOST}`
const RECEIVER = (process.env.RECEIVER || 'http://127.0.0.1:4100').replace(/\/$/, '')
const SAMPLER = (process.env.SAMPLER || 'http://127.0.0.1:4200').replace(/\/$/, '')
const LABEL = process.env.LABEL || ''

const API = (process.env.API || 'https://api.ethora.localhost').replace(/\/$/, '')
const state = JSON.parse(fs.readFileSync(path.join(here, '.state', 'setup.json'), 'utf8'))
const sleep = (ms) => new Promise((r) => setTimeout(r, ms))

// A minimal XMPP-over-WebSocket client (RFC 7395): PLAIN login, bind, join
// the room, send. No stream management: the benchmark only needs the socket,
// and @xmpp/client 0.14 miscounted acks under this load (ejabberd closed its
// sessions: "Client acknowledged more stanzas than sent by server").
const esc = (t) => String(t).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;')
const OPEN = `<open xmlns="urn:ietf:params:xml:ns:xmpp-framing" to="${XMPP_HOST}" version="1.0"/>`

function connect({ xmppUsername, xmppPassword, room }) {
  const roomJid = `${room}@${MUC}`
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(XMPP_SERVICE, 'xmpp')
    const c = { ws, roomJid, alive: false }
    let stage = 'open'
    const timer = setTimeout(() => fail(new Error(`join timeout ${roomJid} at ${stage}`)), 20000)
    const fail = (e) => {
      clearTimeout(timer)
      try { ws.close() } catch {}
      reject(e)
    }
    ws.onopen = () => ws.send(OPEN)
    ws.onerror = (e) => (c.alive ? null : fail(new Error(`socket error ${e?.message || ''}`)))
    ws.onclose = () => { c.alive = false }
    ws.onmessage = ({ data }) => {
      const f = String(data)
      if (stage === 'open' && f.includes('features')) {
        if (f.includes('mechanisms')) {
          stage = 'auth'
          ws.send(`<auth xmlns="urn:ietf:params:xml:ns:xmpp-sasl" mechanism="PLAIN">${Buffer.from(`\0${xmppUsername}\0${xmppPassword}`).toString('base64')}</auth>`)
        }
      } else if (stage === 'auth') {
        if (f.includes('<success')) {
          stage = 'bind'
          ws.send(OPEN)
        } else if (f.includes('<failure')) fail(new Error(`auth failed ${xmppUsername}`))
      } else if (stage === 'bind' && f.includes('features')) {
        ws.send('<iq type="set" id="bind1" xmlns="jabber:client"><bind xmlns="urn:ietf:params:xml:ns:xmpp-bind"/></iq>')
        stage = 'bound'
      } else if (stage === 'bound' && /id=['"]bind1['"]/.test(f)) {
        stage = 'join'
        ws.send(`<presence xmlns="jabber:client" to="${roomJid}/${xmppUsername}"><x xmlns="http://jabber.org/protocol/muc"><history maxstanzas="0"/></x></presence>`)
      } else if (stage === 'join' && f.startsWith('<presence') && (f.includes(`from="${roomJid}/`) || f.includes(`from='${roomJid}/`))) {
        if (/type=['"]error['"]/.test(f)) return fail(new Error(`join error ${f.slice(0, 300)}`))
        stage = 'joined'
        clearTimeout(timer)
        c.alive = true
        resolve(c)
      }
    }
  })
}

function send(c, id, body) {
  if (!c.alive || c.ws.readyState !== WebSocket.OPEN) return false
  c.ws.send(`<message xmlns="jabber:client" to="${c.roomJid}" type="groupchat" id="${id}"><body>${esc(body)}</body></message>`)
  return true
}

async function receiver(method, p) {
  const res = await fetch(`${RECEIVER}${p}`, { method })
  return method === 'GET' ? res.json() : res.text()
}

async function sampler(method) {
  try {
    return await (await fetch(`${SAMPLER}/${method === 'POST' ? 'reset' : 'peaks'}`, { method })).json()
  } catch {
    return { webhookQueue: null, streamLag: null, cpu: {} }
  }
}

async function step(clients, rate, index) {
  const run = `${state.runId}s${index}${Date.now().toString(36)}`
  await receiver('POST', `/reset?run=${run}`)
  await sampler('POST')

  let seq = 0
  let next = 0
  let sendFailures = 0
  const start = Date.now()
  while (Date.now() - start < DURATION * 1000) {
    const due = Math.floor(((Date.now() - start) / 1000) * rate)
    while (seq < due) {
      const c = clients[next++ % clients.length]
      if (send(c, `b${run}-${seq}`, `bench:${run}:${seq}:${Date.now()}`)) seq++
      else if (++sendFailures > 1000) throw new Error('too many clients disconnected')
    }
    await sleep(10)
  }
  const sendEnd = Date.now()
  const sent = seq

  let st = await receiver('GET', '/stats')
  let lastProgress = Date.now()
  let lastCount = st.received
  while (st.received < sent && Date.now() - sendEnd < DRAIN * 1000 && Date.now() - lastProgress < 30000) {
    await sleep(1000)
    st = await receiver('GET', '/stats')
    if (st.received > lastCount) {
      lastCount = st.received
      lastProgress = Date.now()
    }
  }
  const peaks = await sampler('GET')
  return {
    rate,
    sent,
    sendFailures,
    clientsAlive: clients.filter((c) => c.alive).length,
    sentPerSec: +(sent / ((sendEnd - start) / 1000)).toFixed(1),
    received: st.received,
    lost: sent - st.received,
    duplicates: st.duplicates,
    badSignature: st.badSignature,
    drainAfterSendMs: st.lastAt ? Math.max(0, st.lastAt - sendEnd) : null,
    deliveredPerSec: st.firstAt && st.lastAt > st.firstAt ? +(st.received / ((st.lastAt - st.firstAt) / 1000)).toFixed(1) : null,
    e2eMs: st.e2eMs,
    sinceCreatedMs: st.sinceCreatedMs,
    peakBacklog: { webhookQueue: peaks.webhookQueue, streamLag: peaks.streamLag },
    peakCpuPercent: peaks.cpu,
  }
}

// The XMPP password is a token that expires: log in for a fresh one.
async function freshCredentials(c) {
  const res = await fetch(`${API}/v2/users/login-with-email`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', Authorization: state.appToken },
    body: JSON.stringify({ email: c.email, password: c.password }),
  })
  const u = (await res.json())?.user
  if (!res.ok || !u?.xmppPassword) throw new Error(`login ${c.email}: ${res.status}`)
  return { ...c, xmppPassword: u.xmppPassword }
}

const clients = []
for (let i = 0; i < state.clients.length; i += 10) {
  const batch = await Promise.all(state.clients.slice(i, i + 10).map(freshCredentials))
  clients.push(...(await Promise.all(batch.map(connect))))
}
console.log(`[load] ${clients.length} clients in their rooms; steps ${RATES.join(', ')} msg/s, ${DURATION} s each${LABEL ? `; ${LABEL}` : ''}`)

const results = []
console.log('| msg/s | sent | received | lost | e2e p50 | p95 | p99 | max | drain after send | peak queue | peak stream lag |')
console.log('|---|---|---|---|---|---|---|---|---|---|---|')
for (const [i, rate] of RATES.entries()) {
  const r = await step(clients, rate, i)
  results.push(r)
  const e = r.e2eMs
  console.log(`| ${r.rate} (${r.sentPerSec}) | ${r.sent} | ${r.received} | ${r.lost} | ${e.p50} | ${e.p95} | ${e.p99} | ${e.max} | ${r.drainAfterSendMs} | ${r.peakBacklog.webhookQueue} | ${r.peakBacklog.streamLag} |`)
  if (STOP_AFTER_BACKLOG && (r.lost > 0 || r.drainAfterSendMs > STOP_AFTER_BACKLOG * 1000)) {
    console.log(`[load] the stack fell behind at ${rate} msg/s; higher steps skipped`)
    break
  }
  await sleep(5000)
}

fs.mkdirSync(path.join(here, 'results'), { recursive: true })
const file = path.join(here, 'results', `${new Date().toISOString().replace(/[:.]/g, '-')}.json`)
fs.writeFileSync(file, JSON.stringify({ label: LABEL, durationSec: DURATION, rooms: clients.length, results }, null, 2))
console.log(`[load] wrote ${path.relative(process.cwd(), file)}`)
for (const c of clients) try { c.ws.send('<close xmlns="urn:ietf:params:xml:ns:xmpp-framing"/>'); c.ws.close() } catch {}
process.exit(0)
