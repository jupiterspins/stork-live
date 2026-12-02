// Serves index.html and mints a short-lived Realtime key, so OPENAI_API_KEY never reaches the page.
// No dependencies. Run: node --env-file=.env server.mjs
import { createServer } from 'node:http'
import { readFile } from 'node:fs/promises'

const PORT = Number(process.env.PORT || 8000)
const MODEL = process.env.REALTIME_MODEL || 'gpt-realtime'
const PAGE = new URL('./index.html', import.meta.url)

const send = (res, status, type, body) => {
  res.writeHead(status, { 'Content-Type': type, 'Cache-Control': 'no-store' })
  res.end(body)
}

createServer(async (req, res) => {
  const path = req.url.split('?')[0]
  try {
    if (path === '/session') {
      if (!process.env.OPENAI_API_KEY) return send(res, 500, 'application/json', JSON.stringify({ error: 'OPENAI_API_KEY is not set' }))
      const r = await fetch('https://api.openai.com/v1/realtime/client_secrets', {
        method: 'POST',
        headers: { Authorization: 'Bearer ' + process.env.OPENAI_API_KEY, 'Content-Type': 'application/json' },
        body: JSON.stringify({ session: { type: 'realtime', model: MODEL } }),
      })
      const data = await r.json()
      if (!r.ok) return send(res, 502, 'application/json', JSON.stringify({ error: data.error?.message || 'OpenAI returned ' + r.status }))
      return send(res, 200, 'application/json', JSON.stringify({ value: data.value, model: MODEL }))   // the ephemeral key only
    }
    if (path === '/' || path === '/index.html') return send(res, 200, 'text/html; charset=utf-8', await readFile(PAGE))
    send(res, 404, 'text/plain', 'not found')
  } catch (e) {
    send(res, 500, 'application/json', JSON.stringify({ error: String(e.message || e) }))
  }
}).listen(PORT, '127.0.0.1', () => console.log(`Open http://localhost:${PORT}`))
