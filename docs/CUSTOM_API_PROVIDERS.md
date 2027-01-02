# Custom API providers

Custom API profiles provide native text chats and reviewed ContextPort agents for model APIs. They do not use the browser login sessions for ChatGPT, Claude, Gemini, Grok, or DeepSeek.

## Add a provider

Open Settings → Manage Custom API providers → Add API provider. Set a display name, the exact model ID, a complete request URL, the API format, and an API key. Use one profile per account or endpoint. The profile selector switches between their independent chats.

Supported request formats:

- **OpenAI-compatible Chat Completions** — https://api.openai.com/v1/chat/completions, xAI Grok’s compatible endpoint, and other services that implement this request and response shape.
- **OpenAI Responses** — https://api.openai.com/v1/responses.
- **Anthropic Messages** — https://api.anthropic.com/v1/messages.

The format selector determines the JSON body and authentication headers. Model IDs are provider-specific. The preset menu fills an endpoint URL; it does not guess the model or API key.

Cursor Cloud Agents is a repository task service with an agent/run lifecycle. It is not a text-generation endpoint. ContextPort accepts Cursor-connected gateways only when they expose one of the supported chat API formats. Direct Cursor Cloud Agents create/run/poll behavior is not implemented by this text API adapter.

## Storage and network behavior

- API keys are stored in the device-only Keychain, not in UserDefaults or chat history.
- Endpoint configuration is stored locally in UserDefaults. Chat history is stored in the app’s Application Support directory.
- HTTPS is required by default. A private numeric IPv4 HTTP endpoint can be opted into only without an API key.
- Requests use an ephemeral URL session, refuse redirects, have bounded request and response sizes, and are never automatically retried.
- Chats support text messages only, without streaming or tool calls in this adapter.

## Use an endpoint as an agent

Enroll the configured API profile in Settings → Agent Orchestrator. agent_list exposes its stable local agent ID. A ChatGPT agent_delegate task waits for local approval before sending the exact task to the configured endpoint. The task uses one API request; it is not replayed when the app cannot establish whether the request reached the service. Once a response is received and correlated with the approved task, ContextPort can return it automatically under the same approval.

An API request can incur charges from the provider. If delivery is uncertain, inspect provider usage before manually sending the task again.
