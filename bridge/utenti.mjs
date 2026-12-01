/**
 * Gestisce le persone autorizzate a usare questo bridge (chat con Claude e
 * chat condivise). Ognuna ha il proprio token: togliendola, il suo codice
 * smette di funzionare subito, senza riavviare il servizio.
 *
 *   node utenti.mjs elenco
 *   node utenti.mjs aggiungi <nome>     → stampa il codice da dare a quella persona
 *   node utenti.mjs aggiungi <nome> --solo-chat
 *                                       → solo chat condivise: niente Claude del bridge,
 *                                         nelle chat risponde la sua app con la sua chiave API
 *   node utenti.mjs rimuovi <nome>
 *
 * I dati stanno in utenti.json, accanto a questo file.
 */

import { randomBytes } from 'node:crypto'
import { existsSync, readFileSync, renameSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const HERE = dirname(fileURLToPath(import.meta.url))
const FILE = join(HERE, 'utenti.json')

function publicURL() {
  if (process.env.POLSO_BRIDGE_URL) return process.env.POLSO_BRIDGE_URL
  const envFile = join(HERE, 'bridge.env')
  if (existsSync(envFile)) {
    const line = readFileSync(envFile, 'utf8').split('\n').find((l) => l.startsWith('POLSO_BRIDGE_URL='))
    if (line) return line.slice('POLSO_BRIDGE_URL='.length).trim()
  }
  return `http://<indirizzo>:${process.env.POLSO_BRIDGE_PORT ?? 8790}`
}

function ownerName() {
  const envFile = join(HERE, 'bridge.env')
  const line = existsSync(envFile) && readFileSync(envFile, 'utf8').split('\n').find((l) => l.startsWith('POLSO_BRIDGE_OWNER='))
  return process.env.POLSO_BRIDGE_OWNER || (line ? line.slice('POLSO_BRIDGE_OWNER='.length).trim() : 'Proprietario')
}

function load() {
  try {
    const list = JSON.parse(readFileSync(FILE, 'utf8'))?.utenti
    return Array.isArray(list) ? list : []
  } catch {
    return []
  }
}

function save(list) {
  const tmp = `${FILE}.tmp`
  writeFileSync(tmp, JSON.stringify({ utenti: list }, null, 2) + '\n', { mode: 0o600 })
  renameSync(tmp, FILE)
}

const code = (token) => `${publicURL().replace(/\/+$/, '')}/v1#${token}`
const [command, ...rest] = process.argv.slice(2)
const chatOnly = rest.includes('--solo-chat')
const name = rest.filter((a) => a !== '--solo-chat').join(' ').trim()
const users = load()

switch (command) {
  case 'aggiungi': {
    if (!name) { console.error('Uso: node utenti.mjs aggiungi <nome>'); process.exit(1) }
    if (name.toLowerCase() === ownerName().toLowerCase() || users.some((u) => u.nome.toLowerCase() === name.toLowerCase())) {
      console.error(`"${name}" esiste già. Per un nuovo codice: rimuovi e aggiungi di nuovo.`)
      process.exit(1)
    }
    const token = randomBytes(24).toString('base64url')
    users.push({ nome: name, token, creato: new Date().toISOString(), ...(chatOnly ? { soloChat: true } : {}) })
    save(users)
    if (chatOnly) {
      console.log(`Aggiunto ${name} (solo chat condivise). Codice da incollare in Polso → Impostazioni → Chat condivise:\n\n  ${code(token)}\n`)
    } else {
      console.log(`Aggiunto ${name}. Codice da incollare in Polso → Impostazioni → Claude (bridge):\n\n  ${code(token)}\n`)
    }
    break
  }
  case 'rimuovi': {
    const left = users.filter((u) => u.nome.toLowerCase() !== name.toLowerCase())
    if (left.length === users.length) { console.error(`"${name}" non trovato.`); process.exit(1) }
    save(left)
    console.log(`Rimosso ${name}: il suo codice non funziona più.`)
    break
  }
  case 'elenco':
  case undefined:
    if (!users.length) console.log('Nessun altro utente autorizzato (solo il proprietario).')
    for (const u of users) console.log(`- ${u.nome} (dal ${u.creato?.slice(0, 10) ?? '?'})${u.soloChat ? ' · solo chat condivise' : ''}`)
    break
  default:
    console.error('Comandi: elenco | aggiungi <nome> [--solo-chat] | rimuovi <nome>')
    process.exit(1)
}
