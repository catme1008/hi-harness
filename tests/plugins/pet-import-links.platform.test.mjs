import assert from 'node:assert/strict';
import test from 'node:test';
import { mkdtemp, writeFile, rm, mkdir, symlink } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { promisify } from 'node:util';
import { execFile } from 'node:child_process';
const exec = promisify(execFile);
test(
  'native Pet links reject ambiguous input; local archive preserves directory and rejects links',
  { skip: process.platform !== 'darwin' },
  async (t) => {
    const root = await mkdtemp(join(tmpdir(), 'hh-pet-link-'));
    t.after(() => rm(root, { recursive: true, force: true }));
    const source = join(root, 'Probe.swift');
    await writeFile(
      source,
      `
import Foundation
struct BridgeError: Error { let code: String }
@main struct Probe {
 static func main() throws {
  let valid = "hiharness://pets/import?path=%2Ftmp%2F%E7%89%9B%E6%9D%A5%20local"
  guard case .directory(let path) = try PetAppLinkSource.parse(URL(string: valid)!, scheme: "hiharness"), path == "/tmp/牛来 local" else { fatalError("path") }
  let chatURL = PetAppLinkSource.chatImportURL(URL(string: valid)!, registered: "hiharness-dev")
  guard let chatURL, case .directory(let chatPath) = try PetAppLinkSource.parse(chatURL, scheme: "hiharness-dev"),
        chatPath == path else { fatalError("chat import") }
  guard PetAppLinkSource.chatImportURL(URL(string: valid)!, registered: nil) == nil else { fatalError("unregistered chat import") }
  for invalidChatLink in ["hiharness://settings/pets", "hiharness://pets/import?path=relative", "hiharness://pets/import?petId=11111111-1111-4111-8111-111111111111&releaseId=22222222-2222-4222-8222-222222222222"] {
   guard PetAppLinkSource.chatImportURL(URL(string: invalidChatLink)!, registered: "hiharness") == nil else { fatalError("accepted unsupported chat link") }
  }
  guard case .directory(let form) = try PetAppLinkSource.parse(URL(string: "hiharness://pets/import?path=/tmp/a+b%2Bc")!, scheme: "hiharness"), form == "/tmp/a b+c" else { fatalError("form encoding") }
  guard case .release(_, _) = try PetAppLinkSource.parse(URL(string: "hiharness://pets/import?petId=11111111-1111-4111-8111-111111111111&releaseId=22222222-2222-4222-8222-222222222222")!, scheme: "hiharness") else { fatalError("uuid") }
  for bad in ["hiharness://pets/import?path=relative", "hiharness://pets/import?path=/tmp&path=/etc", "hiharness://pets/import?petId=bad&releaseId=bad", "hiharness://pets/import?path=/tmp&petId=bad", "hiharness://pets/import?path=/tmp%00x", "hiharness://user@pets/import?path=/tmp", "hiharness://pets:80/import?path=/tmp", "hiharness://pets/import?path=/" + String(repeating: "a", count: 17000)] {
   do { _ = try PetAppLinkSource.parse(URL(string:bad)!, scheme: "hiharness"); fatalError("accepted invalid link") } catch {}
  }
  guard case .directory(_) = try PetAppLinkSource.parse(URL(string: "hiharness-dev://pets/import?path=/tmp")!, scheme: "hiharness-dev") else { fatalError("dev scheme") }
  for scheme in ["hiharness-dev", nil] as [String?] {
   do { _ = try PetAppLinkSource.parse(URL(string: valid)!, scheme: scheme); fatalError("accepted foreign scheme") } catch {}
  }
  FileHandle.standardOutput.write(try PetAppLinkSource.archiveDirectory(CommandLine.arguments[1]))
 }
}`,
    );
    const app = join(root, 'probe');
    await exec('swiftc', [
      resolve('apps/desktop/native/PetAppLink.swift'),
      resolve('apps/desktop/native/PetDefinition.swift'),
      resolve('apps/desktop/native/DesktopStorage.swift'),
      resolve('apps/desktop/native/DesktopEdition.swift'),
      resolve('apps/desktop/native/RuntimeLog.swift'),
      source,
      '-o',
      app,
    ]);
    const folder = join(root, '牛来 local');
    await mkdir(join(folder, 'assets'), { recursive: true });
    await writeFile(join(folder, 'pet.json'), '{}');
    await writeFile(join(folder, 'assets', 'pet.png'), 'fixture');
    const result = await exec(app, [folder], {
      encoding: 'buffer',
      env: { ...process.env, TMPDIR: join(root, 'deleted-external-tmpdir') },
    });
    assert.ok(result.stdout.subarray(0, 2).equals(Buffer.from('PK')));
    await rm(join(folder, 'assets', 'pet.png'));
    await symlink(join(folder, 'pet.json'), join(folder, 'assets', 'pet.png'));
    await assert.rejects(exec(app, [folder]));
  },
);
