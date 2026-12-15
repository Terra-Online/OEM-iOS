// Compile the actual private image-state helpers, not a second implementation.
// This checks stable gallery identity; native horizontal scrolling requires separate visual verification.
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const source = await readFile(path.join(root, 'OEMiOS/Community/CommunityViews.swift'), 'utf8');
const names = ['ImageSelection'];
const declarations = names.map(name => {
  // These are file-level declarations. Their terminating brace is unindented;
  // nested method/closure braces are indented and remain part of the extraction.
  const match = source.match(new RegExp(`^private (?:struct|enum) ${name}\\b[\\s\\S]*?^}`, 'm'));
  if (!match) throw new Error(`Missing production declaration: ${name}`);
  return match[0];
});

const harness = String.raw`
// Preserve a selected image across reorder; deletion falls back, an empty feed clears selection.
precondition(ImageSelection.normalize("b", ids: ["b", "a"]) == "b")
precondition(ImageSelection.normalize("b", ids: ["a", "c"]) == "a")
precondition(ImageSelection.normalize("b", ids: []) == nil)
precondition(ImageSelection.normalize(nil, ids: ["a"]) == "a")

// Network request ownership is exercised by check-community-state.mjs.

print("Passed gallery selection normalization across reorder, deletion and empty feeds")
`;

const directory = await mkdtemp(path.join(tmpdir(), 'oem-image-state-'));
try {
  const file = path.join(directory, 'check.swift');
  await writeFile(file, [
    'import Foundation',
    ...declarations,
    harness,
  ].join('\n\n'));
  console.log(`Production helpers: ${names.join(', ')}`);
  execFileSync('swift', [file], { stdio: 'inherit' });
} finally {
  await rm(directory, { recursive: true, force: true });
}
