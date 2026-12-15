// Reads existing local development data; never creates users or submissions.
import { readFile, writeFile, mkdtemp, rm } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const services = await readFile(path.join(root, 'OEMiOS/Community/Community.swift'), 'utf8');
const panels = await readFile(path.join(root, 'OEMiOS/Community/CommunityViews.swift'), 'utf8');
const comment = services.match(/^    struct Comment: Decodable, Identifiable \{[\s\S]*?^    }/m)?.[0];
const batch = services.match(/^    struct Batch<T: Decodable>[^\n]+/m)?.[0];
const tree = panels.match(/^private enum CommentTree \{[\s\S]*?^}/m)?.[0];
if (!comment || !batch || !tree) throw new Error('Production comment declarations were not found');
const base = process.env.OEM_API_BASE ?? 'http://localhost:8787';
const response = await fetch(new URL('/uploads/v1/comments?markerId=23400250001&scope=test&limit=50&replyLimit=10&publicOnly=1', base));
if (!response.ok) throw new Error(`Local comments returned HTTP ${response.status}`);
const payload = await response.json();
if (!Array.isArray(payload.items) || payload.partial) throw new Error('Expected a complete local comment tree');
const flatten = nodes => nodes.flatMap(node => [node, ...flatten(node.replies ?? [])]);
const expectedCount = flatten(payload.items).length;
if (!expectedCount) throw new Error('Local fixture has no comments; restore existing development data');

const tests = String.raw`
let decoder = JSONDecoder()
private let response = try decoder.decode(OEMAPI.Batch<OEMAPI.Comment>.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
private let roots = response.items ?? []
private let displayed = CommentTree.display(roots, collapsed: [])
precondition(displayed.count == Int(CommandLine.arguments[2])!, "A decoded descendant was lost")
precondition(displayed.allSatisfy { (0...2).contains($0.depth) }, "Deep replies should stop indenting, not stop rendering")
precondition(Set(displayed.map(\.id)).count == displayed.count, "Duplicate rendered comment IDs")

// A hidden parent is a structural connector, not a reason to discard its child.
let fixture = #"{"items":[{"id":"hidden","type":"placeholder","replyCount":1,"replies":[{"id":"child","type":"comment","content":"Visible reply","status":"pending_audit","author":{"nickname":"Writer","avatar":27,"karma":5},"replies":[{"id":"deep","content":"Third level"}]}]}]}"#
private let synthetic = try decoder.decode(OEMAPI.Batch<OEMAPI.Comment>.self, from: Data(fixture.utf8)).items!
private let openRows = CommentTree.display(synthetic, collapsed: [])
precondition(openRows.map(\.id) == ["hidden", "child", "deep"])
precondition(openRows.map(\.depth) == [0, 1, 2])
precondition(openRows[0].comment.isPlaceholder && openRows[0].comment.author == nil)
precondition(openRows[1].comment.isReviewing && openRows[1].comment.author?.avatar == 27)
precondition(openRows[2].comment.replies.isEmpty && openRows[2].comment.score == nil)
precondition(CommentTree.display(synthetic, collapsed: ["hidden"]).count == 3, "Hidden connectors must not hide descendants")
precondition(CommentTree.display(synthetic, collapsed: ["child"]).map(\.id) == ["hidden", "child"])
precondition(CommentTree.display(synthetic, collapsed: []).count == 3, "Expanding should restore descendants")

private let branches = try decoder.decode(OEMAPI.Batch<OEMAPI.Comment>.self, from: Data(#"{"items":[{"id":"root","replies":[{"id":"first","replies":[{"id":"nested","replies":[{"id":"capped"}]}]},{"id":"second"}]},{"id":"unrelated"}]}"#.utf8)).items!
private let branchRows = CommentTree.display(branches, collapsed: [])
precondition(branchRows.map(\.depth) == [0, 1, 2, 2, 1, 0], "The Web depth limit must not remove descendants")
precondition(branchRows[0].opensReplyBranch && branchRows[1].opensReplyBranch)
precondition(branchRows[2].continuationLevels == [1] && branchRows[2].continuesAtDepth && !branchRows[2].opensReplyBranch)
precondition(branchRows[3].continuationLevels == [1] && !branchRows[3].continuesAtDepth)
precondition(branchRows[5].continuationLevels.isEmpty && !branchRows[5].opensReplyBranch, "A guide must stop before the next top-level thread")
private let collapsedRows = CommentTree.display(branches, collapsed: ["first"])
precondition(collapsedRows.map(\.id) == ["root", "first", "second", "unrelated"] && !collapsedRows[1].opensReplyBranch)

// Absent optional metadata is allowed, but missing identity remains an error.
private let minimal = try decoder.decode(OEMAPI.Comment.self, from: Data(#"{"id":"minimal","author":null}"#.utf8))
precondition(minimal.replies.isEmpty && minimal.replyCount == 0 && minimal.author == nil)
do {
    _ = try decoder.decode(OEMAPI.Comment.self, from: Data(#"{"content":"missing identity"}"#.utf8))
    preconditionFailure("A comment without an ID must fail decoding")
} catch is DecodingError {}
print("Passed local comment decoding: \(roots.count) roots, \(displayed.count) total nodes; placeholder, optional metadata and collapse checks")
`;
const directory = await mkdtemp(path.join(tmpdir(), 'oem-comment-tree-'));
try {
  const script = path.join(directory, 'check.swift');
  const data = path.join(directory, 'comments.json');
  await writeFile(script, `import Foundation\nenum OEMAPI {\n${comment}\n${batch}\n}\n${tree}\n${tests}`);
  await writeFile(data, JSON.stringify(payload));
  execFileSync('swift', [script, data, String(expectedCount)], { stdio: 'inherit' });
} finally {
  await rm(directory, { recursive: true, force: true });
}
