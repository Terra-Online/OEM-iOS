import Foundation

struct NotificationCardItem: Identifiable {
    let item: OEMAPI.Notification
    let memberIDs: [String]
    var id: String { item.id }
}

enum NotificationCardGrouping {
    static func groupCards(_ items: [OEMAPI.Notification]) -> [NotificationCardItem] {
        var orderedKeys: [String] = []
        var groups: [String: [OEMAPI.Notification]] = [:]
        for item in items {
            let id = groupID(item) ?? item.id
            if groups[id] == nil { orderedKeys.append(id) }
            groups[id, default: []].append(item)
        }

        return orderedKeys.compactMap { id in
            guard let members = groups[id], var item = members.first else { return nil }
            item.id = id
            if members.count == 1 {
                return NotificationCardItem(item: item, memberIDs: [members[0].id])
            }
            let fields: [WritableKeyPath<OEMAPI.Notification.Target, String?>] = [
                \.submissionId, \.parentSubmissionId, \.markerId, \.poiHash, \.poiType, \.snapshotId
            ]
            for field in fields {
                let value = item.target[keyPath: field]
                if members.contains(where: { $0.target[keyPath: field] != value }) {
                    item.target[keyPath: field] = nil
                }
            }
            let unread = members.filter { $0.readAt == nil }
            if !unread.isEmpty { item.readAt = nil }
            item.isMultiMsg = true
            item.messages = Array(members.reversed())
            return NotificationCardItem(item: item, memberIDs: unread.map(\.id))
        }
    }

    private static func groupID(_ item: OEMAPI.Notification) -> String? {
        guard item.projectedAt != nil, item.isMultiMsg != true,
              let date = NotificationsState.parseDate(item.createdAt) else { return nil }
        let subject: String?
        let window: Double
        switch item.type {
        case "community.comment.vote": subject = item.target.submissionId; window = 6 * 3600
        case "community.comment.reply": subject = item.target.parentSubmissionId; window = 60
        case "system.submission.approved", "system.submission.needs_review": subject = item.payload?.kind; window = 60
        default: return nil
        }
        guard let subject, !subject.isEmpty,
              let bytes = try? JSONSerialization.data(withJSONObject: [item.type, subject, floor(date.timeIntervalSince1970 / window)],
                                                     options: [.withoutEscapingSlashes]) else { return nil }
        return "group:" + String(decoding: bytes, as: UTF8.self)
    }
}

struct FormattedNotification {
    struct Segment: Equatable {
        enum Role: Equatable {
            case plain, subject, point, ticket, replyLink(URL), author
        }

        let text: String
        let role: Role
    }

    let segments: [Segment]
    let quoteBody: String?
    let feedbackURL: URL?
    let canNavigateSubject: Bool
}

enum NotificationFormatting {
    struct Marker {
        let type: String
        let region: String
        let subregion: String?
    }

    static func pointLabel(for item: OEMAPI.Notification, locale: String,
                           findMarker: (String) -> Marker?,
                           typeName: (String) -> String?,
                           isArchive: (String) -> Bool,
                           areaName: (String, String) -> String?) -> String {
        let marker = item.target.markerId.flatMap(findMarker)
        guard let type = item.target.poiType ?? marker?.type else { return "" }
        let name = typeName(type) ?? type
        guard !name.isEmpty else { return "" }
        if !isArchive(type), let marker, let subregion = marker.subregion {
            return formatPointName(name: name, area: areaName(marker.region, subregion) ?? "", locale: locale)
        }
        return formatPointName(name: name, area: "", locale: locale)
    }

    static func formatPointName(name: String, area: String, locale: String) -> String {
        let name = plainRubyText(name)
        let area = plainRubyText(area)
        switch locale.split(separator: "-").first?.lowercased() {
        case "zh": return area.isEmpty ? "「\(name)」" : "「\(area)的\(name)」"
        case "ja": return area.isEmpty ? "「\(name)」" : "「\(area)の\(name)」"
        case "ko": return area.isEmpty ? "「\(name)」" : "「\(area)에 있는 \(name)」"
        case "ar": return "(" + name + (area.isEmpty ? "" : "، " + area) + ")"
        default: return "(" + name + (area.isEmpty ? "" : ", " + area) + ")"
        }
    }

