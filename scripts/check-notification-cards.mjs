import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const require = createRequire(path.resolve(root, '../Atlos/talos/package.json'));
const { IntlMessageFormat } = require('intl-messageformat');
const read = file => readFile(path.join(root, file), 'utf8');
const [source, localization, catalogJSON] = await Promise.all([
  read('OEMiOS/Notifications/NotificationsState.swift'),
  read('OEMiOS/Resources/Assets/localization.json'),
  read('OEMiOS/Resources/Assets/catalog.json'),
]);
const { catalogs } = JSON.parse(localization);
const map = JSON.parse(catalogJSON);
assert.equal(Object.keys(catalogs).length, 22);

const approved = 'system.submission.approved';
const review = 'system.submission.needs_review';
const reply = 'community.comment.reply';
const vote = 'community.comment.vote';
const feedback = 'community.feedback.reply';
const templates = {
  [approved]: 'approved', [review]: 'needsReview', 'system.remove_request.resolved': 'removeResolved',
  [reply]: 'reply', [vote]: 'vote', [feedback]: 'feedback',
};
const feedbackReply = {
  ticket: 'OEMFB-A123',
  guildId: '123456789012345678',
  threadId: '123456789012345679',
  messageId: '123456789012345680',
  authorName: 'علي\u00b7 <rt>{author}</rt> & team',
  body: 'Quoted <replyLink>{body}</replyLink> & text\nsecond\u30fbline',
};
const now = Date.parse('2026-11-13T12:00:00Z') / 1000;
const raw = (type, patch = {}) => ({ id: type, type, createdAt: String(now), ...patch });
const messageCase = (locale, ui, item, point, overlay) => {
  const payload = item.payload ?? {};
  const response = payload.feedbackReply;
  const kind = payload.kind ?? (item.type.startsWith('community.') ? 'comment' : 'submission');
  const templateName = item.type === vote ? 'vote' : item.isMultiMsg ? 'multiple' : templates[item.type];
  const template = response ? ui['notification.feedbackReply.title'] : ui['notification.types.' + templateName];
  const subject = ui['notification.subject.' + kind];
  const subjectCap = subject.replace(/\p{L}/u, letter => letter.toLocaleUpperCase(locale));
  const count = Number(payload.messageCount) > 0 ? Math.trunc(Number(payload.messageCount)) : Math.max(1, item.messages?.length ?? 0);
  const discord = response && 'https://discord.com/channels/' + [response.guildId, response.threadId, response.messageId].join('/');
  const tag = role => parts => ({ role, text: parts.join('') });
  const values = {
    kind, subject, subjectCap, point, count, hasPoint: point ? 'yes' : 'no',
    ticket: response ? '\u2066[' + (response.ticket.startsWith('#') ? response.ticket : '#' + response.ticket) + ']\u2069' : '',
    author: response ? '\u2068' + response.authorName + '\u2069' : '',
    subjectTag: tag('subject'), pointTag: tag('point'), ticketTag: tag('ticket'),
    authorTag: tag('author'), replyLink: tag(discord ?? 'plain'),
  };
  const expected = [];
  for (const part of [new IntlMessageFormat(template, locale).format(values)].flat()) {
    const segment = typeof part === 'string' ? { role: 'plain', text: part } : part;
    if (!segment.text) continue;
    if (expected.at(-1)?.role === segment.role) expected.at(-1).text += segment.text;
    else expected.push(segment);
  }
  return { locale, overlay, item, point, expected, quote: response?.body || null, discord: discord ?? null,
    canNavigate: !response && Boolean(item.target?.markerId) && item.isMultiMsg !== true };
};
const messageCases = [];
const times = [];
for (const [locale, { ui }] of Object.entries(catalogs)) {
  for (const type of Object.keys(templates)) {
    const item = raw(type, { target: { markerId: '2100420143' }, ...(type === feedback && { payload: { feedbackReply } }) });
    messageCases.push(messageCase(locale, ui, item, '(<&{point}>, Area)'));
    if (type !== feedback) {
      const group = raw(type, { isMultiMsg: true, payload: { kind: 'image', messageCount: '5.9' }, messages: [item] });
      messageCases.push(messageCase(locale, ui, group, ''));
    }
  }
  for (const count of [1, 2, 3, 11, 21, 101, 1_000_000]) {
    messageCases.push(messageCase(locale, ui, raw(vote, { payload: { messageCount: count } }), ''));
  }
  for (const elapsed of [-5, 0, 59, 60, 3599, 3600, 86399, 86400, 2 * 86400, 6 * 86400, 7 * 86400, 400 * 86400]) {
    const seconds = Math.max(0, elapsed);
    times.push({ locale, at: String(now - elapsed), seconds });
  }
  times.push({ locale, at: 'invalid', seconds: null });
}
const turkish = {
  'notification.subject.submission': '«içerik»',
  'notification.types.approved': '<subjectTag>{subjectCap}</subjectTag>',
};
messageCases.push(messageCase('tr-TR', { ...catalogs['tr-TR'].ui, ...turkish }, raw(approved), '', turkish));
messageCases.push(messageCase('ar-SA', catalogs['ar-SA'].ui, raw(feedback, {
  payload: { feedbackReply: { ...feedbackReply, ticket: '#0123456789ABCDEF' } },
}), ''));

