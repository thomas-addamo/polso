# Polso bridge

Lets Polso use Claude through **your Claude subscription**, without an API key.
It works like the LifeOS bridge: a small server on an always-on machine (the
Raspberry Pi) uses the Claude Agent SDK, which runs Claude Code with the login
already on that machine.

## Install on the Pi

```bash
# copy this folder to the Pi, e.g.
scp -r bridge pi@<pi-address>:~/polso-bridge
ssh pi@<pi-address>
cd ~/polso-bridge
npm install
node server.mjs
```

At startup it prints the **connection code**, for example:

```
http://100.x.y.z:8790/v1#abc123…
```

In Polso go to **Settings → Claude (bridge)**, paste the code, then Save. The
models appear under "Claude (bridge)", and the Watch receives the code along
with the other keys.

- Away from home: use the Tailscale address (100.x.y.z). The iPhone must have
  Tailscale turned on.
- The token is in `polso-bridge.token`. Delete it and restart to generate a new
  one.
- If Claude Code's login on the Pi expires: run `claude setup-token` and start
  the server with `CLAUDE_CODE_OAUTH_TOKEN=…`.

## Keep it always on (systemd)

`/etc/systemd/system/polso-bridge.service`:

```ini
[Unit]
Description=Polso bridge
After=network-online.target

[Service]
User=pi
WorkingDirectory=/home/pi/polso-bridge
ExecStart=/usr/bin/node server.mjs
Restart=always

[Install]
WantedBy=multi-user.target
```

```bash
sudo systemctl enable --now polso-bridge
journalctl -u polso-bridge -n 20   # to see the connection code
```

## Options (environment variables)

| Variable | Default |
|---|---|
| `POLSO_BRIDGE_PORT` | `8790` |
| `POLSO_BRIDGE_URL` | public address to show in the code (e.g. Tailscale https) |
| `POLSO_BRIDGE_MODELS` | `claude-sonnet-5-5,claude-opus-5-5,claude-haiku-5-5,claude-fable-5-2` |
| `POLSO_BRIDGE_EFFORT` | `low` (the app sends its own effort setting) |

## Other people and shared chats (optional)

You can let other people use the bridge, each with their own code:

```bash
cd /opt/polso-bridge
sudo node utenti.mjs aggiungi Marco    # prints Marco's code, to paste into Polso
sudo node utenti.mjs aggiungi Sara --solo-chat   # shared chats only, see below
sudo node utenti.mjs elenco
sudo node utenti.mjs rimuovi Marco     # his code stops working straight away
```

People are saved in `utenti.json`. You don't need to restart the service.
Other people can't read `/ultima-chat`: that is only for the owner, whose
name is set with `POLSO_BRIDGE_OWNER` in `bridge.env`.

**Shared chats in real time:**
- In Polso, open the "…" menu on a chat and choose "Condividi in tempo reale".
  Polso shows a code like `ABCD-EFGH-JKLM`.
- Another authorized person enters the code from Menu → "Entra in chat
  condivisa".
- Messages and Claude's replies reach whoever has the chat open, live.
  Claude replies through this bridge, so on your subscription.
- The chats are saved in `stanze/` on the Pi.

**Shared chats only (people without your bridge):**
- Create the access with `--solo-chat`, or in Polso → Claude (bridge) →
  Persone autorizzate → Aggiungi persona → "Solo chat condivise".
- That person pastes the code in Polso → Impostazioni → **Chat condivise**
  (not in Claude (bridge)).
- They can create and join shared chats on this Pi, but they can't use Claude
  on this bridge: `/v1/...` answers 403, and the bridge doesn't answer their
  messages. Their app asks Claude (or their other provider) with **their own
  API key** and sends the answer to the chat, so everyone sees it.