    private static func plainRubyText(_ text: String) -> String {
        text.replacingOccurrences(of: #"<p="[^"<>]+"(?:\s+padding=\d+)?\s*>([^<>]+)</p>"#,
                                  with: "$1", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"<ruby>([^<>]+)<rt>[^<>]+</rt></ruby>"#,
                                  with: "$1", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\{([^{}|]+)\|[^{}|]+\}"#, with: "$1", options: .regularExpression)
    }

    static func formatRelativeTime(from createdAt: String, now: Date, locale: String) -> String {
        guard let date = NotificationsState.parseDate(createdAt) else { return "" }
        return formatRelativeTime(from: date, now: now, locale: locale)
    }

    static func formatRelativeTime(from date: Date, now: Date, locale: String) -> String {
        let elapsed = max(0, floor(now.timeIntervalSince(date)))
        let resolvedLocale = Locale(identifier: locale)
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = resolvedLocale
        formatter.unitsStyle = .abbreviated
        formatter.dateTimeStyle = .named
        formatter.formattingContext = .beginningOfSentence
        switch elapsed {
        case ..<60:
            return formatter.localizedString(from: DateComponents(second: 0))
        case ..<3600:
            return formatter.localizedString(from: DateComponents(minute: -Int(elapsed / 60)))
        case ..<86400:
            return formatter.localizedString(from: DateComponents(hour: -Int(elapsed / 3600)))
        case ..<(7 * 86400):
            return formatter.localizedString(from: DateComponents(day: -Int(elapsed / 86400)))
        default:
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = resolvedLocale
            if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
                return date.formatted(.dateTime.locale(resolvedLocale).month(.abbreviated).day())
            }
            return date.formatted(.dateTime.locale(resolvedLocale).year().month(.abbreviated).day())
        }
    }

    static func formatMessage(_ item: OEMAPI.Notification, point: String, locale: String,
                              ui: [String: String]) -> FormattedNotification {
        if item.type == "community.feedback.reply", let reply = item.payload?.feedbackReply {
            let ticket = reply.ticket.hasPrefix("#") ? reply.ticket : "#" + reply.ticket
            let values = ["ticket": escape("\u{2066}[\(ticket)]\u{2069}"),
                          "author": escape("\u{2068}\(reply.authorName)\u{2069}")]
            let template = ui["notification.feedbackReply.title"] ?? ""
            let text = MessageFormat.render(template, locale: locale, values: values)
            return FormattedNotification(segments: segments(text, feedbackURL: reply.discordURL),
                                         quoteBody: reply.body.isEmpty ? nil : reply.body,
                                         feedbackURL: reply.discordURL, canNavigateSubject: false)
        }

        let kind: String
        switch item.payload?.kind {
        case "image": kind = "image"
        case "comment": kind = "comment"
        default: kind = item.category == "community" ? "comment" : "submission"
        }
        let templateName: String
        switch item.type {
        case "community.comment.vote": templateName = "vote"
        case _ where item.isMultiMsg == true: templateName = "multiple"
        case "system.submission.approved": templateName = "approved"
        case "system.remove_request.resolved": templateName = "removeResolved"
        case "community.comment.reply": templateName = "reply"
        default: templateName = "needsReview"
        }
        let subject = ui["notification.subject." + kind] ?? kind
        let count = item.payload?.messageCount.flatMap { $0 > 0 ? $0 : nil } ?? max(1, item.messages?.count ?? 0)
        let values = ["kind": kind, "subject": escape(subject), "subjectCap": escape(capitalize(subject, locale: locale)),
                      "point": escape(point), "hasPoint": point.isEmpty ? "no" : "yes", "count": String(count)]
        let text = MessageFormat.render(ui["notification.types." + templateName] ?? "", locale: locale, values: values)
        return FormattedNotification(segments: segments(text, feedbackURL: nil), quoteBody: nil, feedbackURL: nil,
                                     canNavigateSubject: item.target.markerId != nil && item.isMultiMsg != true)
    }

    private static func capitalize(_ value: String, locale: String) -> String {
        guard let letter = value.range(of: #"\p{L}"#, options: .regularExpression) else { return value }
        return value.replacingCharacters(in: letter, with: value[letter].uppercased(with: Locale(identifier: locale)))
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "{", with: "&#123;")
            .replacingOccurrences(of: "}", with: "&#125;")
            .replacingOccurrences(of: "\r", with: "&#13;")
    }

    private static func segments(_ text: String, feedbackURL: URL?) -> [FormattedNotification.Segment] {
        let reader = SegmentReader(feedbackURL: feedbackURL)
        let parser = XMLParser(data: Data("<notification>\(text)</notification>".utf8))
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        if parser.parse() { return reader.segments }
        let plain = text.replacingOccurrences(of: #"</?[A-Za-z][^>]*>?"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "&#13;", with: "\r")
            .replacingOccurrences(of: "&#125;", with: "}")
            .replacingOccurrences(of: "&#123;", with: "{")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
        return plain.isEmpty ? [] : [.init(text: plain, role: .plain)]
    }

    private final class SegmentReader: NSObject, XMLParserDelegate {
        typealias Segment = FormattedNotification.Segment
        let feedbackURL: URL?
        var segments: [Segment] = []
        private var roles: [Segment.Role] = []

        init(feedbackURL: URL?) { self.feedbackURL = feedbackURL }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String]) {
            let role: Segment.Role
            switch elementName {
            case "subjectTag": role = .subject
            case "pointTag": role = .point
            case "ticketTag": role = .ticket
            case "replyLink": role = feedbackURL.map(Segment.Role.replyLink) ?? .plain
            case "authorTag": role = .author
            default: role = roles.last ?? .plain
            }
            roles.append(role)
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            _ = roles.popLast()
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            let role = roles.last ?? .plain
            if let last = segments.last, last.role == role {
                segments[segments.count - 1] = Segment(text: last.text + string, role: role)
            } else if !string.isEmpty {
                segments.append(Segment(text: string, role: role))
            }
        }
    }
}