const valid = Object.keys(templates).map(type => raw(type, type === feedback ? { payload: { feedbackReply } } : {}));
const malformed = [
  null, 42, {}, raw('other'), raw(reply, { id: ' \n' }), raw(vote, { createdAt: ' ' }), raw(feedback),
  ...[{ ticket: 'OEMFB-A12' }, { ticket: '#0123456789abcdef' }, { ticket: 'OEMFB-A123\n' },
    { guildId: '12345' }, { threadId: '12345678901234567x' }, { messageId: '123456789012345678\n' },
    { authorName: null }, { body: 1 }].map(patch => raw(feedback, { payload: { feedbackReply: { ...feedbackReply, ...patch } } })),
];
const page = {
  items: [...valid, ...malformed, raw(vote, {
    id: 'normalization', projectedAt: '', target: 5, isMultiMsg: 'true', payload: { kind: 'audio', messageCount: ' 7.9 ' },
    messages: [null, raw(reply), raw(feedback)],
  })],
  unread: { system: -5, community: '7.8', total: -0.5 },
};
const bucket = (id, type, time, patch) => raw(type, { id, createdAt: '2026-11-13T' + time + 'Z', projectedAt: '1', ...patch });
const grouping = [
  bucket('later-vote', vote, '12:00:00', { target: { submissionId: 'a/"b' } }),
  bucket('new', vote, '11:59:59', { target: { submissionId: 'a/"b', parentSubmissionId: 'parent', markerId: 'p', poiType: 'crate', poiHash: 'new', snapshotId: '1' } }),
  bucket('old', vote, '06:00:00', { readAt: '2', target: { submissionId: 'a/"b', parentSubmissionId: 'parent', markerId: 'different', poiType: 'crate', poiHash: 'old', snapshotId: '2' } }),
  bucket('next-minute', reply, '06:01:00', { target: { parentSubmissionId: 'r' } }),
  bucket('reply', reply, '06:00:00', { target: { parentSubmissionId: 'r' } }),
  raw(reply, { id: 'legacy', projectedAt: '1', isMultiMsg: true, messages: [], target: { parentSubmissionId: 'r' } }),
  bucket('approved-1', approved, '06:00:59', { readAt: '1', payload: { kind: 'image' } }),
  bucket('approved-2', approved, '06:00:00', { readAt: '2', payload: { kind: 'image' } }),
  raw(approved, { id: 'unprojected', payload: { kind: 'image' } }),
];
const expectedVoteID = 'group:' + JSON.stringify([vote, 'a/"b', Math.floor(Date.parse(grouping[1].createdAt) / 21600000)]);

