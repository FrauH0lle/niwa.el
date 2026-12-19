// Installed as the temporary adapter's dist/index.js by the launch test.
import assert from 'node:assert/strict';
import { setImmediate, setTimeout as delay } from 'node:timers/promises';
import { ClaudeAcpAgent } from './v1/acp-agent.js';

const agent = new ClaudeAcpAgent();
const frames = [];
agent.client = { async extNotification(method, params) { frames.push({ method, params }); } };
const apiUsage = { input_tokens: 10, output_tokens: 0, cache_read_input_tokens: 30,
  cache_creation_input_tokens: 2 };
const summary = { model: 'sonnet', apiUsage, rawMaxTokens: 400000,
  autoCompactThreshold: 367000, isAutoCompactEnabled: true,
  categories: [{ kind: 'other', tokens: 10 }, { kind: 'buffer', tokens: 33000 }] };
let reads = 0;
const query = { async getContextUsage(options) {
  assert.deepEqual(options, { detail: 'summary' });
  reads++;
  return summary;
} };
const session = { query, models: { currentModelId: 'sonnet' } };
agent.sessions = { native: session };
assert.equal(await agent.initialize('init'), 'init');
const emit = (id, fields = {}) => agent.client.extNotification('_claude/sdkMessage', {
  sessionId: 'native', message: { type: 'assistant', session_id: 'native', ...fields,
    message: { id, model: 'sonnet', usage: { input_tokens: 10, output_tokens: 5,
      cache_read_input_tokens: 30, cache_creation_input_tokens: 2 } } },
});

await emit('one');
await setImmediate();
assert.equal(frames[0].method, '_claude/sdkMessage');
if (process.argv[2] === 'unsupported') {
  assert.equal(reads, 0);
  assert.equal(frames.length, 1);
} else {
  assert.equal(frames[1].method, '_niwa/compactPolicy');
  assert.equal(frames[1].params.sampled, true);
  await emit('one');
  await emit('nested', { parent_tool_use_id: 'parent' });
  await emit('wrong', { session_id: 'other' });
  assert.equal(reads, 1);
  for (const [id, sample] of Object.entries({
    replaced() { session.query = query; return summary; },
    detached() { agent.sessions.native = { ...session }; return summary; },
    switched() { session.models.currentModelId = 'opus'; return summary; },
    mismatch() { return { ...summary, model: 'opus' }; },
    failed() { throw Error('unavailable'); },
  })) {
    agent.sessions.native = session;
    session.models.currentModelId = 'sonnet';
    session.query = { getContextUsage: sample };
    await emit(id);
    await setImmediate();
  }
  // The adapter awaits each send. The next frame must beat a pending SDK read.
  let finish;
  session.query = { getContextUsage: () => new Promise(resolve => { finish = resolve; }) };
  const sent = emit('slow').then(() => emit('next', { parent_tool_use_id: 'parent' }));
  await setImmediate();
  assert.equal(frames.at(-1).params.message.message.id, 'next');
  await sent;
  await delay(260);
  finish(summary);
  await setImmediate();
  session.query = {};
  await emit('unsupported shape');
  assert.equal(frames.filter(f => f.method === '_claude/sdkMessage').length, 12);
  assert.equal(frames.filter(f => f.method === '_niwa/compactPolicy').length, 1);
  const { input_tokens, ...rest } = apiUsage;
  for (const [id, usage] of Object.entries({
    empty: {},
    renamed: { ...rest, inputTokens: input_tokens },
    changed: { ...apiUsage, output_tokens: '0' },
    negative: { ...apiUsage, cache_read_input_tokens: -1 },
    fractional: { ...apiUsage, cache_creation_input_tokens: 0.1 },
  })) {
    session.query = { getContextUsage: () => ({ ...summary, apiUsage: usage }) };
    await emit(id);
    await setImmediate();
    assert.equal(frames.at(-1).params.sampled, false, id);
  }
}
console.log(JSON.stringify(frames.slice(0, 2)));
