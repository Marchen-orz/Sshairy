import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/ai/api.dart';
import '../../features/capabilities/api.dart';
import '../../foundation/result.dart';
import '../mcp/controller.dart';

/// Purpose-built safe projections; existing host/file/settings capabilities stay private.
List<Capability> aiCapabilities(Ref ref) {
  AgentRuntime runtime() => ref.read(agentRuntimeProvider);
  AgentRuntime? authorized(RequestContext context) =>
      context.authority is AgentRuntime && identical(context.authority, runtime()) ? runtime() : null;
  Future<Result<Object?>> call(RequestContext c, Future<Result<Object?>> Function(AgentRuntime) handler) async {
    final owner = authorized(c);
    return owner == null ? const Err(AppError('notExposed')) : handler(owner);
  }

  Map<String, Object?> schema(Map<String, Object?> properties, List<String> required) => {
    'type': 'object',
    'properties': properties,
    'required': required,
    'additionalProperties': false,
  };
  const host = {'type': 'string', 'minLength': 1, 'maxLength': 128};
  const shellField = {
    'type': 'string',
    'enum': ['posix', 'powershell', 'pwsh', 'cmd'],
  };
  Map<String, Object?> diagnosticSchema(Iterable<DiagnosticTemplate> templates) => schema(
    {
      'hostId': host,
      'template': {'type': 'string', 'enum': templates.map((template) => template.name).toList()},
    },
    ['hostId', 'template'],
  );
  const screenFields = {
    'sessionId': host,
    'maxLines': {'type': 'integer', 'minimum': 1, 'maximum': 200},
  };
  return [
    FunctionCapability(
      'agent.hosts',
      Effect.query,
      (a, c) async => c.origin == Origin.externalAgent && c.authority is McpCall
          ? (c.authority as McpCall).listHosts(a.raw)
          : call(c, (r) async => r.listHosts(a.raw)),
      agentExposed: true,
      externalAgentExposed: true,
      inputSchema: schema({
        'offset': {'type': 'integer', 'minimum': 0},
      }, []),
    ),
    FunctionCapability(
      'agent.terminals',
      Effect.query,
      (a, c) async => c.origin == Origin.externalAgent && c.authority is McpCall
          ? (c.authority as McpCall).listTerminals(a.raw)
          : call(c, (r) async => r.listTerminals(a.raw)),
      agentExposed: true,
      externalAgentExposed: true,
      inputSchema: schema({
        'offset': {'type': 'integer', 'minimum': 0, 'maximum': 1000},
      }, []),
    ),
    FunctionCapability(
      'agent.terminalHistory',
      Effect.query,
      (a, c) async => c.origin == Origin.externalAgent && c.authority is McpCall
          ? (c.authority as McpCall).readTerminal()
          : call(c, (r) async => r.readTerminalHistory(a.raw)),
      agentExposed: true,
      externalAgentExposed: true,
      externalInputSchema: schema({'sessionId': host}, ['sessionId']),
      inputSchema: schema({'sessionId': host}, []),
    ),
    FunctionCapability(
      'agent.terminalScreen',
      Effect.query,
      (a, c) async => c.origin == Origin.externalAgent && c.authority is McpCall
          ? (c.authority as McpCall).readTerminal(maxLines: (a.raw['maxLines'] as num?)?.toInt() ?? 200)
          : call(c, (r) async => r.readTerminalScreen(a.raw)),
      agentExposed: true,
      externalAgentExposed: true,
      externalInputSchema: schema(screenFields, ['sessionId']),
      inputSchema: schema(screenFields, []),
    ),
    FunctionCapability(
      'agent.diagnose',
      Effect.connect,
      (a, c) => c.origin == Origin.externalAgent && c.authority is McpCall
          ? (c.authority as McpCall).commandTool('agent.diagnose', a.raw, c)
          : call(c, (r) => r.diagnose(a.raw, c)),
      agentExposed: true,
      externalAgentExposed: true,
      inputSchema: diagnosticSchema(DiagnosticTemplate.values),
      externalInputSchema: diagnosticSchema(mcpDiagnosticTemplates),
    ),
    FunctionCapability(
      'agent.execute',
      Effect.remoteWrite,
      (a, c) => c.origin == Origin.externalAgent && c.authority is McpCall
          ? (c.authority as McpCall).commandTool('agent.execute', a.raw, c)
          : call(c, (r) => r.execute(a.raw, c)),
      agentExposed: true,
      externalAgentExposed: true,
      inputSchema: schema(
        {
          'hostId': host,
          'cwd': {'type': 'string', 'minLength': 1, 'maxLength': 2048},
          'command': {'type': 'string', 'minLength': 1, 'maxLength': 2048},
          'shell': shellField,
          'purpose': {'type': 'string', 'minLength': 1, 'maxLength': 160},
          'timeoutSeconds': {'type': 'integer', 'minimum': 1, 'maximum': 300},
        },
        ['hostId', 'cwd', 'command'],
      ),
    ),
    FunctionCapability(
      'agent.output',
      Effect.query,
      (a, c) => c.origin == Origin.externalAgent && c.authority is McpCall
          ? (c.authority as McpCall).commandTool('agent.output', a.raw, c)
          : call(c, (r) async => r.readOutput(a.raw)),
      agentExposed: true,
      externalAgentExposed: true,
      inputSchema: schema(
        {
          'hostId': host,
          'handle': {'type': 'string', 'minLength': 1, 'maxLength': 128},
        },
        ['hostId', 'handle'],
      ),
    ),
    FunctionCapability(
      'agent.plan',
      Effect.query,
      (a, c) => call(c, (r) async => r.updatePlan(a.raw)),
      agentExposed: true,
      inputSchema: schema(
        {
          'steps': {
            'type': 'array',
            'minItems': 1,
            'maxItems': 12,
            'items': {
              'type': 'object',
              'properties': {
                'title': {'type': 'string', 'minLength': 1, 'maxLength': 160},
                'refs': {
                  'type': 'array',
                  'maxItems': 16,
                  'items': {'type': 'string', 'minLength': 1, 'maxLength': 128},
                },
              },
              'required': ['title'],
              'additionalProperties': false,
            },
          },
          'checks': {
            'type': 'array',
            'maxItems': 8,
            'items': {
              'type': 'object',
              'properties': {
                'id': {'type': 'string', 'pattern': r'^[A-Za-z0-9_-]{1,32}$'},
                'title': {'type': 'string', 'minLength': 1, 'maxLength': 160},
                'template': {
                  'type': 'string',
                  'enum': DiagnosticTemplate.values.map((template) => template.name).toList(),
                },
                'field': {'type': 'string', 'minLength': 1, 'maxLength': 256},
                'op': {
                  'type': 'string',
                  'enum': ['eq', 'ne', 'lt', 'le', 'gt', 'ge', 'contains'],
                },
                'value': {
                  'type': ['string', 'number', 'boolean'],
                },
              },
              'required': ['id', 'title'],
              'additionalProperties': false,
            },
          },
        },
        ['steps'],
      ),
    ),
    FunctionCapability(
      'agent.verify',
      Effect.query,
      (a, c) => call(c, (r) async => r.verifyPlanCheck(a.raw)),
      agentExposed: true,
      inputSchema: schema(
        {
          'checkId': {'type': 'string', 'pattern': r'^[A-Za-z0-9_-]{1,32}$'},
          'evidenceId': {'type': 'string', 'pattern': r'^E[1-9][0-9]{0,5}$'},
        },
        ['checkId', 'evidenceId'],
      ),
    ),
    FunctionCapability(
      'agent.compare',
      Effect.query,
      (a, c) => call(c, (r) async => r.compareEvidence(a.raw)),
      agentExposed: true,
      inputSchema: schema(
        {
          'evidenceIds': {
            'type': 'array',
            'minItems': 2,
            'maxItems': 5,
            'items': {'type': 'string', 'pattern': r'^E[1-9][0-9]{0,5}$'},
          },
          'baselineEvidenceId': {'type': 'string', 'pattern': r'^E[1-9][0-9]{0,5}$'},
        },
        ['evidenceIds', 'baselineEvidenceId'],
      ),
    ),
    FunctionCapability(
      'agent.jobs.start',
      Effect.remoteWrite,
      (a, c) => c.origin == Origin.externalAgent && c.authority is McpCall
          ? (c.authority as McpCall).commandTool('agent.jobs.start', a.raw, c)
          : call(c, (r) => r.startJob(a.raw, c)),
      agentExposed: true,
      externalAgentExposed: true,
      inputSchema: schema(
        {
          'hostId': host,
          'cwd': {'type': 'string', 'minLength': 1, 'maxLength': 2048},
          'command': {'type': 'string', 'minLength': 1, 'maxLength': 2048},
          'shell': shellField,
          'purpose': {'type': 'string', 'minLength': 1, 'maxLength': 160},
          'timeoutSeconds': {'type': 'integer', 'minimum': 1, 'maximum': 300},
        },
        ['hostId', 'cwd', 'command'],
      ),
    ),
    FunctionCapability(
      'agent.jobs.read',
      Effect.query,
      (a, c) => c.origin == Origin.externalAgent && c.authority is McpCall
          ? (c.authority as McpCall).commandTool('agent.jobs.read', a.raw, c)
          : call(c, (r) async => r.readJob(a.raw)),
      agentExposed: true,
      externalAgentExposed: true,
      inputSchema: schema(
        {
          'jobId': host,
          'offset': {'type': 'integer', 'minimum': 0},
        },
        ['jobId'],
      ),
    ),
    FunctionCapability(
      'agent.jobs.stop',
      Effect.localChange,
      (a, c) => c.origin == Origin.externalAgent && c.authority is McpCall
          ? (c.authority as McpCall).commandTool('agent.jobs.stop', a.raw, c)
          : call(c, (r) async => r.stopJob(a.raw)),
      agentExposed: true,
      externalAgentExposed: true,
      inputSchema: schema({'jobId': host}, ['jobId']),
    ),
  ];
}