const lookupPoints = [
  ['2100420143', 'Valley_4', 'VL', 'zh-CN', (name, area) => `「${area}的${name}」`],
  ['2100420143', 'Valley_4', 'VL', 'ja-JP', (name, area) => `「${area}の${name}」`],
  ['2100420143', 'Valley_4', 'VL', 'ko-KR', (name, area) => `「${area}에 있는 ${name}」`],
  ['22800040280', 'Wuling', 'WL', 'en-US', (name, area) => `(${name}, ${area})`],
  ['23400250001', 'Wuling', 'WL', 'zh-HK', name => `「${name}」`],
].map(([id, region, code, locale, format]) => {
  const marker = map.points[region].find(point => point.id === id);
  const { game, region: regionLabels } = catalogs[locale];
  assert.ok(marker);
  const archive = map.items.find(item => item.id === marker.type).category === 'archives';
  const area = map.regions[region].areas.find(area => area.id === marker.subregion);
  const pointName = game['markerType.key.' + marker.type] ?? marker.type;
  const areaName = archive ? '' : regionLabels[code + '.sub.' + area.name + '.name'];
  assert.ok(archive || areaName);
  const strip = text => text.replace(/<ruby>([^<>]+)<rt>[^<>]+<\/rt><\/ruby>/gi, '$1');
  const expected = format(strip(pointName), strip(areaName));
  return { locale, item: raw(reply, { target: { markerId: id } }), type: marker.type,
    region, subregion: area.id, archive, pointName, areaName: archive ? 'Excluded Area' : areaName, expected };
});

const dateCases = [
  [String(now) + ' ', now * 1000], [String(now * 1000 + 123), now * 1000 + 123],
  ['2026-11-13 12:00:00', now * 1000], ['2026-11-13T12:00:00.123', now * 1000 + 123],
  ['2026-11-13T17:30:00.123+05:30', now * 1000 + 123], ['2026-11-13T07:00:00-0500', now * 1000],
  ['invalid', null], ['2026-11-13 nonsense', null], ['', null],
].map(([value, expected]) => ({ value, expected }));
const dateCutoff = String(now + 1);
const projection = [
  raw(reply, { id: 'new-projection', projectedAt: String(now + 2) }),
  raw(reply, { id: 'prior', projectedAt: dateCutoff, readAt: 'previous', messages: [
    raw(reply, { id: 'child' }),
    raw(reply, { id: 'future-child', projectedAt: String(now + 2) }),
  ] }),
  raw(reply, { id: 'old', projectedAt: dateCutoff }),
];

