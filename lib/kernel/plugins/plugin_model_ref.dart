/// Helpers for encoding and parsing plugin-routed model refs inside
/// `ClaudeCodeKernel` (`@plugin:<pluginId>/<modelId>`) and their corresponding
/// option group ids (`plugin:<pluginId>`).
library;

/// Prefix of model option ids routed to a local agent plugin.
const pluginModelPrefix = '@plugin:';

/// Placeholder model id representing a plugin's default model before specific
/// models are loaded or when the user has not chosen one.
const pluginDefaultModelId = 'default';

/// Model id prefix used by Generic ACP options to select a configured Agent.
const genericAcpAgentModelPrefix = 'agent:';

String genericAcpAgentModelId(String agentId) =>
    '$genericAcpAgentModelPrefix$agentId';

String? parseGenericAcpAgentModel(String modelId) {
  if (!modelId.startsWith(genericAcpAgentModelPrefix)) return null;
  final id = modelId.substring(genericAcpAgentModelPrefix.length);
  return id.isEmpty ? null : id;
}

const _genericAcpModelPrefix = 'agent-model:';

String genericAcpModelId(String agentId, String modelId) =>
    '$_genericAcpModelPrefix${Uri.encodeComponent(agentId)}/$modelId';

/// The configured Agent and optional model encoded by a Generic ACP option.
({String agentId, String? modelId})? parseGenericAcpModel(String? id) {
  if (id == null) return null;
  final agentId = parseGenericAcpAgentModel(id);
  if (agentId != null) return (agentId: agentId, modelId: null);
  if (!id.startsWith(_genericAcpModelPrefix)) return null;
  final slash = id.indexOf('/', _genericAcpModelPrefix.length);
  if (slash <= _genericAcpModelPrefix.length || slash == id.length - 1) {
    return null;
  }
  try {
    return (
      agentId: Uri.decodeComponent(
        id.substring(_genericAcpModelPrefix.length, slash),
      ),
      modelId: id.substring(slash + 1),
    );
  } on ArgumentError {
    return null;
  }
}

const _pluginGroupPrefix = 'plugin:';

/// Builds a model ref selecting [modelId] on [pluginId].
String pluginModelRef(
  String pluginId, [
  String modelId = pluginDefaultModelId,
]) => '$pluginModelPrefix$pluginId/$modelId';

/// Parses [ref] when it is a [pluginModelRef], returning null otherwise.
///
/// Model ids may themselves contain `/` (e.g. `provider/model`).
({String pluginId, String modelId})? parsePluginModelRef(String? ref) {
  if (ref == null || !ref.startsWith(pluginModelPrefix)) return null;
  final rest = ref.substring(pluginModelPrefix.length);
  final slash = rest.indexOf('/');
  if (slash <= 0 || slash == rest.length - 1) return null;
  return (
    pluginId: rest.substring(0, slash),
    modelId: rest.substring(slash + 1),
  );
}

/// Builds the option group id for [pluginId].
String pluginGroupId(String pluginId) => '$_pluginGroupPrefix$pluginId';

/// Returns the plugin id encoded by [groupId], or null when it is not a plugin
/// option group id.
String? parsePluginGroupId(String? groupId) {
  if (groupId == null || !groupId.startsWith(_pluginGroupPrefix)) return null;
  final id = groupId.substring(_pluginGroupPrefix.length);
  return id.isEmpty ? null : id;
}
