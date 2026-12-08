#!/usr/bin/env node
// Runs next to the stack (it needs `docker`) and records, between a reset and
// a read, the peak queue backlog and the peak CPU of the stack's containers,
// for load.mjs, which may run on another host.
//
//   PORT=4200
//   PROJECT=ethora-local   compose project: containers <project>-<service>-1
//
//   POST /reset   start a new window
//   GET  /peaks   { webhookQueue, streamLag, cpu: { xmpp, api, jobs, ... } }
//
// Every second: the deliveries waiting in app-webhooks-queue (Bull) and the
// xmpp events ejabberd wrote that backend-jobs has not read yet (the stream
// consumer group's lag). Every five seconds: docker stats CPU, in percent of
// one core.

import http from 'node:http'
import { execFile } from 'node:child_process'
import { promisify } from 'node:util'

const exec = promisify(execFile)
const PORT = Number(process.env.PORT || 4200)
const PROJECT = process.env.PROJECT || 'ethora-local'
const SERVICES = ['xmpp', 'api', 'jobs', 'mongo', 'redis']
const sleep = (ms) => new Promise((r) => setTimeout(r, ms))

let peaks = { webhookQueue: 0, streamLag: 0, cpu: {} }

async function redis(...args) {
  const { stdout } = await exec('docker', ['exec', `${PROJECT}-redis-1`, 'redis-cli', ...args])
  return stdout.trim()
}

async function backlog() {
  try {
    const wait = Number(await redis('LLEN', 'bull:app-webhooks-queue:wait'))
    const lines = (await redis('XINFO', 'GROUPS', 'ethora:xmpp:events')).split('\n')
    const i = lines.indexOf('lag')
    return { webhookQueue: wait, streamLag: i >= 0 ? Number(lines[i + 1]) : null }
  } catch {
    return { webhookQueue: null, streamLag: null }
  }
}

async function cpu() {
  try {
    const { stdout } = await exec('docker', ['stats', '--no-stream', '--format', '{{.Name}} {{.CPUPerc}}', ...SERVICES.map((s) => `${PROJECT}-${s}-1`)])
    return Object.fromEntries(stdout.trim().split('\n').map((l) => {
      const [n, c] = l.split(' ')
      return [n.slice(PROJECT.length + 1).replace(/-1$/, ''), parseFloat(c)]
    }))
  } catch {
    return {}
  }
}

;(async () => {
  for (let n = 0; ; n++) {
    const b = await backlog()
    for (const k of ['webhookQueue', 'streamLag']) if (b[k] !== null && b[k] > peaks[k]) peaks[k] = b[k]
    if (n % 5 === 0) for (const [k, v] of Object.entries(await cpu())) peaks.cpu[k] = Math.max(peaks.cpu[k] || 0, v)
    await sleep(1000)
  }
})()

http
  .createServer((req, res) => {
    if (req.method === 'POST' && req.url === '/reset') peaks = { webhookQueue: 0, streamLag: 0, cpu: {} }
    res.writeHead(200, { 'Content-Type': 'application/json' })
    res.end(JSON.stringify(peaks))
  })
  .listen(PORT, '0.0.0.0', () => console.log(`[sampler] :${PORT} project ${PROJECT}`))