const tests = String.raw`
struct Input: Decodable {
    struct Run: Decodable, Equatable { let role: String; let text: String }
    struct Message: Decodable {
        let locale: String; let overlay: [String: String]?; let item: OEMAPI.Notification
        let point: String; let expected: [Run]; let quote: String?; let discord: String?; let canNavigate: Bool
    }
    struct Time: Decodable { let locale: String; let at: String; let seconds: Int? }
    struct Lookup: Decodable {
        let locale: String; let item: OEMAPI.Notification; let type: String; let region: String
        let subregion: String; let archive: Bool; let pointName: String; let areaName: String; let expected: String
    }
    struct DateCase: Decodable { let value: String; let expected: Double? }
    let ui: [String: [String: String]]
    let page: OEMAPI.Notifications
    let grouping: [OEMAPI.Notification]
    let expectedVoteID: String
    let messageCases: [Message]
    let times: [Time]
    let now: Double
    let lookupPoints: [Lookup]
    let projection: [OEMAPI.Notification]
    let dateCases: [DateCase]
    let dateCutoff: String
}
let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let input = try JSONDecoder().decode(Input.self, from: data)
let items = input.page.items
precondition(items.count == 7 && Set(items.prefix(6).map(\.type)).count == 6)
precondition(items[0].target.markerId == nil && items[0].payload?.kind == nil && items[0].messages?.isEmpty == true)
precondition(items[5].payload?.feedbackReply?.discordURL?.host() == "discord.com")
let normalization = items[6]
precondition(normalization.id == "normalization" && normalization.projectedAt == nil && normalization.isMultiMsg == false)
precondition(normalization.payload?.kind == nil && normalization.payload?.messageCount == 7)
precondition(normalization.messages?.map(\.type) == ["community.comment.reply"])
precondition(input.page.unread?.system == 0 && input.page.unread?.community == 7 && input.page.unread?.total == 7)
print("PASS: six wire types, lossy pages and children, feedback validation, counts and defaults")

let cards = NotificationCardGrouping.groupCards(input.grouping)
let single = NotificationCardGrouping.groupCards([input.grouping[1]])[0]
let group = cards[1]
precondition(single.memberIDs == ["new"] && single.id == input.expectedVoteID && group.id == single.id)
precondition(cards[0].id != group.id && cards[2].id != cards[3].id)
precondition(group.item.isMultiMsg == true && group.item.readAt == nil)
precondition(group.item.messages?.map(\.id) == ["old", "new"] && group.memberIDs == ["new"])
let shared = group.item.target
precondition(shared.markerId == nil && shared.poiHash == nil && shared.snapshotId == nil)
precondition(shared.submissionId == "a/\"b" && shared.parentSubmissionId == "parent" && shared.poiType == "crate")
precondition(cards[4].id == "legacy" && cards[4].item.isMultiMsg == true && cards[4].item.messages?.isEmpty == true)
precondition(cards[5].item.readAt == "1" && cards[5].memberIDs.isEmpty && cards[6].id == "unprojected")
print("PASS: minute and six-hour buckets, stable IDs, shared targets, read members and legacy groups")

var failures: [String] = []
for sample in input.messageCases {
    let ui = (input.ui[sample.locale] ?? [:]).merging(sample.overlay ?? [:]) { _, override in override }
    let output = NotificationFormatting.formatMessage(sample.item, point: sample.point, locale: sample.locale, ui: ui)
    let runs = output.segments.map { segment -> Input.Run in
        let role: String
        switch segment.role {
        case .plain: role = "plain"
        case .point: role = "point"
        case .subject: role = "subject"
        case .ticket: role = "ticket"
        case .author: role = "author"
        case .replyLink(let url): role = url.absoluteString
        }
        return .init(role: role, text: segment.text)
    }
    if runs != sample.expected || output.quoteBody != sample.quote ||
        output.feedbackURL?.absoluteString != sample.discord || output.canNavigateSubject != sample.canNavigate {
        failures.append("\(sample.locale)/\(sample.item.type): \(runs) != \(sample.expected)")
    }
}
let badMarkup = NotificationFormatting.formatMessage(items[0], point: "", locale: "en-US",
    ui: ["notification.types.approved": "Message <subjectTag>{subject}", "notification.subject.submission": "safe <&{value}>"])
precondition(badMarkup.segments == [.init(text: "Message safe <&{value}>", role: .plain)])
for entry in input.lookupPoints {
    let label = NotificationFormatting.pointLabel(for: entry.item, locale: entry.locale) { id in
        guard id == entry.item.target.markerId else { return nil }
        return .init(type: entry.type, region: entry.region, subregion: entry.subregion)
    } typeName: { type in
        type == entry.type ? entry.pointName : nil
    } isArchive: { type in
        type == entry.type && entry.archive
    } areaName: { region, subregion in
        region == entry.region && subregion == entry.subregion ? entry.areaName : nil
    }
    precondition(label == entry.expected, "Point label \(label) != \(entry.expected)")
}
let fallback = NotificationFormatting.pointLabel(for: input.grouping[1], locale: "zh-CN",
    findMarker: { _ in nil }, typeName: { _ in nil }, isArchive: { _ in false }, areaName: { _, _ in nil })
precondition(fallback == "「crate」")
precondition(NotificationFormatting.formatPointName(name: "<ruby>漢<rt>かん</rt></ruby>", area: "{渓谷|けいこく}", locale: "ja-JP") == "「渓谷の漢」")
precondition(NotificationFormatting.formatPointName(name: "<p=\"aa\" padding=2>س</p>", area: "ص", locale: "ar-SA") == "(س، ص)")
for entry in input.dateCases {
    let actual = NotificationsState.parseDate(entry.value).map { ($0.timeIntervalSince1970 * 1000).rounded() }
    if actual != entry.expected { failures.append("parseDate(\(entry.value)): \(String(describing: actual)) != \(String(describing: entry.expected))") }
}
for entry in input.times {
    let nowDate = Date(timeIntervalSince1970: input.now)
    let value = NotificationFormatting.formatRelativeTime(from: entry.at, now: nowDate, locale: entry.locale)
    let expected: String
    if let seconds = entry.seconds {
        let locale = Locale(identifier: entry.locale)
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        formatter.unitsStyle = .abbreviated
        formatter.dateTimeStyle = .named
        formatter.formattingContext = .beginningOfSentence
        switch seconds {
        case ..<60: expected = formatter.localizedString(from: DateComponents(second: 0))
        case ..<3600: expected = formatter.localizedString(from: DateComponents(minute: -(seconds / 60)))
        case ..<86400: expected = formatter.localizedString(from: DateComponents(hour: -(seconds / 3600)))
        case ..<(7 * 86400): expected = formatter.localizedString(from: DateComponents(day: -(seconds / 86400)))
        default:
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = locale
            let date = nowDate.addingTimeInterval(-Double(seconds))
            if calendar.component(.year, from: date) == calendar.component(.year, from: nowDate) {
                expected = date.formatted(.dateTime.locale(locale).month(.abbreviated).day())
            } else {
                expected = date.formatted(.dateTime.locale(locale).year().month(.abbreviated).day())
            }
        }
    } else {
        expected = ""
    }
    if value != expected { failures.append("\(entry.locale)/\(entry.at): \(value) != \(expected)") }
}
let iso = ISO8601DateFormatter()
iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
let yearNow = iso.date(from: "2026-01-14T12:00:00.000Z")!
for locale in Set(input.times.map(\.locale)) {
    let formatterLocale = Locale(identifier: locale)
    for (value, includesYear) in [("2025-12-31T12:00:00.123Z", true), ("2026-01-02T12:00:00.123Z", false)] {
        let date = iso.date(from: value)!
        let ms = Int64((date.timeIntervalSince1970 * 1000).rounded())
        let expected = includesYear
            ? date.formatted(.dateTime.locale(formatterLocale).year().month(.abbreviated).day())
            : date.formatted(.dateTime.locale(formatterLocale).month(.abbreviated).day())
        let direct = NotificationFormatting.formatRelativeTime(from: date, now: yearNow, locale: locale)
        precondition(direct == expected, "Date formatting disagreed at year boundary for \(locale)")
        precondition(direct == NotificationFormatting.formatRelativeTime(from: value, now: yearNow, locale: locale))
        precondition(direct == NotificationFormatting.formatRelativeTime(from: String(ms), now: yearNow, locale: locale))
        precondition(direct == NotificationFormatting.formatRelativeTime(
            from: Date(timeIntervalSince1970: Double(ms) / 1000), now: yearNow, locale: locale))
    }
    precondition(NotificationFormatting.formatRelativeTime(from: "invalid", now: yearNow, locale: locale).isEmpty)
}
let read = NotificationsState.applyingRead(input.projection, category: "community", ids: nil, readAt: input.dateCutoff)
precondition(read[0].readAt == nil && read[1].readAt == "previous" && read[2].readAt == input.dateCutoff)
precondition(read[1].messages?.map(\.readAt) == [input.dateCutoff, nil])
if !failures.isEmpty {
    for failure in failures { print(failure) }
    exit(1)
}
print("PASS: \(input.messageCases.count) IntlMessageFormat cases across 22 locales, including literal feedback and bidirectional isolates")
print("PASS: cross-region point labels, archive suppression, ruby stripping and malformed markup fallback")
print("PASS: \(input.times.count) relative times, timestamps and projected read cutoff")
print("PASS: 44 Date, fractional ISO, and millisecond parity cases across calendar-year boundaries")
`;

