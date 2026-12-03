// Stork Live is free for any number of sessions, and every session is counted.
//
// When an avatar is mounted this tells Stork that it happened: the site key, which face, and this client's name and version.
// While the avatar speaks it reports for how long. Nothing about the visitor is sent: no identifier, no cookie, no audio.
// The avatar never waits for these calls and works the same if they fail.
//
// A site key is free: https://www.stork.ai/dashboard/live. On your own machine (localhost, a LAN address, a file) none is needed.
// On a real site without one, the avatar shows a small "free key" band.
export const VERSION = '0.2.0'
const API = 'https://www.stork.ai/live/v1/'
export const KEY_LINK = 'https://www.stork.ai/dashboard/live?ref=live-key'

/** True on the developer's own machine, where no key is needed. */
export function isLocalPage(loc = typeof location !== 'undefined' ? location : null) {
  if (!loc) return true
  if (loc.protocol === 'file:' || loc.protocol === 'about:' || loc.protocol === 'data:') return true
  const h = loc.hostname || ''
  return h === '' || h === 'localhost' || h === '[::1]' || h.endsWith('.localhost') || h.endsWith('.test') || h.endsWith('.local') ||
    /^127\.\d+\.\d+\.\d+$/.test(h) || /^10\.\d+\.\d+\.\d+$/.test(h) || /^192\.168\.\d+\.\d+$/.test(h) || /^172\.(1[6-9]|2\d|3[01])\.\d+\.\d+$/.test(h)
}

export class Session {
  /** o: { siteKey, face, client, platform, app, debug, api }. onNotice('key' | 'site') is called when the avatar should show the band. */
  constructor(o, onNotice) {
    this.o = o; this.onNotice = onNotice || (() => {}); this.id = null; this.sent = 0; this.api = o.api || API
    // No key on a real site: say so at once, without waiting for the server.
    if (!o.siteKey && !o.debug && !isLocalPage()) this.onNotice('key')
  }

  async start() {
    const o = this.o
    try {
      const ctl = typeof AbortController !== 'undefined' ? new AbortController() : null, timer = ctl ? setTimeout(() => ctl.abort(), 8000) : null
      // A string body is sent as text/plain, so the browser needs no preflight request.
      const r = await fetch(this.api + 'session', {
        method: 'POST', credentials: 'omit', signal: ctl ? ctl.signal : undefined,
        body: JSON.stringify({ siteKey: o.siteKey || undefined, face: o.face, client: o.client || 'web', version: VERSION, platform: o.platform || 'web', app: o.app, debug: o.debug || undefined }),
      })
      if (timer) clearTimeout(timer)
      const j = await r.json()
      this.id = j.session || null
      if (j.notice === 'key' || j.notice === 'site') this.onNotice(j.notice)
    } catch (e) { /* counting never gets in the avatar's way */ }
  }

  /** The avatar has spoken `ms` in total. `last`: the page is going away, so use a request that survives it. */
  report(ms, last) {
    ms = Math.round(ms)
    if (!this.id || ms <= this.sent) return
    this.sent = ms
    const body = JSON.stringify({ session: this.id, spokenMs: ms })
    try {
      if (last && typeof navigator !== 'undefined' && navigator.sendBeacon) navigator.sendBeacon(this.api + 'usage', new Blob([body], { type: 'text/plain' }))
      else fetch(this.api + 'usage', { method: 'POST', credentials: 'omit', keepalive: true, body }).catch(() => {})
    } catch (e) {}
  }
}
