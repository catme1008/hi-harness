import test from 'node:test';
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { mkdir, mkdtemp, readFile, realpath, rm, writeFile, symlink } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';
import { windowsAttachment } from '../../apps/desktop/dev/windows-attachments.mjs';

const exec = promisify(execFile);

test('Windows message images, file actions and draft copies stay within the selected roots', async (t) => {
  const tmp = await mkdtemp(join(tmpdir(), 'hh-message-files-'));
  t.after(() => rm(tmp, { recursive: true, force: true }));
  const workspace = join(tmp, 'workspace');
  const project = join(tmp, 'project');
  await Promise.all([mkdir(workspace), mkdir(project)]);
  const file = join(project, '示例 +.gif');
  const bytes = Buffer.from('R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==', 'base64');
  await writeFile(file, bytes);
  const url = new URL('http://localhost/hh-attachments/image');
  url.search = new URLSearchParams({ path: file, message: 'true' });
  const request = (roots) => windowsAttachment(null, url, workspace, () => {}, roots);
  assert.equal(
    await request([workspace, project]),
    'data:image/gif;base64,' + bytes.toString('base64'),
  );
  await assert.rejects(request([workspace]));
  url.searchParams.delete('message');
  await assert.rejects(request([workspace, project]));
  url.pathname = '/hh-attachments/add';
  const [saved] = await request([workspace, project]);
  assert.equal(saved.kind, 'image');
  assert.deepEqual(await readFile(saved.path), bytes);
  url.pathname = '/windows-host/file';
  assert.equal(await request([workspace, project]), await realpath(file));
  await symlink(project, join(workspace, 'linked'), 'junction');
  url.searchParams.set('path', join(workspace, 'linked', '示例 +.gif'));
  await assert.rejects(request([workspace]));
});

test(
  'Windows attachment import and preview round-trip in a long packaged workspace',
  { skip: process.platform !== 'win32' },
  async (t) => {
    const tmp = await mkdtemp(join(tmpdir(), 'hh-long-attachment-'));
    t.after(() => rm(tmp, { recursive: true, force: true }));
    const workspace = join(tmp, 'profile'.repeat(17), 'agent'.repeat(22));
    const bytes = Buffer.from('R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==', 'base64');
    const request = Readable.from([bytes]);
    request.headers = { 'content-type': 'application/octet-stream' };
    const url = new URL('http://localhost/hh-attachments/import');
    url.searchParams.set('name', '预览 +.gif');
    const saved = await windowsAttachment(request, url, workspace, () => {});
    assert.equal(saved.kind, 'image');
    assert.ok(saved.path.startsWith(workspace.replaceAll('\\', '/') + '/.hh-attachments/'));
    url.pathname = '/hh-attachments/image';
    url.search = new URLSearchParams({ path: saved.path });
    assert.equal(
      await windowsAttachment(null, url, workspace, () => {}),
      'data:image/gif;base64,' + bytes.toString('base64'),
    );
  },
);
test(
  'native attachments preserve GIFs and constrain reads and writes to the PA workspace',
  { skip: process.platform !== 'darwin', timeout: 120_000 },
  async () => {
    const directory = await mkdtemp(join(tmpdir(), 'hh-attachment-check-'));
    try {
      const executable = join(directory, 'check');
      await exec('xcrun', [
        'swiftc',
        'apps/desktop/native/DesktopLanguage.swift',
        'apps/desktop/native/DesktopStorage.swift',
        'apps/desktop/native/DesktopEdition.swift',
        'apps/desktop/native/RuntimeLog.swift',
        'apps/desktop/native/DesktopAttachments.swift',
        'tests/desktop/native-attachments.swift',
        '-o',
        executable,
      ]);
      for (const language of ['en', 'zh-CN']) {
        const { stdout } = await exec(executable, ['-hh.desktop.language', language]);
        assert.match(stdout, /workspace containment passed/);
        assert.ok(
          stdout.includes('native image preview ' + language + ': labels passed, zoom 125% → 100%'),
        );
        console.log(stdout.trim());
      }
    } finally {
      await rm(directory, { recursive: true, force: true });
    }
  },
);
