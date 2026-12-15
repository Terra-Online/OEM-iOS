import Foundation
import Observation

extension OEMAPI {
    struct Comment: Decodable, Identifiable {
        struct Author: Decodable {
            let nickname: String?
            let publicUid: String?
            let avatar: Int?
            let karma: Double?
            private enum CodingKeys: String, CodingKey { case nickname, publicUid, avatar, karma }
            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                nickname = try values.decodeIfPresent(String.self, forKey: .nickname)
                publicUid = try values.decodeIfPresent(String.self, forKey: .publicUid)
                let index = (try? values.decodeIfPresent(Double.self, forKey: .avatar)).flatMap { $0.isFinite && $0 >= 1 && $0 < 41 ? Int($0.rounded(.down)) : nil }
                avatar = index
                karma = try values.decodeIfPresent(Double.self, forKey: .karma)
            }
        }
        let id: String
        let type: String
        let markerId: String?
        private(set) var snapshotId: String?
        let parentId: String?
        let depth: Int?
        private(set) var content: String?
        let createdAt: String?
        let author: Author?
        var replies: [Comment]
        let replyCount: Int
        let score: Int?
        private(set) var status: String?
        let viewerVote: Int?
        let flagged: Bool?
        var translatedContent: String?
        var translationSourceLanguage: String?
        var translationStatus: String?
        var translationHidden: Bool?
        // Unknown structural variants must not accidentally expose a hidden body.
        var isPlaceholder: Bool { type != "comment" }
        var showsTranslation: Bool { translationHidden != true && translatedContent?.isEmpty == false }
        var displayText: String? {
            guard !isPlaceholder else { return nil }
            return showsTranslation ? translatedContent : content
        }
        var isReviewing: Bool { status == "pending_openai" || status == "pending_audit" }
        var canFocusFromLink: Bool { isPlaceholder || status == "active" || status == "flagged" }

        static func find(_ id: String, in nodes: [Comment]) -> Comment? {
            for node in nodes {
                if node.id == id { return node }
                if let match = find(id, in: node.replies) { return match }
            }
            return nil
        }

