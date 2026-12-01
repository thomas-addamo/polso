/**
 * Polso bridge: lets the iPhone and Watch app talk to Claude through the
 * Claude Agent SDK, using the `claude` login on this machine instead of an
 * API key. Same idea as the LifeOS bridge.
 *
 * It exposes a small OpenAI-compatible API, so the app reuses the client it
 * already has for Groq, OpenRouter and the rest:
 *   GET  /v1/models
 *   POST /v1/chat/completions   (stream: true, SSE)
 *
 * Every request needs `Authorization: Bearer <token>`. The owner's token is
 * created on first start and saved next to this file (polso-bridge.token).
 * Other authorized people get their own token in utenti.json (see utenti.mjs).
 *
 * Shared chats (optional): /sync/... lets authorized people share a chat in
 * real time; Claude answers through this bridge. See sync.mjs.
 *
 * "Chat only" people (`soloChat: true` in utenti.json) can use the shared
 * chats but not Claude on this bridge: /v1/... answers 403, and in a shared
 * chat their app answers with their own API key.
 *
 * Pure chat: no tools, no MCP servers, no settings files, one turn per request.
 *
 *   node server.mjs
 */

import { createServer } from 'node:http'
import { randomBytes, timingSafeEqual } from 'node:crypto'
import { existsSync, readFileSync, writeFileSync, renameSync } from 'node:fs'
import { networkInterfaces, tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { query } from '@anthropic-ai/claude-agent-sdk'
import { createSync } from './sync.mjs'

const HERE = dirname(fileURLToPath(import.meta.url))
const PORT = Number(process.env.POLSO_BRIDGE_PORT ?? 8790)
const HOST = process.env.POLSO_BRIDGE_HOST || undefined
const PUBLIC_URL = process.env.POLSO_BRIDGE_URL || null
const DEFAULT_EFFORT = process.env.POLSO_BRIDGE_EFFORT || 'low'
const MODELS = (process.env.POLSO_BRIDGE_MODELS ??
  'claude-sonnet-5-5,claude-opus-5-5,claude-haiku-5-5,claude-fable-5-2')
  .split(',').map((m) => m.trim()).filter(Boolean)
const MAX_BODY = 25 * 1024 * 1024

// --- token -----------------------------------------------------------------

const TOKEN_FILE = join(HERE, 'polso-bridge.token')
const TOKEN = (() => {
  if (process.env.POLSO_BRIDGE_TOKEN) return process.env.POLSO_BRIDGE_TOKEN
  if (existsSync(TOKEN_FILE)) return readFileSync(TOKEN_FILE, 'utf8').trim()
  const token = randomBytes(24).toString('base64url')
  writeFileSync(TOKEN_FILE, token + '\n', { mode: 0o600 })
  return token
})()

// Altre persone autorizzate: utenti.json, gestito con `node utenti.mjs`.
const USERS_FILE = join(HERE, 'utenti.json')
const OWNER_NAME = process.env.POLSO_BRIDGE_OWNER || 'Proprietario'

function loadUsers() {
  try {
    const list = JSON.parse(readFileSync(USERS_FILE, 'utf8'))?.utenti
    return Array.isArray(list) ? list : []
  } catch {
    return []
  }
}

function sameSecret(a, b) {
  const x = Buffer.from(a)
  const y = Buffer.from(b)
  return x.length === y.length && timingSafeEqual(x, y)
}

function saveUsers(list) {
  const tmp = `${USERS_FILE}.${process.pid}.tmp`
  writeFileSync(tmp, JSON.stringify({ utenti: list }, null, 2) + '\n', { mode: 0o600 })
  renameSync(tmp, USERS_FILE)
}

function connectionCode(req, token) {
  const base = PUBLIC_URL
    ? PUBLIC_URL.replace(/\/+$/, '')
    : `${req.headers['x-forwarded-proto'] ?? 'http'}://${req.headers.host}`
  return `${base}/v1#${token}`
}

/**
 * Gestione degli accessi dall'app, solo per il proprietario:
 *   GET    /admin/users          → { users: [{ name, created, chatOnly }] }
 *   POST   /admin/users {name, chatOnly?} → { name, code, chatOnly }
 *          (code da dare alla persona; chatOnly = solo chat condivise, senza Claude del bridge)
 *   DELETE /admin/users/:nome    → { ok }           (il suo codice smette di funzionare subito)
 */
async function handleAdmin(req, res, path, user) {
  if (!user.owner) return sendError(res, 403, 'Solo il proprietario del bridge può gestire gli accessi', 'permission_error')
  const users = loadUsers()
  if (req.method === 'GET' && path === '/admin/users') {
    return sendJSON(res, 200, {
      owner: OWNER_NAME,
      users: users.map((u) => ({ name: u.nome, created: u.creato ?? null, chatOnly: u.soloChat === true })),
    })
  }
  if (req.method === 'POST' && path === '/admin/users') {
    let body
    try { body = JSON.parse(await readBody(req)) } catch { return sendError(res, 400, 'JSON non valido', 'invalid_request_error') }
    const name = String(body?.name ?? '').replace(/\s+/g, ' ').trim()
    if (!name || name.length > 40) return sendError(res, 400, 'Scrivi un nome (massimo 40 caratteri)', 'invalid_request_error')
    if (name.toLowerCase() === OWNER_NAME.toLowerCase() || users.some((u) => u.nome.toLowerCase() === name.toLowerCase())) {
      return sendError(res, 409, `"${name}" esiste già: scegli un altro nome`, 'conflict')
    }
    const chatOnly = body?.chatOnly === true
    const token = randomBytes(24).toString('base64url')
    users.push({ nome: name, token, creato: new Date().toISOString(), ...(chatOnly ? { soloChat: true } : {}) })
    saveUsers(users)
    console.log(`[polso-bridge] accesso aggiunto: ${name}${chatOnly ? ' (solo chat condivise)' : ''}`)
    return sendJSON(res, 201, { name, code: connectionCode(req, token), chatOnly })
  }
  if (req.method === 'DELETE' && path.startsWith('/admin/users/')) {
    const name = decodeURIComponent(path.slice('/admin/users/'.length))
    const left = users.filter((u) => u.nome.toLowerCase() !== name.toLowerCase())
    if (left.length === users.length) return sendError(res, 404, `"${name}" non trovato`, 'not_found')
    saveUsers(left)
    sync.removeMember(name)
    console.log(`[polso-bridge] accesso tolto: ${name}`)
    return sendJSON(res, 200, { ok: true })
  }
  sendError(res, 404, 'Percorso non trovato', 'not_found')
}

/** Chi sta chiamando: { name, owner, chatOnly } oppure null se il token non è valido. */
function userFor(req) {
  const given = (req.headers.authorization ?? '').replace(/^Bearer\s+/i, '').trim()
  if (!given) return null
  if (sameSecret(given, TOKEN)) return { name: OWNER_NAME, owner: true, chatOnly: false }
  for (const u of loadUsers()) {
    if (typeof u?.token === 'string' && typeof u?.nome === 'string' && sameSecret(given, u.token)) {
      return { name: u.nome, owner: false, chatOnly: u.soloChat === true }
    }
  }
  return null
}

// --- helpers ---------------------------------------------------------------

function sendJSON(res, status, body) {
  res.writeHead(status, { 'Content-Type': 'application/json' })
  res.end(JSON.stringify(body))
}

function sendError(res, status, message, type = 'bridge_error') {
  sendJSON(res, status, { error: { message, type } })
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    let size = 0
    const chunks = []
    req.on('data', (chunk) => {
      size += chunk.length
      if (size > MAX_BODY) {
        reject(new Error('Richiesta troppo grande'))
        req.destroy()
        return
      }
      chunks.push(chunk)
    })
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')))
    req.on('error', reject)
  })
}

