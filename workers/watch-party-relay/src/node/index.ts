import { NODE_ROOM_SWEEP_INTERVAL_MS } from "../core/constants.js";
import { createRelayServer } from "./server.js";

const port = Number.parseInt(process.env.PORT ?? "8787", 10);
const host = process.env.HOST ?? "0.0.0.0";

const relay = createRelayServer();
relay.registry.startSweepTimer(NODE_ROOM_SWEEP_INTERVAL_MS);
relay.registry.startFailoverSweepTimer();

void relay.listen(port, host).then(({ port: boundPort, host: boundHost }) => {
  console.log(`[watch-party-relay] Node runtime listening on http://${boundHost}:${boundPort}`);
});

function shutdown(signal: string): void {
  console.log(`[watch-party-relay] Received ${signal}, shutting down...`);
  void relay.close().finally(() => {
    process.exit(0);
  });
}

process.on("SIGINT", () => shutdown("SIGINT"));
process.on("SIGTERM", () => shutdown("SIGTERM"));
