# watch-party-relay

Universal relay server for Donby Watch Party. One pure TypeScript core
(`src/core/`) shared by two runtimes:

- **Cloudflare Workers** (`src/cf/`) -- a Durable Object (`WatchPartyRoomDO`)
  per room, using the WebSocket Hibernation API so idle rooms do not hold
  memory or billed CPU time.
- **Self-hostable Node.js** (`src/node/`) -- a plain `http` + `ws` server
  with an in-memory room registry, for anyone who wants to run their own
  relay instead of Cloudflare.

Both runtimes speak the same v1 wire protocol (see `src/core/protocol.ts`)
and produce the same `WatchPartyRoomSnapshot` shape expected by the Swift
client.

## Develop

```bash
npm install
npm run typecheck
npm test
```

## Run on Cloudflare

```bash
npm run dev:cf      # local dev with Miniflare
npm run deploy:cf   # wrangler deploy
```

## Run self-hosted (Node.js)

```bash
npm run start:node          # reads PORT (default 8787)
```

Or via Docker:

```bash
docker build -t watch-party-relay .
docker run -p 8787:8787 watch-party-relay
```

## Wire protocol (v1, locked)

- `GET /v1/health` -> `{ ok, version, runtime }`
- `POST /v1/rooms` -> creates a room, returns `roomCode`, `joinToken`,
  `inviteCode` (`CODE:TOKEN`), `memberId`, `memberToken`, `snapshot`.
- `POST /v1/rooms/:code/join` -> joins an existing room with `joinToken`.
- `GET /v1/rooms/:code/ws?token=...` -> upgrades to a WebSocket session for
  an already-joined member.

Client -> server WS messages: `state:update`, `chat:send`, `room:control`,
`room:leave`, `room:end`, and the raw text `"ping"` (answered with
`"pong"`).

Server -> client WS messages: `state:snapshot`, `chat:message`,
`room:ended`, `error`.

See `src/core/protocol.ts` for exact field-level types, and
`src/core/room-state.ts` for the shared room logic (membership, control
permissions, playback-position projection, chat history).

This package never reads or writes Swift sources; it only has to agree
with them on the JSON shapes above.