/** OpenAI message content → plain text + Anthropic image blocks. */
// --- ultima chat -----------------------------------------------------------
//
// Ogni risposta riuscita accoda l'ultimo scambio a `pendingBody`, legato al
// `title` della chat (dal suo primo messaggio utente). Se il title cambia, il
// buffer riparte dal nuovo scambio. GET /ultima-chat?consume=1 lo restituisce
// e lo svuota, così Comandi Rapidi non duplica niente. Lo stato è copiato su
// file per sopravvivere a un riavvio del servizio.

const LAST_CHAT_FILE = process.env.POLSO_BRIDGE_LAST_CHAT || '/tmp/polso-ultima-chat.json'

let lastTitle = ''
let pendingBody = ''
try {
  const saved = JSON.parse(readFileSync(LAST_CHAT_FILE, 'utf8'))
  lastTitle = String(saved?.title ?? '')
  pendingBody = String(saved?.body ?? '')
} catch {}

function persistLastChat() {
  try {
    const tmp = `${LAST_CHAT_FILE}.${process.pid}.tmp`
    writeFileSync(tmp, JSON.stringify({ title: lastTitle, body: pendingBody }, null, 2), { mode: 0o600 })
    renameSync(tmp, LAST_CHAT_FILE)
  } catch (err) {
    console.error('[polso-bridge] salvataggio ultima chat fallito:', err?.message ?? err)
  }
}

