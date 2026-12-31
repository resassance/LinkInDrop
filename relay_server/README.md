# LinkInDrop relay

The relay matches two outgoing WebSocket connections and forwards encrypted TLS bytes. Pairing, certificate pinning and per-direction device tokens remain between LinkInDrop devices. The relay does not terminate the inner TLS connection or receive plaintext files and clipboard data. It can observe connection timing, IP addresses and traffic volume.

## Deploy on Render

Once this version is in the Git repository, use [Deploy to Render](https://render.com/deploy?repo=https://github.com/resassance/LinkInDrop) or choose **New → Blueprint** on Render and select the repository with [render.yaml](../render.yaml). Review the network and billing limits before approving the service. The blueprint selects a single free Docker web service with a health check and manual updates. [Free instances](https://render.com/docs/free) can spin down and take time to wake up. They are intended for testing.

For a manual setup choose **New → Web Service**, set the root directory to `relay_server`, select Docker, one instance and the health check path `/health`. After deployment verify `https://<your-service>.onrender.com/health` returns `{"ok":true}`. Paste the service HTTPS address without `/health` into **Devices → Internet bridge** in LinkInDrop. The app uses WSS automatically. Room state lives in one process, so keep the deployment at one replica.

## Deploy with Docker Compose

Use a public server with a domain pointing to it and reachable TCP ports 80 and 443. From this directory:

```sh
RELAY_DOMAIN=relay.example.com docker compose up -d --build
```

Caddy obtains a TLS certificate and forwards WebSockets to the relay. Do not expose the internal HTTP port directly to the internet. Set `wss://relay.example.com` in **Devices → Internet bridge**. Use a fresh invitation to share the bridge address. Already paired devices can accept a bridge suggestion over their direct connection. With this server and updated clients, devices configured with the same address can also discover each other across networks using private room aliases derived from their existing directional credentials. The server receives only the aliases. Older servers still work with exchanged rooms.

## Run without Docker

Node.js 22 or newer:

```sh
npm install
npm test
npm start
```

The default bind address is `127.0.0.1:8080`, suitable behind an HTTPS reverse proxy. Configure `BIND_HOST` and `PORT` as needed. To terminate outer TLS in Node, set `TLS_CERT_FILE` and `TLS_KEY_FILE`. Public clients require `wss://`; unencrypted `ws://` is accepted only for loopback development.

Anyone who knows the server URL can register their own rooms and consume bandwidth. Monitor usage and set hosting limits. The relay limits message payloads to 1 MiB, disables WebSocket compression, applies connection and pending-tunnel limits and rejects duplicate active room registrations. Room identifiers are private random values or per-pair aliases. File access still requires the pinned device certificate and authentication token. A forgotten device loses file access even if it remembers an old room identifier. Operators should size bandwidth limits and hosting capacity for their users.

## Verify

`npm test` covers room matching, binary forwarding and rejected registrations. The Flutter relay integration test uses this Node server when its dependencies are installed and verifies pinned TLS pairing and clipboard delivery through it.
