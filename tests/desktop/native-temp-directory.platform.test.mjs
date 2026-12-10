import test from 'node:test';
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

test(
  'native desktop resolves system user temporary directory instead of forwarding external TMPDIR',
  { skip: process.platform !== 'darwin', timeout: 60_000 },
  async (t) => {
    const directory = await mkdtemp(join(tmpdir(), 'hh-temp-dir-test-'));
    t.after(() => rm(directory, { recursive: true, force: true }));
    const binary = join(directory, 'temp-directory-check');
    const exec = promisify(execFile);
    await exec(
      'xcrun',
      [
        'swiftc',
        'apps/desktop/native/DesktopLanguage.swift',
        'apps/desktop/native/DesktopStorage.swift',
        'apps/desktop/native/DesktopEdition.swift',
        'apps/desktop/native/RuntimeLog.swift',
        'apps/desktop/native/DesktopCommand.swift',
        'tests/desktop/native-temp-directory.swift',
        '-o',
        binary,
      ],
      { signal: t.signal },
    );
    const deletedExternalTmpDir = join(directory, 'hh-deleted-external-tmpdir');
    const result = await exec(binary, ['-hh.desktop.language', 'en'], {
      signal: t.signal,
      env: {
        ...process.env,
        TMPDIR: deletedExternalTmpDir,
      },
    });
    assert.match(result.stdout, /native temp directory checks passed/);
  },
);