function messageText(m) {
  const { text, images } = splitContent(m?.content)
  return [text.trim(), images.length ? `[${images.length} immagine/i]` : ''].filter(Boolean).join('\n') || '(vuoto)'
}

const USER_TEXT_LIMIT = 200

/** Messaggi utente lunghi (es. un PDF incollato): primi 200 caratteri + nota. La risposta resta intera. */
function shortUserText(text) {
  const chars = [...text]
  if (chars.length <= USER_TEXT_LIMIT) return text
  return chars.slice(0, USER_TEXT_LIMIT).join('').trimEnd() + '… [allegato/testo lungo]'
}

/** Accoda l'ultimo scambio (ultimo messaggio utente + risposta) al buffer della chat. */
function saveLastChat(messages, reply) {
  const users = messages.filter((m) => m?.role === 'user')
  if (!users.length) return
  const title = 'Polso - ' + messageText(users[0]).replace(/\s+/g, ' ').trim().slice(0, 40).trim()
  const exchange = `\n\n**TU:**\n${shortUserText(messageText(users[users.length - 1]))}\n\n**CLAUDE:**\n${reply.trim() || '(vuoto)'}\n\n---`
  if (title !== lastTitle) {
    lastTitle = title
    pendingBody = exchange
  } else {
    pendingBody += exchange
  }
  persistLastChat()
}

/** { title, body: pendingBody }; con consume il buffer viene svuotato dopo la lettura. */
function readLastChat(consume) {
  const out = { title: lastTitle, body: pendingBody }
  if (consume && pendingBody) {
    pendingBody = ''
    persistLastChat()
  }
  return out
}

function splitContent(content) {
  if (typeof content === 'string') return { text: content, images: [] }
  let text = ''
  const images = []
  for (const part of Array.isArray(content) ? content : []) {
    if (part?.type === 'text' && typeof part.text === 'string') {
      text += (text ? '\n' : '') + part.text
    } else if (part?.type === 'image_url') {
      const match = /^data:([^;]+);base64,(.+)$/s.exec(part.image_url?.url ?? '')
      if (match) {
        images.push({ type: 'image', source: { type: 'base64', media_type: match[1], data: match[2] } })
      }
    }
  }
  return { text, images }
}

/**
 * The SDK takes one user turn, so the earlier conversation goes in as a
 * transcript ahead of the latest message. Images are kept only for the latest
 * message, plus those of earlier messages when there are few of them.
 */
function buildPrompt(messages) {
  let system = ''
  const turns = []
  for (const m of messages) {
    if (m?.role === 'system') {
      system += (system ? '\n\n' : '') + splitContent(m.content).text
    } else if (m?.role === 'user' || m?.role === 'assistant') {
      turns.push({ role: m.role, ...splitContent(m.content) })
    }
  }
  const last = turns.pop()
  if (!last || last.role !== 'user') throw new Error("L'ultimo messaggio deve essere dell'utente")

  const content = []
  if (turns.length) {
    const transcript = turns
      .map((t) => `${t.role === 'user' ? 'Utente' : 'Assistente'}: ${t.text}${t.images.length ? ` [${t.images.length} immagine/i]` : ''}`)
      .join('\n\n')
    content.push({
      type: 'text',
      text: `<conversazione_precedente>\n${transcript}\n</conversazione_precedente>\n\nRispondi all'ultimo messaggio dell'utente qui sotto, tenendo conto della conversazione precedente.`,
    })
  }
  content.push(...last.images)
  content.push({ type: 'text', text: last.text || '(nessun testo)' })
  return { system, content }
}

