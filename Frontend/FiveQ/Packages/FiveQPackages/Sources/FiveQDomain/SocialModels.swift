import Foundation

public struct Profile: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let handle: String
    public let displayName: String
    public let avatarURL: URL?
    public let bio: String?
    public let contactNameDiscoverable: Bool
    public let isFollowedByViewer: Bool
    public let followerCount: Int
    public let followingCount: Int
    public let createdAt: Date

    public init(
        id: UUID,
        handle: String,
        displayName: String,
        avatarURL: URL? = nil,
        bio: String? = nil,
        contactNameDiscoverable: Bool = true,
        isFollowedByViewer: Bool = false,
        followerCount: Int = 0,
        followingCount: Int = 0,
        createdAt: Date = .now
    ) {
        self.id = id
        self.handle = handle
        self.displayName = displayName
        self.avatarURL = avatarURL
        self.bio = bio
        self.contactNameDiscoverable = contactNameDiscoverable
        self.isFollowedByViewer = isFollowedByViewer
        self.followerCount = followerCount
        self.followingCount = followingCount
        self.createdAt = createdAt
    }

    public var summary: ProfileSummary {
        ProfileSummary(
            id: id,
            handle: handle,
            displayName: displayName,
            avatarURL: avatarURL
        )
    }

    enum CodingKeys: String, CodingKey {
        case id, handle, displayName, bio, contactNameDiscoverable
        case isFollowedByViewer, followerCount, followingCount, createdAt
        case avatarURL = "avatarUrl"
    }
}

public struct ProfileInput: Codable, Equatable, Sendable {
    public let handle: String
    public let displayName: String
    public let avatarURL: URL?
    public let removeAvatar: Bool
    public let bio: String?
    public let contactNameDiscoverable: Bool

    public init(
        handle: String,
        displayName: String,
        avatarURL: URL? = nil,
        removeAvatar: Bool = false,
        bio: String? = nil,
        contactNameDiscoverable _: Bool = true
    ) {
        self.handle = handle
        self.displayName = displayName
        self.avatarURL = avatarURL
        self.removeAvatar = removeAvatar
        self.bio = bio
        // Retained in the v1 payload for compatibility. Contact-name discovery
        // applies to every profile and is no longer a user preference.
        self.contactNameDiscoverable = true
    }

    enum CodingKeys: String, CodingKey {
        case handle, displayName, removeAvatar, bio, contactNameDiscoverable
        case avatarURL = "avatarUrl"
    }
}

public struct AvatarUploadResponse: Codable, Equatable, Sendable {
    public let avatarURL: URL
    public let upload: UploadInstruction

    public init(avatarURL: URL, upload: UploadInstruction) {
        self.avatarURL = avatarURL
        self.upload = upload
    }

    enum CodingKeys: String, CodingKey {
        case avatarURL = "avatarUrl"
        case upload
    }
}

public struct FollowResult: Codable, Equatable, Sendable {
    public let profileID: UUID
    public let following: Bool

    public init(profileID: UUID, following: Bool) {
        self.profileID = profileID
        self.following = following
    }

    enum CodingKeys: String, CodingKey {
        case profileID = "profileId"
        case following
    }
}

public struct DeviceInstallationInput: Codable, Equatable, Sendable {
    public enum Environment: String, Codable, Sendable {
        case sandbox
        case production
    }

    public let deviceID: String
    public let deviceToken: String
    public let environment: Environment

    public init(
        deviceID: String,
        deviceToken: String,
        environment: Environment
    ) {
        self.deviceID = deviceID
        self.deviceToken = deviceToken
        self.environment = environment
    }

    enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case deviceToken, environment
    }
}
