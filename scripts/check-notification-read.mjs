// Exercise production notification DTOs and cutoff-aware read projection.
import {readFile,writeFile,mkdtemp,rm} from 'node:fs/promises';
import {execFileSync} from 'node:child_process';
import {tmpdir} from 'node:os';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
const root=path.resolve(path.dirname(fileURLToPath(import.meta.url)),'..');
const source=await readFile(path.join(root,'OEMiOS/Notifications/NotificationsState.swift'),'utf8');
const dto=source.slice(source.indexOf('extension OEMAPI {'),source.indexOf('@MainActor'));
const helpers=source.slice(source.indexOf('    static func applyingRead'),source.indexOf('    private struct Event'));
const tests=String.raw`
let json = #"[{"id":"old","type":"system.submission.approved","createdAt":"2026-11-13 10:00:00","target":{},"messages":[{"id":"child","type":"system.submission.approved","createdAt":"2026-11-13T10:00:00Z","target":{}},{"id":"future-child","type":"system.submission.approved","createdAt":"2026-11-13T10:02:00Z","target":{}}]},{"id":"future","type":"system.submission.approved","createdAt":"2026-11-13T10:02:00Z","target":{}},{"id":"other","type":"community.comment.reply","createdAt":"2026-11-13T10:00:00Z","target":{}}]"#
let items = try JSONDecoder().decode([OEMAPI.Notification].self, from: Data(json.utf8))
let cutoff = "2026-11-13T10:01:00Z"
let result = NotificationRead.applyingRead(items, category: "system", ids: nil, readAt: cutoff)
precondition(result[0].readAt == cutoff)
precondition(result[0].messages![0].readAt == cutoff)
precondition(result[0].messages![1].readAt == nil, "Read-all must not mark a future child")
precondition(result[1].readAt == nil && result[2].readAt == nil, "Read-all cutoff and category must be respected")
precondition(NotificationRead.applyingRead(items, category: "system", ids: ["other"], readAt: cutoff).allSatisfy { $0.readAt == nil })
precondition(NotificationRead.applyingRead(result, category: "system", ids: ["old"], readAt: "2026-11-13T10:03:00Z")[0].readAt == cutoff, "Existing read timestamp is stable")
precondition(NotificationRead.applyingRead(items, category: "system", ids: nil, readAt: "invalid").allSatisfy { $0.readAt == nil })
print("PASS: notification category, group children, read cutoff, explicit IDs, stable timestamp and invalid event date")
`;
const dir=await mkdtemp(path.join(tmpdir(),'oem-notification-read-'));
try {
 await writeFile(path.join(dir,'main.swift'),'import Foundation\nenum OEMAPI {}\n'+dto+'\nenum NotificationRead {\n'+helpers+'\n}\n'+tests);
 execFileSync('swiftc',[path.join(dir,'main.swift'),'-o',path.join(dir,'check')],{stdio:'inherit'});
 execFileSync(path.join(dir,'check'),[],{stdio:'inherit'});
} finally {await rm(dir,{recursive:true,force:true});}
