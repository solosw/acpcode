# Local model gateway

Settings → Models → Local model gateway combines the models configured on enabled upstreams into one local API. It is off by default. When enabled, it starts with BaoCode and stops when BaoCode exits.

The default listening address is `http://127.0.0.1:8317` and the default API key is `baocode`. The port and key can be changed in the panel. Save and Apply restarts the service with the new configuration; turning the gateway off closes its port and cancels in-flight requests. A bind failure, such as a port already in use, is displayed in the panel and can be retried with Save and Apply.

Enable “Use BaoCode network proxy” to reach upstreams through Settings → Network. Turn it off to connect directly. The local API and its internal protocol bridge always connect directly over loopback.

## API

Send `Authorization: Bearer baocode`, or `x-api-key: baocode` for an Anthropic client. The service listens only on IPv4 loopback and accepts local API clients without an Origin header.

| Endpoint | Format |
| --- | --- |
| `GET /v1/models` | Combined list of enabled models |
| `POST /v1/chat/completions` | OpenAI Chat Completions |
| `POST /v1/responses` | OpenAI Responses |
| `POST /v1/messages` | Anthropic Messages |
| `POST /v1/messages/count_tokens` | Anthropic token counting, estimated for other protocols |
| Other API paths, such as `/v1/images/generations` and `/v1/embeddings` | Upstream’s native HTTP API |

For an OpenAI client, set its base URL to `http://127.0.0.1:8317/v1`. For an Anthropic client, set its base URL to `http://127.0.0.1:8317`. Clients must use the configured key even when the upstream itself needs no key.

The model list keeps OpenAI’s `object`, `data`, `id`, `created` and `owned_by` fields, with OpenRouter-style `architecture.input_modalities` and `architecture.output_modalities`. Output modalities are `text` for conversations, `image` for Images API models, `text` and `image` for image conversations, `embeddings` for embedding models, `rerank` for rerank models, and `decisions` for structured decision models such as Jev. Input modalities reflect the configured image-input support; embedding and rerank entries currently advertise text input only. The BaoCode-specific `kind` and routing metadata are also included. These capabilities describe configuration, not a live upstream probe. Non-conversation models stay out of the chat picker and conversation test actions.

Use the exact model IDs returned by `/v1/models`: `@<upstream-id>/<model-name>`. This keeps models with the same name on different upstreams distinct. An unqualified model name also works when it identifies exactly one enabled model. Changes to upstreams, model enablement, upstream credentials and per-model protocol overrides apply to subsequent requests without restarting the gateway. Upstream credentials stay inside BaoCode.

Requests using the upstream's own protocol pass through with their native options. Other combinations translate stateless conversations, including streamed text, function tools and results, reasoning and supported images. Cross-protocol requests for stateful Responses, built-in tools or structured output return an explicit error; use the upstream's native protocol for those features. Models configured for the Images API are listed with their kind and use the upstream’s image endpoints.

Other API paths forward the HTTP method, query and body to the configured upstream without protocol conversion. For JSON, a unique upstream model name in the `model` field selects the route. To select a specific upstream, send `X-BaoCode-Model: @<upstream-id>/<model-name>` and keep the upstream’s native model identifier in the body. Use that header for multipart uploads, binary bodies and requests without a body. The gateway consumes the routing header locally and uses the upstream’s configured credentials and headers.

An explicit per-model endpoint URL takes precedence. Otherwise, the gateway appends the incoming path to the upstream base URL. When the base already contains an API version, the gateway omits the incoming leading version segment. A base ending in `/relay/v4` sends `/v1/embeddings` to `/relay/v4/embeddings`. The upstream-wide conversation endpoint override applies to conversation requests. Responses stream through with upstream status codes and bodies. Upstream redirects return a gateway error. This route is available for HTTP upstreams with configured URLs and API key or unauthenticated access. Usage recording below applies to the conversation APIs.

## Usage and agent attribution

Calls through all three gateway APIs are included in Settings → Usage when recording is enabled, including native and translated requests, streaming and non-streaming replies. Each gateway request is counted once. Token counts come from the upstream usage fields; missing counts are not estimated. Costs use the actual upstream and model prices. The model list and count_tokens endpoint are excluded.

To reliably identify a client, configure it to send `x-baocode-agent: My ACP agent`. The gateway gives that label priority, then checks known agent signatures in User-Agent and client headers. A specific User-Agent product name is used as a fallback. Requests with only generic SDK headers stay labeled as the local model gateway. Client labels are for usage attribution.

Cache read and write counts use the fields reported by the upstream, including OpenAI-style usage details and DeepSeek cache hits. The gateway separates these counts from uncached input for pricing.

Clients may send `x-baocode-session` to associate calls with a BaoCode conversation. Existing Claude Code request-class, agent ID, parent agent ID and agent-type hints are retained separately. Without these hints, the gateway cannot infer the conversation or subagent. The Usage page agent filter separates gateway clients.

Configuration is stored in the `models.gateway` object in `settings.json`:

```json
{
  "models.gateway": {
    "enabled": false,
    "port": 8317,
    "apiKey": "baocode",
    "useNetworkProxy": true
  }
}
```