const coordinator = String.raw`
import Foundation
import CoreGraphics

@MainActor enum OEMAPI {
    struct Failure: Error { let status: Int? }
    static let base = URL(string: "http://127.0.0.1:1")!
    static let session = URLSession(configuration: .ephemeral)
    static var calls: [String] = []
    static var batches: [[String]] = []
    static var writesInFlight = 0
    static var peakWrites = 0
    static var appendRequests = 0
    static var reprojected = false
    static var onCommunityReadAll: (() async -> Void)?
    @TaskLocal static var owner: UUID?

    static func authenticatedRequest(url: URL) async throws -> URLRequest { URLRequest(url: url) }

    static func request<T: Decodable>(_ path: String, method: String = "GET", body: [String: String]? = nil,
                                      query: [URLQueryItem] = []) async throws -> T {
        precondition(owner != nil)
        calls.append(path)
        if path == "notify/v1/sync" { throw Failure(status: 404) }
        if path == "notify/v1/system/read-all" { throw Failure(status: 503) }
        let json: String
        switch path {
        case "notify/v1/community/messages":
            if query.contains(where: { $0.name == "cursor" }) {
                appendRequests += 1
                try await Task.sleep(for: .milliseconds(10))
                json = #"{"items":[{"id":"earlier","type":"community.comment.reply","createdAt":"2025-01-01T00:00:00Z"}],"nextCursor":"page2","unread":{"community":2,"system":1}}"#
            } else if reprojected {
                json = #"{"items":[{"id":"one","type":"community.comment.vote","createdAt":"2026-01-01T00:00:00Z","projectedAt":"2026-01-01T00:01:00Z"},{"id":"two","type":"community.comment.reply","createdAt":"2026-01-01T00:00:00Z"}],"unread":{"community":2,"system":1}}"#
            } else {
                json = #"{"items":[{"id":"one","type":"community.comment.vote","createdAt":"2026-01-01T00:00:00Z"},{"id":"two","type":"community.comment.reply","createdAt":"2026-01-01T00:00:00Z"}],"nextCursor":"page2","unread":{"community":2,"system":1}}"#
            }
        case "notify/v1/system/messages":
            json = #"{"items":[{"id":"system","type":"system.submission.approved","createdAt":"2026-01-01T00:00:00Z"}],"unread":{"community":2,"system":1}}"#
        case "notify/v1/community/read-all":
            await onCommunityReadAll?()
            json = #"{"unread":{"community":1,"system":1}}"#
        default:
            json = #"{"unread":{"community":1,"system":1}}"#
        }
        return try decode(json)
    }

    static func post<T: Decodable, Payload: Encodable>(_ path: String, payload: Payload) async throws -> T {
        precondition(owner != nil && path == "notify/v1/community/messages/read")
        writesInFlight += 1
        peakWrites = max(peakWrites, writesInFlight)
        defer { writesInFlight -= 1 }
        let ids = try JSONDecoder().decode([String: [String]].self, from: JSONEncoder().encode(payload))
        batches.append(ids["ids"]!)
        try await Task.sleep(for: .milliseconds(10))
        return try decode(#"{"unread":{"community":1,"system":1}}"#)
    }

    private static func decode<T: Decodable>(_ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }
}

@MainActor final class AccountState {
    struct User { let uid: String }
    var user: User? = User(uid: "user")
    var sessionID = UUID()

    func revalidateSession(unauthorized: UUID) async { preconditionFailure("Unexpected session challenge") }

    func withSession<T>(expected: UUID, operation: () async throws -> T) async throws -> T {
        guard sessionID == expected, user != nil else { throw CancellationError() }
        return try await OEMAPI.$owner.withValue(expected) { try await operation() }
    }
}

@main struct CoordinatorCheck {
    @MainActor static func main() async {
        let account = AccountState()
        let state = NotificationsState()
        let expected = account.sessionID
        await state.syncAndLoad(account: account, expected: expected)
        precondition(OEMAPI.calls.first == "notify/v1/sync" && OEMAPI.calls.count == 3)
        precondition(state.category == .community && state.items.count == 2 && state.unread.total == 3)
        async let pageA: Void = state.load(category: "community", more: true, account: account, expected: expected)
        async let pageB: Void = state.load(category: "community", more: true, account: account, expected: expected)
        _ = await (pageA, pageB)
        precondition(OEMAPI.appendRequests == 1 && state.nextCursor == nil && state.items.last?.id == "earlier")
        state.markVisible("one", account: account, expected: expected)
        precondition(state.items.first { $0.id == "one" }?.readAt.flatMap(NotificationsState.parseDate) != nil)
        state.consume((0..<201).map(String.init), category: .community, account: account, expected: expected)
        async let first: Void = state.flush(account: account, expected: expected)
        async let second: Void = state.flush(account: account, expected: expected)
        _ = await (first, second)
        precondition(OEMAPI.batches.map(\.count) == [100, 100, 2] && OEMAPI.peakWrites == 1)

        OEMAPI.onCommunityReadAll = {
            OEMAPI.reprojected = true
            await state.load(category: "community", account: account, expected: expected)
        }
        await state.markAllRead(account: account, expected: expected)
        precondition(OEMAPI.calls.filter { $0.hasSuffix("read-all") || $0.hasSuffix("unread-count") } ==
            ["notify/v1/community/read-all", "notify/v1/system/read-all", "notify/v1/unread-count"])
        precondition(!state.markingAll && state.unread.total == 2)
        precondition(state.items.first { $0.id == "one" }?.readAt == nil && state.items.first { $0.id == "two" }?.readAt != nil)
        state.category = .system
        state.suspend()
        precondition(state.suspended && state.items.count == 1 && state.items[0].readAt == nil && state.unread.total == 2)
        state.stop()
        precondition(state.category == .community && state.items.isEmpty && state.unread.total == 0)

        state.installFixture(.paging)
        let callCount = OEMAPI.calls.count
        let original = NotificationCardGrouping.groupCards(state.items)[0].id
        account.sessionID = UUID()
        state.stop()
        state.resume(account: account, panelOpen: true)
        await state.markAllRead(account: account, expected: account.sessionID)
        await state.load(category: "community", more: true, account: account, expected: account.sessionID)
        let group = NotificationCardGrouping.groupCards(state.items)[0]
        precondition(group.id == original && group.item.isMultiMsg == true && state.nextCursor == nil)
        precondition(state.unread.total == 0 && OEMAPI.calls.count == callCount)
        print("PASS: sync fallback, independent feeds, cursor deduplication, serialized reads, read-all snapshots and partial failure, suspension and isolated fixture paging")

        let visibility = NotificationVisibility()
        let viewport = CGRect(x: 0, y: 0, width: 100, height: 100)
        var reads: [String] = []
        func position(_ id: String, y: CGFloat) {
            visibility.update([id: CGRect(x: 0, y: y, width: 100, height: 40)], viewport: viewport) { reads.append($0) }
        }
        position("dwell", y: 80)
        try? await Task.sleep(for: .milliseconds(100))
        position("dwell", y: 81)
        try? await Task.sleep(for: .seconds(1))
        precondition(reads.isEmpty)
        position("dwell", y: 80)
        try? await Task.sleep(for: .milliseconds(1100))
        precondition(reads == ["dwell"])
        visibility.reset()
        position("up", y: 101)
        position("up", y: 90)
        position("up", y: -41)
        visibility.reset()
        position("down", y: -41)
        position("down", y: -30)
        position("down", y: 101)
        precondition(reads == ["dwell", "up", "down"])
        print("PASS: 50% dwell threshold, threshold-loss cancellation and traversal in both directions")
    }
}
`;

