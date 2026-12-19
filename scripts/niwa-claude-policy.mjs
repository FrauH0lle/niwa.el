// Node --import keeps the adapter's own entry point, managed policy and shutdown.
// Only v1 in this exact package awaits raw SDK forwarding on the query consumer.
import { readFileSync, realpathSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

const seen = new WeakMap();

function hasApiUsage(usage) {
  return !!usage && typeof usage === 'object' && !Array.isArray(usage) &&
    ['input_tokens', 'output_tokens', 'cache_read_input_tokens', 'cache_creation_input_tokens']
      .every(key => Number.isSafeInteger(usage[key]) && usage[key] >= 0);
}

async function sample(agent, { sessionId, message }, send) {
  const { id, model } = message.message ?? {};
  if (!sessionId || message.session_id !== sessionId || message.parent_tool_use_id ||
      typeof id !== 'string' || !id || typeof model !== 'string' || !model ||
      model === '<synthetic>') return;

  const session = agent.sessions[sessionId];
  const { query, models, activeTurn } = session ?? {};
  const selected = models?.currentModelId;
  if (!selected || session.queryClosed || typeof query?.getContextUsage !== 'function') return;
  // A new query's first read can precede its first inference and return a provisional window.
  if (!seen.has(query)) return void seen.set(query, new Set([id]));
  const ids = seen.get(query);
  if (ids.has(id)) return;
  ids.add(id);

  let timer;
  try {
    const usage = await Promise.race([
      query.getContextUsage({ detail: 'summary' }),
      new Promise(resolve => { timer = setTimeout(resolve, 250); }),
    ]);
    if (agent.sessions[sessionId] !== session || session.queryClosed || session.query !== query ||
        session.models?.currentModelId !== selected || session.activeTurn !== activeTurn ||
        usage?.model !== model || !Array.isArray(usage.categories)) return;

    // Queue after the SDK frame, without holding the consumer for another write.
    send('_niwa/compactPolicy', {
      sessionId, id, model,
      enabled: usage.isAutoCompactEnabled === true,
      sampled: hasApiUsage(usage.apiUsage),
      ahead: !!usage.autoWindowAhead,
      raw: usage.rawMaxTokens, threshold: usage.autoCompactThreshold,
      buffers: usage.categories.filter(c => c.kind === 'buffer').map(c => c.tokens),
    }).catch(() => {});
  } finally {
    clearTimeout(timer);
  }
}

async function install() {
  const entry = pathToFileURL(realpathSync(process.argv[1]));
  const pkg = JSON.parse(readFileSync(new URL('../package.json', entry), 'utf8'));
  if (pkg.name !== '@agentclientprotocol/claude-agent-acp' || pkg.version !== '0.118.1' ||
      !entry.pathname.endsWith('/dist/index.js')) return;

  const { ClaudeAcpAgent } = await import(new URL('./v1/acp-agent.js', entry));
  const proto = ClaudeAcpAgent?.prototype;
  const initialize = proto?.initialize;
  if (typeof initialize !== 'function') return;
  proto.initialize = function (...args) {
    const { client } = this;
    if (this.sessions && typeof client?.extNotification === 'function') {
      const send = client.extNotification.bind(client);
      Reflect.set(client, 'extNotification', (method, params) => {
        const sent = send(method, params);
        if (method === '_claude/sdkMessage' && params?.message?.type === 'assistant')
          sample(this, params, send).catch(() => {});
        return sent;
      });
    }
    return initialize.apply(this, args);
  };
}

// Missing internals must not prevent the original adapter from starting.
await install().catch(() => {});
