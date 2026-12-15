import { readFile, writeFile, mkdtemp, rm } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const source = await readFile(path.join(root, 'OEMiOS/Community/CommentContent.swift'), 'utf8');
const parser = source.slice(source.indexOf('indirect enum CommentInline'), source.indexOf('\nstruct CommunityContent:'));
const { getCommentLength } = await import(pathToFileURL(path.join(root, '../Bayes/src/services/ugc/contract/commentContent.ts')));
const inputs = [
  'Plain text', '中文与😀', '<script>alert(1)</script>', ':sns_001:', ':sns_038:', ':sns_039:',
  '||first **bold**\n[link](https://example.com) :sns_001:||', '[||shortcut||](https://example.com)',
  '**bold**', '__underline__', '*italic*', '***both***', '~~strike~~', '||hidden||',
  '`code :sns_001:`', '**bold *:sns_001:***', '**bold :sns_001:**',
  '[safe](https://example.com)', '[mail](mailto:test@example.com)', '[relative](/map)',
  '[unsafe](javascript:alert)', '[bad](data:text/html,test)', '[**:sns_001:**](https://oem.re)',
  '\\:sns_001:', '\\*literal*', '\\\\:sns_002:', '***a**', 'unclosed **:sns_001:',
  ':sns_001:'.repeat(250), 'x'.repeat(501), 'a\n\nb', '**_literal_**',
];
const cases = inputs.map(source => ({ source, expected: getCommentLength(source) }));
const directory = await mkdtemp(path.join(tmpdir(), 'oem-comment-content-'));
try {
  const fixture = path.join(directory, 'cases.json');
  const script = path.join(directory, 'check.swift');
  await writeFile(fixture, JSON.stringify(cases));
  await writeFile(script, `import Foundation\n${parser}\n` + String.raw`
struct Case: Decodable { let source: String; let expected: Int }
let cases = try JSONDecoder().decode([Case].self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
for test in cases {
    let actual = CommentInline.parse(test.source).reduce(0) { $0 + $1.sourceCount }
    precondition(actual == test.expected, "Count mismatch: \(test.source.prefix(80)) => \(actual), expected \(test.expected)")
}
for unsafe in ["javascript:alert(1)", "data:text/html,test", "file:///etc/passwd"] {
    precondition(CommentInline.safeURL(unsafe) == nil, "Unsafe link accepted")
}
precondition(CommentInline.safeURL("https://oem.re/path") != nil)
precondition(CommentInline.safeURL("/map")?.host == "oem.re")
let source = "||**hidden**\n[__note__](https://secret.example) :sns_001:|| [open](https://public.example) ||other||"
let parsed = CommentInline.parse(source)
var measured: [Int: [CommentInline]] = [:]
let hidden = CommentPresentation.visible(parsed, revealed: []) { measured[$0] = $1 }
guard hidden.count == 5, case .concealed(0) = hidden[0], case .concealed(1) = hidden[4],
      case .link("https://public.example", _) = hidden[2] else {
    preconditionFailure("A concealed run leaked or an ordinary link was disabled")
}
precondition(CommentPresentation.replyPreview(source) == "… open …")
let partial = CommentPresentation.visible(parsed, revealed: [0])
guard case .format("||", let children) = partial[0], case .concealed(1) = partial[4],
      children.count == 5, case .format("**", _) = children[0], case .text("\n", _) = children[1],
      case .link("https://secret.example", let label) = children[2],
      case .format("__", _) = label.first, case .emoji("001") = children[4] else {
    preconditionFailure("Revealing one spoiler must restore its full layout and leave the other concealed")
}
precondition(measured.count == 2 && measured[0]?.map(\.sourceCount) == children.map(\.sourceCount))
let nested = "[**a||secret||b||second||**](https://private.example)"
let nestedNodes = CommentInline.parse(nested)
precondition(CommentPresentation.replyPreview(nested) == "a…b…")
guard case .format("**", let inner) = CommentPresentation.visible(nestedNodes, revealed: [1]).first,
      case .concealed(0) = inner[1],
      case .link("https://private.example", _) = CommentPresentation.visible(nestedNodes, revealed: [0, 1]).first else {
    preconditionFailure("A formatted enclosing link must wait for every concealed section")
}
print("Passed \(cases.count) comment source-length cases against Bayes, safe links and spoiler projection")
`);
  execFileSync('swift', [script, fixture], { stdio: 'inherit' });
} finally { await rm(directory, { recursive: true, force: true }); }
