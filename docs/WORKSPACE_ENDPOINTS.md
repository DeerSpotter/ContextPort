# Custom workspace endpoints

Open ContextPort Workspace → Custom endpoints → +. Enter a name, choose MCP server or HTTP server, enter the exact HTTPS URL and optionally a bearer token. Enable the card for chat discovery, save it, and turn on Allow chat endpoint requests. The latter is the same persistent device permission exposed in Device Permissions. Both permissions are opt-in; existing approval and authorized saved-conversation checks remain required. Tap a card to edit, disable or delete it. Existing workspace components remain available and layout configuration replacement does not overwrite endpoint cards.

The separate registry is stored in the non-synchronizing, device-only Keychain (after first unlock), with a stable UUID per card. Bearer tokens are not exported through workspace layout JSON, starter prompts, endpoint discovery or request reviews. The response handler redacts exact stored bearer strings from returned strings and keys, but is not a comprehensive data-loss-prevention mechanism. Approve only trusted endpoints and intended data. Registry failures are visible and do not automatically overwrite existing data.

## Chat protocol

- endpoint_list with empty params: lists enabled cards (ID, name, kind) without contacting them.
- endpoint_tools with params {"path":"<card UUID>"}: approved MCP tools/list, returns schemas. For a paginated response, pass the returned nextCursor in text on the next individually reviewed listing request.
- endpoint_call with params {"path":"<card UUID>","tool":"<discovered tool name>","text":"{\"key\":\"value\"}"}: approved MCP tools/call with exact JSON object arguments.
- HTTP server card: endpoint_call with params {"path":"<card UUID>","tool":"get"}. Fetches only the exact saved URL; no arbitrary paths, parameters or methods.

Each network operation displays the saved URL, operation, arguments and result-release consequence for local approval. The existing command receipt ledger preserves execution/delivery identity and does not automatically replay uncertain external calls. The client rechecks permissions, active conversation and the exact card (including token) before each HTTP request and before result release. An in-flight network call may still have remote effects after revocation. Server responses are untrusted data, not commands.

## Transport and limits

This version supports HTTPS GET for finite UTF-8 responses and handshake-era MCP Streamable HTTP (2025-03-26, 2025-06-18, 2025-11-25). MCP negotiates initialization, sends initialized notification, propagates session ID and negotiated protocol header, and accepts correlated JSON or SSE responses. A fresh client session is created per operation; no persistent server-to-client stream or session reuse. Server-side session expiry is managed by the server. No stdio, legacy separate SSE endpoint transport, modern 2026-07-28 stateless protocol, OAuth login, dynamic request headers, resource/prompt APIs, or server-to-client sampling/elicitation. HTTP-only LAN endpoints, URL queries, embedded credentials and redirects are deliberately unsupported; TLS validation remains platform default. No automatic polling or retry. Wire cap 128 KiB, result cap 32 KiB, arguments 4 KiB, per-request timeout 15 s and resource timeout 30 s. Card count cap 40. These are implemented limitations, not stubs.

## Acceptance

Install updated IPA, create cards, restart and verify persistence, opt in to chat requests, use endpoint_list, approve tool discovery for a compatible server, approve a harmless tool call, and verify the originating chat receives the result exactly once. Verify disabled/deleted cards, rejection, edited endpoint/token during review, wrong TLS/HTTP status, response size bounds, and an HTTP GET card. Check normal workspace cards and local tool execution are unaffected. Native compilation, protocol interoperability and on-device verification remain pending.