        fileprivate func replacingSnapshot(with latest: Comment) -> Comment {
            var comment = self
            comment.snapshotId = latest.snapshotId
            comment.content = latest.content
            comment.status = latest.status
            comment.translatedContent = nil
            comment.translationSourceLanguage = nil
            comment.translationStatus = nil
            comment.translationHidden = nil
            return comment
        }
        private enum CodingKeys: String, CodingKey {
            case id, type, markerId, snapshotId, parentId, depth, content, createdAt, author, replies, replyCount, score, status, viewerVote, flagged
            case translatedContent, translationSourceLanguage, translationStatus, translationHidden
        }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            type = try values.decodeIfPresent(String.self, forKey: .type) ?? "comment"
            markerId = try values.decodeIfPresent(String.self, forKey: .markerId)
            snapshotId = try values.decodeIfPresent(String.self, forKey: .snapshotId)
            parentId = try values.decodeIfPresent(String.self, forKey: .parentId)
            depth = try values.decodeIfPresent(Int.self, forKey: .depth)
            content = try values.decodeIfPresent(String.self, forKey: .content)
            createdAt = try values.decodeIfPresent(String.self, forKey: .createdAt)
            author = try values.decodeIfPresent(Author.self, forKey: .author)
            replies = try values.decodeIfPresent([Comment].self, forKey: .replies) ?? []
            replyCount = try values.decodeIfPresent(Int.self, forKey: .replyCount) ?? replies.count
            score = try values.decodeIfPresent(Int.self, forKey: .score)
            status = try values.decodeIfPresent(String.self, forKey: .status)
            viewerVote = try values.decodeIfPresent(Int.self, forKey: .viewerVote)
            flagged = try values.decodeIfPresent(Bool.self, forKey: .flagged)
            translatedContent = try values.decodeIfPresent(String.self, forKey: .translatedContent)
            translationSourceLanguage = try values.decodeIfPresent(String.self, forKey: .translationSourceLanguage)
            translationStatus = try values.decodeIfPresent(String.self, forKey: .translationStatus)
            translationHidden = try values.decodeIfPresent(Bool.self, forKey: .translationHidden)
        }
    }
    struct PointImage: Decodable, Identifiable {
        let id: String
        let url: String
        let content: String?
        let markerId: String?
        let snapshotId: String?
        let author: Comment.Author?
        let status: String?
        let createdAt: String?
        let upvoteCount: Int?
        let upvoted: Bool?
        let flagged: Bool?
    }
    struct SubmissionReceipt: Decodable {
        struct Submission: Decodable { let id: String; let status: String; let snapshotId: String }
        struct Duplicate: Decodable { let markerId: String; let imageCount: Int }
        let submission: Submission
        let duplicatePoi: Duplicate?
    }
    struct Translation: Decodable {
        let commentId: String
        let snapshotId: String?
        let translatedContent: String?
        let sourceLanguage: String?
        let targetLanguage: String
        let error: String?
    }
    struct Translations: Decodable { let items: [Translation] }
    struct CommentContext: Decodable {
        struct Context: Decodable {
            let targetId: String
            let path: [Comment]
            let replies: [Comment]
            let repliesTruncated: Bool

            func merging(into feed: [Comment], markerID: String, targetID: String) -> [Comment]? {
                let context = path + replies
                guard targetId == targetID, path.last?.id == targetID,
                      context.allSatisfy({ $0.markerId == markerID }) else { return nil }

                var nodes: [String: Comment] = [:]
                var ids: [String] = []
                func includeFeed(_ comments: [Comment]) {
                    for comment in comments {
                        if nodes[comment.id] == nil { ids.append(comment.id) }
                        nodes[comment.id] = comment
                        includeFeed(comment.replies)
                    }
                }
                includeFeed(feed)
                for comment in context {
                    if let existing = nodes[comment.id] {
                        let updatesVersion = existing.snapshotId != comment.snapshotId && (!existing.isReviewing || comment.isReviewing)
                        if comment.isPlaceholder || existing.isPlaceholder {
                            nodes[comment.id] = comment
                        } else if updatesVersion {
                            nodes[comment.id] = existing.replacingSnapshot(with: comment)
                        }
                    } else {
                        ids.append(comment.id)
                        nodes[comment.id] = comment
                    }
                }

                // Context replies are flat. Rebuild by submission ID so an existing
                // descendant and the same descendant in context appear only once.
                var children: [String?: [Comment]] = [:]
                for id in ids {
                    guard let comment = nodes[id] else { continue }
                    let parent = comment.parentId.flatMap { nodes[$0] == nil ? nil : $0 }
                    children[parent, default: []].append(comment)
                }
                func thread(under parent: String?) -> [Comment] {
                    (children[parent] ?? []).map { original in
                        var comment = original
                        comment.replies = thread(under: comment.id)
                        return comment
                    }
                }
                return thread(under: nil)
            }
        }
        let item: Context
    }
    struct ImageItem: Decodable { let item: PointImage }
    struct SectionFailure: Decodable, LocalizedError {
        let code: String
        let status: Int
        let message: String
        var errorDescription: String? { message }
    }
    enum CommunitySection<T: Decodable>: Decodable {
        case data(Batch<T>), failure(SectionFailure)
        private enum CodingKeys: String, CodingKey { case error }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            if let failure = try values.decodeIfPresent(SectionFailure.self, forKey: .error) { self = .failure(failure) }
            else { self = .data(try Batch<T>(from: decoder)) }
        }
    }
    struct ImageSections: Decodable { let images: CommunitySection<PointImage>; let mine: CommunitySection<PointImage> }
    struct Contribution: Decodable, Identifiable {
        struct Review: Decodable {
            struct Step: Decodable { let key: String; let at: String? }
            struct Event: Decodable, Identifiable {
                let id: String
                let snapshotId: String
                let from: String
                let to: String
                let source: String
                let note: String?
                let at: String
            }
            let events: [Event]?
            let path: [Step]
            let manual: Bool
            let published: Bool
        }
        let id: String
        let kind: String
        let markerId: String
        let poiType: String
        let content: String?
        let previewUrl: String?
        let status: String
        let snapshotId: String
        let reviewStatus: String
        let visibility: String
        let createdAt: String
        let deletedAt: String?
        let authorDeletedAt: String?
        let adminDeletedAt: String?
        let review: Review
        var canManage: Bool { deletedAt == nil && authorDeletedAt == nil && adminDeletedAt == nil && reviewStatus != "rejected" }
        var canEdit: Bool { kind == "comment" && canManage && visibility == "public" && ["active", "flagged"].contains(status) }
    }
    struct Contributions: Decodable { let items: [Contribution]; let nextCursor: String? }

    struct Batch<T: Decodable>: Decodable { let items: [T]?; let partial: Bool?; let failedMarkerIds: [String]? }
}
