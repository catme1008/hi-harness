import assert from 'node:assert/strict';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { CodexDriver } from '@hh/harness-driver-codex';

test(
  'a Codex account lookup deadline keeps the saved API model',
  { timeout: 20_000 },
  async (t) => {
    const cwd = await mkdtemp(join(tmpdir(), 'hh-codex-account-deadline-'));
    const script = join(cwd, 'codex.mjs');
    await writeFile(
      script,
      `
import { createInterface } from 'node:readline';
function send(frame) { console.log(JSON.stringify(frame)); }
for await (const frame of createInterface({ input: process.stdin })) {
  const request = JSON.parse(frame);
  if (request.method === 'initialize') {
    send({ id: request.id, result: { userAgent: 'codex/0.1.0' } });
  } else if (request.method === 'model/list') {
    send({
      id: request.id,
      result: { data: [{ model: 'gpt-native', displayName: 'Native', isDefault: true }] },
    });
  }
}
`,
    );
    const driver = new CodexDriver({
      cwd,
      command: process.execPath,
      commandArgs: [script],
      customModels: [
        {
          id: 'local-model',
          provider: 'hh-local',
          name: 'Local API',
          protocol: 'responses',
          baseUrl: 'http://127.0.0.1:9',
        },
      ],
    });
    t.after(async () => {
      await driver.dispose();
      await rm(cwd, { recursive: true, force: true });
    });
    assert.deepEqual(await driver.listModels(), [
      { id: 'local-model', provider: 'hh-local', name: 'Local API', source: 'custom' },
    ]);
  },
);