async function* single(content) {
  yield {
    type: 'user',
    message: { role: 'user', content },
    parent_tool_use_id: null,
    session_id: '',
  }
}

// --- Claude ------------------------------------------------------------------

/**
 * Esegue un turno con Claude. `prompt` viene da buildPrompt; ogni pezzo di testo
 * passa a onDelta. Restituisce { text, usage, stop, failure } oppure { aborted }.
 */
async function runClaude({ model, effort, prompt, abort, onDelta }) {
  let text = ''
  let usage = null
  let stop = 'stop'
  let failure = null
  try {
    const session = query({
      prompt: single(prompt.content),
      options: {
        model,
        effort: effort ?? DEFAULT_EFFORT,
        systemPrompt: prompt.system || undefined,
        tools: [],
        mcpServers: {},
        settingSources: [],
        maxTurns: 1,
        persistSession: false,
        includePartialMessages: true,
        cwd: tmpdir(),
        abortController: abort ?? new AbortController(),
        permissionMode: 'default',
        canUseTool: async () => ({ behavior: 'deny', message: 'Nessuno strumento disponibile.' }),
      },
    })

    for await (const msg of session) {
      if (msg.type === 'stream_event') {
        const ev = msg.event
        if (ev?.type === 'content_block_delta' && ev.delta?.type === 'text_delta' && ev.delta.text) {
          text += ev.delta.text
          onDelta?.(ev.delta.text)
        }
        if (ev?.type === 'message_delta' && ev.delta?.stop_reason === 'max_tokens') stop = 'length'
      } else if (msg.type === 'result') {
        usage = msg.usage ?? null
        if (msg.subtype !== 'success' || msg.is_error) {
          failure = (msg.errors ?? []).join('; ') || msg.result || `Errore (${msg.subtype})`
        } else if (!text && typeof msg.result === 'string') {
          text = msg.result
          onDelta?.(text)
        }
      }
    }
  } catch (err) {
    if (abort?.signal.aborted) return { aborted: true }
    failure = err?.message ?? String(err)
  }
  if (failure) console.error(`[polso-bridge] ${model}: ${failure}`)
  return { text, usage, stop, failure }
}

function pickModel(model) {
  return typeof model === 'string' && MODELS.includes(model) ? model : MODELS[0]
}

// --- handlers --------------------------------------------------------------

async function handleChat(req, res, user) {
  let body
  try {
    body = JSON.parse(await readBody(req))
  } catch (err) {
    return sendError(res, 400, `JSON non valido: ${err.message}`, 'invalid_request_error')
  }
  const model = typeof body.model === 'string' && body.model ? body.model : MODELS[0]
  let prompt
  try {
    prompt = buildPrompt(body.messages ?? [])
  } catch (err) {
    return sendError(res, 400, err.message, 'invalid_request_error')
  }

  const id = `chatcmpl-${randomBytes(8).toString('hex')}`
  const created = Math.floor(Date.now() / 1000)
  const abort = new AbortController()
  res.on('close', () => { if (!res.writableEnded) abort.abort() })

  const stream = body.stream !== false
  let headersSent = false
  const chunk = (delta, finish = null, extra = {}) => {
    if (!headersSent) {
      res.writeHead(200, {
        'Content-Type': 'text/event-stream',
        'Cache-Control': 'no-cache',
        Connection: 'keep-alive',
      })
      headersSent = true
    }
    res.write(`data: ${JSON.stringify({
      id, object: 'chat.completion.chunk', created, model,
      choices: [{ index: 0, delta, finish_reason: finish }],
      ...extra,
    })}\n\n`)
  }

  const result = await runClaude({
    model,
    effort: body.reasoning_effort,
    prompt,
    abort,
    onDelta: (delta) => { if (stream) chunk({ content: delta }) },
  })
  if (result.aborted) return
  const { text, usage, stop, failure } = result

  const usageOut = usage && {
    prompt_tokens: (usage.input_tokens ?? 0) + (usage.cache_read_input_tokens ?? 0) + (usage.cache_creation_input_tokens ?? 0),
    completion_tokens: usage.output_tokens ?? 0,
  }

  if (failure) {
    if (!headersSent) return sendError(res, 502, failure)
    res.write(`data: ${JSON.stringify({ error: { message: failure } })}\n\n`)
    return res.end()
  }

  // /ultima-chat è solo del proprietario: le chat degli altri utenti non ci finiscono.
  if (user.owner) saveLastChat(body.messages ?? [], text)

  if (!stream) {
    return sendJSON(res, 200, {
      id, object: 'chat.completion', created, model,
      choices: [{ index: 0, message: { role: 'assistant', content: text }, finish_reason: stop }],
      usage: usageOut,
    })
  }
  chunk({}, stop, usageOut ? { usage: usageOut } : {})
  res.write('data: [DONE]\n\n')
  res.end()
}

