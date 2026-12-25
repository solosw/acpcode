# Generic ACP

Add an ACP Agent in Settings → Agents. Select its name and model from the conversation’s model menu. When several Agents are available, you can also set a default in the plugin settings. Each conversation keeps its own selection.

The Agent supplies the available modes, models, reasoning levels and slash commands. Its settings can also specify skills and rules directories. Custom system prompt replacement requires support from the Agent.

For SSH workspaces, configure the Agent on the target host. Generic ACP runs the Agent, file operations and terminal commands on that host. Legacy desktop commands and environment variables stay on the desktop. Registry packages resolve on the target host.

BaoCode keeps the conversation transcript. Agents that advertise session loading can reopen their original session. If loading a saved session fails, BaoCode reports the error so that a blank session cannot silently replace it.
