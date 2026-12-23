# Generic ACP

Add ACP Agents in Settings → Agents. Generic ACP automatically uses the only Agent configured for local launch. With several Agents, choose a default in the plugin settings. Each live conversation keeps its Agent when restarted. To run different Agents at the same time, choose their individual ACP entries when starting conversations.

Generic ACP starts the Agent on the same host as the plugin runner. BaoCode’s desktop SSH workspace flow runs plugins locally and exposes remote workspace tools through MCP. The ACP Agents listed directly in Settings → Agents can use BaoCode’s native SSH transport.

Existing plugin configurations with an explicit command continue to work until an Agent is selected.