const sync = createSync({
  dir: process.env.POLSO_BRIDGE_ROOMS || join(HERE, 'stanze'),
  models: MODELS,
  pickModel,
  buildPrompt,
  runClaude,
  readBody,
  sendJSON,
  sendError,
})

const server = createServer(async (req, res) => {
  const url = new URL(req.url, 'http://localhost')
  const rawPath = url.pathname.replace(/\/+$/, '') || '/'
  // Alias: client diversi (OpenCat ecc.) aggiungono o tolgono /v1, o lo ripetono.
  let path = rawPath.replace(/^\/(api|openai)(?=\/)/, '').replace(/^(\/v1)+(?=\/|$)/, '') || '/'
  if (path === '/chat/completions' || path === '/models' || path.startsWith('/models/')) path = '/v1' + path
  console.log(`[polso-bridge] ${new Date().toISOString()} ${req.method} ${req.url} -> ${path} (${req.headers['user-agent'] ?? '-'})`)

  if (req.method === 'GET' && path === '/health') return sendJSON(res, 200, { ok: true })
  const user = userFor(req)
  if (!user) return sendError(res, 401, 'Token non valido', 'authentication_error')

  try {
    if (path === '/sync' || path.startsWith('/sync/')) return await sync.handle(req, res, path, user)
    if (path === '/admin/users' || path.startsWith('/admin/users/')) return await handleAdmin(req, res, path, user)
    if (user.chatOnly && (path === '/v1' || path.startsWith('/v1/'))) {
      return sendError(res, 403, 'Questo codice vale solo per le chat condivise: per parlare con Claude usa la tua chiave API', 'permission_error')
    }
    if (req.method === 'GET' && path === '/ultima-chat') {
      if (!user.owner) return sendError(res, 403, 'Riservato al proprietario', 'permission_error')
      const consume = ['1', 'true', 'yes'].includes(url.searchParams.get('consume') ?? '')
      return sendJSON(res, 200, readLastChat(consume))
    }
    if (req.method === 'GET' && path === '/v1/models') {
      return sendJSON(res, 200, {
        object: 'list',
        data: MODELS.map((id) => ({ id, object: 'model', owned_by: 'anthropic' })),
      })
    }
    if (req.method === 'POST' && path === '/v1/chat/completions') return await handleChat(req, res, user)
    if (req.method === 'GET' && path.startsWith('/v1/models/')) {
      const id = decodeURIComponent(path.slice('/v1/models/'.length))
      if (MODELS.includes(id)) return sendJSON(res, 200, { id, object: 'model', owned_by: 'anthropic' })
    }
    console.warn(`[polso-bridge] 404 ${req.method} ${req.url}`)
    sendError(res, 404, `Percorso non trovato: ${req.method} ${rawPath}`, 'not_found')
  } catch (err) {
    console.error('[polso-bridge]', err)
    if (!res.headersSent) sendError(res, 500, err?.message ?? String(err))
    else res.end()
  }
})

server.listen(PORT, HOST, () => {
  const addresses = Object.values(networkInterfaces()).flat()
    .filter((a) => a && a.family === 'IPv4' && !a.internal)
    .map((a) => a.address)
  const bases = PUBLIC_URL ? [PUBLIC_URL.replace(/\/+$/, '')] : addresses.map((a) => `http://${a}:${PORT}`)
  console.log(`[polso-bridge] in ascolto sulla porta ${PORT} · modelli: ${MODELS.join(', ')}`)
  console.log('[polso-bridge] Codice di collegamento da incollare in Polso → Impostazioni → Claude (bridge):')
  for (const base of bases) console.log(`  ${base}/v1#${TOKEN}`)
})
