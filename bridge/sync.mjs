/**
 * Chat condivise in tempo reale tra persone autorizzate su questo bridge.
 *
 * Una "stanza" è una chat salvata qui (stanze/<codice>.json). Chi ha il codice
 * e un token valido può entrarci; ogni messaggio viene mandato subito a tutti
 * quelli che hanno la chat aperta (Server-Sent Events) e Claude risponde una
 * volta sola per tutti, attraverso questo bridge.
 *
 *   GET  /sync/me                        → { name }
 *   GET  /sync/rooms                     → stanze di cui faccio parte
 *   POST /sync/rooms                     → crea una stanza da una chat esistente
 *   GET  /sync/rooms/:codice             → entra (se serve) e restituisce la stanza
 *   POST /sync/rooms/:codice/leave       → esce dalla stanza
 *   GET  /sync/rooms/:codice/events      → eventi in diretta (SSE)
 *   POST /sync/rooms/:codice/messages    → nuovo messaggio + risposta di Claude (SSE)
 *   POST /sync/rooms/:codice/reply       → chiede di nuovo la risposta (SSE)
 *   POST /sync/rooms/:codice/answer      → risposta di Claude generata dall'app con la
 *                                          sua chiave API ({ replyTo, text, model })
 *
 * Chi ha un accesso "solo chat condivise" (user.chatOnly) non usa il Claude di
 * questo bridge: ai suoi messaggi il bridge non risponde, li risolve la sua
 * app con la propria chiave API e manda il testo con /answer.
 *
 * Eventi SSE: `room` (stanza intera), `start` (Claude inizia), `delta`
 * ({ text }), `error` ({ message }), `queued`, `done`.
 */

