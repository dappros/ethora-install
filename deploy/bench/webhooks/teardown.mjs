#!/usr/bin/env node
// Removes the benchmark app setup.mjs made (users, rooms and webhook go with
// it), so runs do not pile up against the install's app limit.
// Same env as setup.mjs (API, ADMIN_EMAIL, ADMIN_PASSWORD, BASE_DOMAIN).

import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0'
const here = path.dirname(fileURLToPath(import.meta.url))
const API = (process.env.API || 'https://api.ethora.localhost').replace(/\/$/, '')
const BASE_DOMAIN = process.env.BASE_DOMAIN || 'app'
const stateFile = path.join(here, '.state', 'setup.json')
if (!fs.existsSync(stateFile)) {
  console.log('[teardown] nothing to remove')
  process.exit(0)
}
const { appId } = JSON.parse(fs.readFileSync(stateFile, 'utf8'))

const cfg = await (await fetch(`${API}/v1/apps/get-config?domainName=${encodeURIComponent(BASE_DOMAIN)}`)).json()
const login = await fetch(`${API}/v1/users/login-with-email`, {
  method: 'POST',
  headers: { 'Content-Type': 'application/json', Authorization: cfg?.appToken || cfg?.result?.appToken },
  body: JSON.stringify({ email: process.env.ADMIN_EMAIL, password: process.env.ADMIN_PASSWORD }),
})
const { token } = await login.json()
const res = await fetch(`${API}/v1/apps/${appId}?mode=hard`, { method: 'DELETE', headers: { Authorization: `Bearer ${token}` } })
console.log(`[teardown] app ${appId}: ${res.status} ${(await res.text()).slice(0, 120)}`)
if (res.ok) fs.rmSync(stateFile)
