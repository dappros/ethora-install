#!/usr/bin/env node
// Webhook receiver for the benchmark: takes Ethora app webhooks, checks the
// signature, and times the benchmark's messages (body "bench:<run>:<seq>:<sentMs>",
// written by load.mjs) from the moment the client sent them.
//
//   PORT=4100           where it listens (0.0.0.0)
//   DELAY_MS=0          how long it waits before answering 200: the receiver's
//                       own processing time, the knob that decides how many
//                       deliveries a second a given concurrency can carry
//   WEBHOOK_SECRET=...  checks X-Ethora-Signature when set (setup.mjs prints it)
//
//   GET  /stats         the figures since the last reset (JSON)
//   POST /reset         starts a new step: clears the figures, sets the run id
//                       to the ?run= query parameter
//
// No dependencies. Times come from the same host clock as load.mjs, so the
// end-to-end figure needs no clock sync; message.createdAt is the chat
// server's clock (the same host in the local stack).

import http from 'node:http'
import crypto from 'node:crypto'

const PORT = Number(process.env.PORT || 4100)
const DELAY_MS = Number(process.env.DELAY_MS || 0)
const SECRET = process.env.WEBHOOK_SECRET || ''

let run = ''
let fresh = () => ({ e2e: [], sinceCreated: [], seqs: new Set(), deliveries: new Set(), duplicates: 0, badSignature: 0, other: 0, first: 0, last: 0 })
let s = fresh()

function signatureOk(headers, raw) {
  if (!SECRET) return true
  const ts = headers['x-ethora-timestamp'] || ''
  const got = String(headers['x-ethora-signature'] || '').replace(/^sha256=/, '')
  const want = crypto.createHmac('sha256', SECRET).update(`${ts}.${raw}`).digest('hex')
  return got.length === want.length && crypto.timingSafeEqual(Buffer.from(got), Buffer.from(want))
}

function record(raw, headers) {
  const now = Date.now()
  if (!signatureOk(headers, raw)) s.badSignature++
  let p
  try {
    p = JSON.parse(raw)
  } catch {
    s.other++
    return
  }
  const msg = p?.data?.message
  const m = p?.event === 'message.created' && /^bench:([^:]+):(\d+):(\d+)$/.exec(String(msg?.body || ''))
  if (!m || m[1] !== run) {
    s.other++
    return
  }
  const delivery = String(headers['x-ethora-delivery'] || p.id)
  if (s.deliveries.has(delivery) || s.seqs.has(m[2])) {
    s.duplicates++
    return
  }
  s.deliveries.add(delivery)
  s.seqs.add(m[2])
  s.e2e.push(now - Number(m[3]))
  const created = Date.parse(msg.createdAt || '')
  if (!Number.isNaN(created)) s.sinceCreated.push(now - created)
  if (!s.first) s.first = now
  s.last = now
}

const pct = (sorted, q) => (sorted.length ? sorted[Math.min(sorted.length - 1, Math.floor(q * sorted.length))] : null)
function summary(values) {
  const v = [...values].sort((a, b) => a - b)
  return { p50: pct(v, 0.5), p95: pct(v, 0.95), p99: pct(v, 0.99), max: v.length ? v[v.length - 1] : null }
}

function stats() {
  return {
    run,
    received: s.seqs.size,
    duplicates: s.duplicates,
    badSignature: s.badSignature,
    other: s.other,
    firstAt: s.first || null,
    lastAt: s.last || null,
    e2eMs: summary(s.e2e),
    sinceCreatedMs: summary(s.sinceCreated),
  }
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms))

http
  .createServer((req, res) => {
    const url = new URL(req.url, 'http://x')
    if (req.method === 'GET' && url.pathname === '/stats') {
      res.writeHead(200, { 'Content-Type': 'application/json' })
      return res.end(JSON.stringify(stats()))
    }
    if (req.method === 'POST' && url.pathname === '/reset') {
      run = url.searchParams.get('run') || ''
      s = fresh()
      res.writeHead(200)
      return res.end('ok')
    }
    const chunks = []
    req.on('data', (d) => chunks.push(d))
    req.on('end', async () => {
      record(Buffer.concat(chunks).toString('utf8'), req.headers)
      if (DELAY_MS > 0) await sleep(DELAY_MS)
      res.writeHead(200, { 'Content-Type': 'application/json' })
      res.end('{"received":true}')
    })
  })
  .listen(PORT, '0.0.0.0', () => {
    console.log(`[receiver] :${PORT} delay ${DELAY_MS} ms${SECRET ? ', checking signatures' : ''}`)
  })