import { randomBytes, randomUUID } from 'node:crypto'
import { mkdirSync, readFileSync, readdirSync, renameSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'

const ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'
const CODE_RE = /^[A-HJ-NP-Z2-9]{12}$/
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const MAX_MESSAGES = 1000
const MAX_TEXT = 200_000
const KEEPALIVE_MS = 15_000
const EFFORTS = new Set(['low', 'medium', 'high', 'xhigh', 'max'])

const MULTI_USER_NOTE =
  'Questa è una chat condivisa tra più persone. Ogni messaggio utente inizia con il nome di chi ' +
  'scrive tra parentesi quadre, per esempio "[Marco]: ...". Rispondi a tutto il gruppo, rivolgendoti ' +
  'alla persona giusta per nome quando serve. Non mettere il tuo nome tra parentesi all\'inizio delle risposte.'

function newCode() {
  const bytes = randomBytes(12)
  return Array.from(bytes, (b) => ALPHABET[b % 32]).join('')
}

/** "abcd-efgh-jklm", spazi, testo intorno… → "ABCDEFGHJKLM" (o null). */
export function normalizeCode(raw) {
  const clean = String(raw ?? '').toUpperCase().replace(/[^A-Z0-9]/g, '')
  return CODE_RE.test(clean) ? clean : null
}

export function formatCode(code) {
  return code.match(/.{4}/g).join('-')
}

function cleanText(value) {
  return typeof value === 'string' ? value.slice(0, MAX_TEXT) : ''
}

export function createSync({ dir, models, pickModel, buildPrompt, runClaude, readBody, sendJSON, sendError }) {
  mkdirSync(dir, { recursive: true, mode: 0o700 })

  const cache = new Map()        // codice → stanza
  const listeners = new Map()    // codice → Set<{ res, user }>
  const generating = new Map()   // codice → { text, options }
  const pendingContent = new Map() // id messaggio → contenuto completo (immagini, PDF) per Claude

  // --- archivio -------------------------------------------------------------

  const fileFor = (code) => join(dir, `${code}.json`)

  function load(code) {
    if (cache.has(code)) return cache.get(code)
    try {
      const room = JSON.parse(readFileSync(fileFor(code), 'utf8'))
      cache.set(code, room)
      return room
    } catch {
      return null
    }
  }

  function save(room) {
    room.updatedAt = Date.now()
    const tmp = `${fileFor(room.id)}.${process.pid}.tmp`
    writeFileSync(tmp, JSON.stringify(room), { mode: 0o600 })
    renameSync(tmp, fileFor(room.id))
    cache.set(room.id, room)
  }

  function allRooms() {
    let names = []
    try { names = readdirSync(dir) } catch {}
    return names
      .filter((n) => n.endsWith('.json'))
      .map((n) => load(n.slice(0, -5)))
      .filter(Boolean)
  }

  function view(room, user) {
    const gen = generating.get(room.id)
    return {
      id: room.id,
      code: formatCode(room.id),
      title: room.title,
      model: room.model,
      createdBy: room.createdBy,
      createdAt: room.createdAt,
      updatedAt: room.updatedAt,
      members: room.members,
      messages: room.messages,
      you: user.name,
      busy: Boolean(gen),
      streaming: gen?.text ?? '',
    }
  }

  // --- eventi -----------------------------------------------------------------

  function writeEvent(res, event, data) {
    if (!res.writableEnded && !res.destroyed) res.write(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`)
  }

  function openStream(res) {
    res.writeHead(200, {
      'Content-Type': 'text/event-stream',
      'Cache-Control': 'no-cache, no-transform',
      Connection: 'keep-alive',
      'X-Accel-Buffering': 'no',
    })
    res.write(': polso\n\n')
    const timer = setInterval(() => { if (!res.writableEnded && !res.destroyed) res.write(': ping\n\n') }, KEEPALIVE_MS)
    res.on('close', () => clearInterval(timer))
    return timer
  }

  function broadcast(code, event, data, except) {
    for (const l of listeners.get(code) ?? []) {
      if (l.res === except) continue
      writeEvent(l.res, event, data)
    }
  }

  function broadcastRoom(code, except) {
    const room = load(code)
    if (!room) return
    for (const l of listeners.get(code) ?? []) {
      if (l.res === except) continue
      writeEvent(l.res, 'room', view(room, l.user))
    }
  }

  // --- Claude -----------------------------------------------------------------

  /** Cronologia della stanza nel formato OpenAI che buildPrompt si aspetta. */
  function promptMessages(room, system) {
    const people = `Partecipanti: ${room.members.join(', ')}.`
    const out = [{ role: 'system', content: [system, MULTI_USER_NOTE, people].filter(Boolean).join('\n\n') }]
    for (const m of room.messages) {
      if (m.role === 'assistant') {
        if (m.text) out.push({ role: 'assistant', content: m.text })
        continue
      }
      const prefix = `[${m.author ?? 'Utente'}]: `
      const full = pendingContent.get(m.id)
      if (Array.isArray(full)) {
        const parts = full.map((p) => ({ ...p }))
        const textPart = parts.find((p) => p?.type === 'text')
        if (textPart) textPart.text = prefix + textPart.text
        else parts.unshift({ type: 'text', text: prefix.trim() })
        out.push({ role: 'user', content: parts })
      } else {
        const text = typeof full === 'string' ? full : m.text
        out.push({ role: 'user', content: prefix + (text || '(allegato)') })
      }
    }
    return out
  }

  function generationOptions(body, room) {
    return {
      model: pickModel(body?.model ?? room.model),
      effort: EFFORTS.has(body?.effort) ? body.effort : undefined,
      system: typeof body?.system === 'string' ? body.system.slice(0, 20_000) : '',
    }
  }

  /**
   * Fa rispondere Claude all'ultimo messaggio. Il testo arriva a tutti gli
   * ascoltatori e, se c'è, alla richiesta che l'ha chiesto (`res`). Se intanto
   * arrivano altri messaggi, risponde di nuovo alla fine.
   */
  async function generate(code, options, res) {
    const room = load(code)
    if (!room || generating.has(code)) return
    const last = room.messages.at(-1)
    if (!last || last.role !== 'user' || last.ownKey) return

    const replyTo = last.id
    const state = { text: '', options }
    generating.set(code, state)
    broadcast(code, 'start', {}, res)
    if (res) writeEvent(res, 'start', {})

    let result
    try {
      const prompt = buildPrompt(promptMessages(room, options.system))
      result = await runClaude({
        model: options.model,
        effort: options.effort,
        prompt,
        onDelta: (text) => {
          state.text += text
          broadcast(code, 'delta', { text }, res)
          if (res) writeEvent(res, 'delta', { text })
        },
      })
    } catch (err) {
      result = { failure: err?.message ?? String(err) }
    }

    generating.delete(code)
    const fresh = load(code)
    if (result.failure || !fresh) {
      const message = result.failure ?? 'Stanza non trovata'
      broadcast(code, 'error', { message }, res)
      if (res) writeEvent(res, 'error', { message })
    } else {
      let text = result.text || '(risposta vuota)'
      if (result.stop === 'length') text += '\n\n_(risposta troncata)_'
      // La risposta va subito dopo il messaggio a cui risponde, anche se intanto
      // altri hanno scritto: a quei messaggi Claude risponde subito dopo.
      const reply = { id: randomUUID(), role: 'assistant', author: 'Claude', text, model: options.model, createdAt: Date.now() }
      const at = fresh.messages.findIndex((m) => m.id === replyTo)
      if (at === -1) fresh.messages.push(reply)
      else fresh.messages.splice(at + 1, 0, reply)
      trim(fresh)
      save(fresh)
      for (const m of fresh.messages.slice(0, at === -1 ? fresh.messages.length : at + 2)) pendingContent.delete(m.id)
      broadcastRoom(code, res)
    }
    return fresh
  }

  /** Dopo una risposta, se l'ultimo messaggio è ancora di un utente, risponde di nuovo. */
  async function generateLoop(code, options, res) {
    await generate(code, options, res)
    for (let i = 0; i < 5; i++) {
      const room = load(code)
      const last = room?.messages.at(-1)
      if (!last || last.role !== 'user' || last.ownKey || generating.has(code)) break
      await generate(code, options, null)
    }
  }

  function trim(room) {
    if (room.messages.length > MAX_MESSAGES) room.messages.splice(0, room.messages.length - MAX_MESSAGES)
  }

  // --- richieste --------------------------------------------------------------

  async function json(req) {
    try {
      return JSON.parse(await readBody(req))
    } catch (err) {
      throw Object.assign(new Error(`JSON non valido: ${err.message}`), { status: 400 })
    }
  }

  function sanitizeMessage(m, fallbackAuthor) {
    const role = m?.role === 'assistant' ? 'assistant' : 'user'
    return {
      id: UUID_RE.test(m?.id ?? '') ? m.id.toLowerCase() : randomUUID(),
      role,
      author: role === 'assistant' ? 'Claude' : (typeof m?.author === 'string' && m.author ? m.author.slice(0, 60) : fallbackAuthor),
      text: cleanText(m?.text),
      ...(Number.isInteger(m?.attachments) && m.attachments > 0 ? { attachments: Math.min(m.attachments, 20) } : {}),
      ...(role === 'assistant' && typeof m?.model === 'string' ? { model: m.model.slice(0, 100) } : {}),
      ...(role === 'user' && m?.ownKey === true ? { ownKey: true } : {}),
      createdAt: Number.isFinite(m?.createdAt) ? m.createdAt : Date.now(),
    }
  }

  async function createRoom(req, res, user) {
    const body = await json(req)
    const messages = (Array.isArray(body?.messages) ? body.messages : [])
      .slice(-MAX_MESSAGES)
      .map((m) => sanitizeMessage(m, user.name))
    let code = newCode()
    while (load(code)) code = newCode()
    const room = {
      id: code,
      title: cleanText(body?.title).slice(0, 120) || 'Chat condivisa',
      model: pickModel(body?.model),
      createdBy: user.name,
      createdAt: Date.now(),
      updatedAt: Date.now(),
      members: [user.name],
      messages,
    }
    save(room)
    console.log(`[polso-sync] ${user.name} ha creato la stanza ${formatCode(code)}`)
    sendJSON(res, 201, view(room, user))
  }

  function requireRoom(res, rawCode) {
    const code = normalizeCode(rawCode)
    const room = code && load(code)
    if (!room) {
      sendError(res, 404, 'Chat condivisa non trovata: controlla il codice', 'not_found')
      return null
    }
    return room
  }

  function requireMember(res, room, user) {
    if (room.members.includes(user.name)) return true
    sendError(res, 403, 'Non fai parte di questa chat: entra prima con il codice', 'permission_error')
    return false
  }

  function joinRoom(res, room, user) {
    if (!room.members.includes(user.name)) {
      room.members.push(user.name)
      save(room)
      console.log(`[polso-sync] ${user.name} è entrato in ${formatCode(room.id)}`)
      broadcastRoom(room.id)
    }
    sendJSON(res, 200, view(room, user))
  }

  function leaveRoom(res, room, user) {
    room.members = room.members.filter((m) => m !== user.name)
    save(room)
    for (const l of [...(listeners.get(room.id) ?? [])]) {
      if (l.user.name === user.name) { l.res.end(); listeners.get(room.id)?.delete(l) }
    }
    broadcastRoom(room.id)
    sendJSON(res, 200, { ok: true })
  }

  function events(req, res, room, user) {
    openStream(res)
    const entry = { res, user }
    if (!listeners.has(room.id)) listeners.set(room.id, new Set())
    listeners.get(room.id).add(entry)
    writeEvent(res, 'room', view(room, user))
    res.on('close', () => listeners.get(room.id)?.delete(entry))
  }

  async function postMessage(req, res, room, user, withMessage) {
    const body = await json(req)
    const options = generationOptions(body, room)

    if (withMessage) {
      const incoming = body?.message ?? {}
      const message = sanitizeMessage({ ...incoming, role: 'user', author: user.name, ownKey: user.chatOnly === true }, user.name)
      if (!message.text && !message.attachments && incoming.content == null) {
        return sendError(res, 400, 'Messaggio vuoto', 'invalid_request_error')
      }
      if (!room.messages.some((m) => m.id === message.id)) {
        if (incoming.content != null) pendingContent.set(message.id, incoming.content)
        room.messages.push(message)
        trim(room)
        save(room)
      }
    }

    openStream(res)
    broadcastRoom(room.id, res)
    writeEvent(res, 'room', view(load(room.id), user))

    if (body?.reply === false || user.chatOnly) {
      writeEvent(res, 'done', {})
      return res.end()
    }
    if (generating.has(room.id)) {
      // Claude sta già rispondendo: questo messaggio avrà risposta subito dopo.
      generating.get(room.id).options = options
      writeEvent(res, 'queued', {})
      writeEvent(res, 'done', {})
      return res.end()
    }

    const run = generateLoop(room.id, options, res)
    const first = await Promise.race([run, new Promise((r) => res.on('close', r))])
    void first
    const fresh = load(room.id)
    if (fresh) writeEvent(res, 'room', view(fresh, user))
    writeEvent(res, 'done', {})
    res.end()
  }

  /** Risposta generata dall'app di chi scrive, con la sua chiave API. */
  async function postAnswer(req, res, room, user) {
    const body = await json(req)
    const text = cleanText(body?.text)
    if (!text) return sendError(res, 400, 'Risposta vuota', 'invalid_request_error')
    const replyTo = typeof body?.replyTo === 'string' ? body.replyTo.toLowerCase() : ''
    const at = room.messages.findIndex((m) => m.id === replyTo)
    if (at === -1 || room.messages[at].role !== 'user') {
      return sendError(res, 404, 'Messaggio a cui rispondere non trovato', 'not_found')
    }
    if (room.messages[at + 1]?.role === 'assistant') {
      return sendError(res, 409, 'A questo messaggio ha già risposto Claude', 'conflict')
    }
    const reply = {
      id: randomUUID(),
      role: 'assistant',
      author: 'Claude',
      text,
      ...(typeof body?.model === 'string' ? { model: body.model.slice(0, 100) } : {}),
      createdAt: Date.now(),
    }
    room.messages.splice(at + 1, 0, reply)
    trim(room)
    save(room)
    console.log(`[polso-sync] risposta con la chiave di ${user.name} in ${formatCode(room.id)}`)
    broadcastRoom(room.id)
    sendJSON(res, 201, view(load(room.id), user))
  }

  async function handle(req, res, path, user) {
    try {
      const parts = path.split('/').filter(Boolean) // ['sync', 'rooms', code, action]
      if (req.method === 'GET' && parts.length === 2 && parts[1] === 'me') {
        return sendJSON(res, 200, { name: user.name, owner: user.owner, chatOnly: user.chatOnly === true })
      }
      if (parts[1] !== 'rooms') return sendError(res, 404, 'Percorso non trovato', 'not_found')

      if (parts.length === 2) {
        if (req.method === 'GET') {
          const mine = allRooms()
            .filter((r) => r.members.includes(user.name))
            .map((r) => ({ id: r.id, code: formatCode(r.id), title: r.title, updatedAt: r.updatedAt, busy: generating.has(r.id) }))
            .sort((a, b) => b.updatedAt - a.updatedAt)
          return sendJSON(res, 200, { rooms: mine, you: user.name })
        }
        if (req.method === 'POST') return await createRoom(req, res, user)
      }

      const room = requireRoom(res, parts[2])
      if (!room) return
      const action = parts[3] ?? ''

      if (req.method === 'GET' && action === '') return joinRoom(res, room, user)
      if (!requireMember(res, room, user)) return
      if (req.method === 'POST' && action === 'leave') return leaveRoom(res, room, user)
      if (req.method === 'GET' && action === 'events') return events(req, res, room, user)
      if (req.method === 'POST' && action === 'messages') return await postMessage(req, res, room, user, true)
      if (req.method === 'POST' && action === 'reply') return await postMessage(req, res, room, user, false)
      if (req.method === 'POST' && action === 'answer') return await postAnswer(req, res, room, user)
      sendError(res, 404, 'Percorso non trovato', 'not_found')
    } catch (err) {
      if (!err?.status) console.error('[polso-sync]', err)
      if (res.headersSent) return res.end()
      sendError(res, err?.status ?? 500, err?.message ?? String(err))
    }
  }

  /** Accesso tolto: la persona esce da tutte le stanze e la sua diretta si chiude. */
  function removeMember(name) {
    const lower = name.toLowerCase()
    for (const room of allRooms()) {
      const before = room.members.length
      room.members = room.members.filter((m) => m.toLowerCase() !== lower)
      if (room.members.length === before) continue
      save(room)
      for (const l of [...(listeners.get(room.id) ?? [])]) {
        if (l.user.name.toLowerCase() === lower) { l.res.end(); listeners.get(room.id)?.delete(l) }
      }
      broadcastRoom(room.id)
    }
  }

  return { handle, removeMember }
}