const dir = await mkdtemp(path.join(tmpdir(), 'oem-notification-cards-'));
try {
  const dto = source.slice(source.indexOf('extension OEMAPI {'), source.indexOf('@MainActor'));
  const helpers = source.slice(source.indexOf('    static func applyingRead'), source.indexOf('    private struct Event'));
  const main = path.join(dir, 'main.swift');
  const input = path.join(dir, 'input.json');
  const check = path.join(dir, 'check');
  const ui = Object.fromEntries(Object.entries(catalogs).map(([locale, catalog]) =>
    [locale, Object.fromEntries(Object.entries(catalog.ui).filter(([key]) => key.startsWith('notification.')))]));
  await Promise.all([
    writeFile(main, 'import Foundation\nenum OEMAPI {}\n' + dto + '\nenum NotificationsState {\n' + helpers + '\n}\n' + tests),
    writeFile(input, JSON.stringify({ page, grouping, expectedVoteID, ui, messageCases, times, now, lookupPoints, dateCases, projection, dateCutoff })),
  ]);
  execFileSync('swiftc', ['-swift-version', '6', main, path.join(root, 'OEMiOS/Notifications/NotificationFormatting.swift'),
    path.join(root, 'OEMiOS/Shared/MessageFormat.swift'), '-o', check], { stdio: 'inherit' });
  execFileSync(check, [input], { stdio: 'inherit' });
  const harness = path.join(dir, 'Coordinator.swift');
  const coordinatorCheck = path.join(dir, 'coordinator');
  const panel = await read('OEMiOS/Notifications/NotificationsPanel.swift');
  const visibility = panel.slice(panel.indexOf('@MainActor private final class NotificationVisibility'))
    .replace('@MainActor private final class', '@MainActor final class');
  await writeFile(harness, coordinator + '\n' + visibility);
  execFileSync('swiftc', ['-swift-version', '6', '-D', 'DEBUG', '-parse-as-library', harness,
    path.join(root, 'OEMiOS/Notifications/NotificationsState.swift'),
    path.join(root, 'OEMiOS/Notifications/NotificationFormatting.swift'),
    path.join(root, 'OEMiOS/Shared/MessageFormat.swift'), '-o', coordinatorCheck], { stdio: 'inherit' });
  execFileSync(coordinatorCheck, [], { stdio: 'inherit' });
} finally {
  await rm(dir, { recursive: true, force: true });
}
