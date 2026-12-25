import Foundation

public enum TitleCardTheme: String, Codable, CaseIterable, Sendable {
    case light
    case dark
    case accent
}

public enum TitleCardFont: String, Codable, CaseIterable, Sendable {
    case classic
    case rounded
    case serif
    case mono
}

public enum TitleCardAlignment: String, Codable, CaseIterable, Sendable {
    case center
    case leading
}

public enum TitleCardEntrance: String, Codable, CaseIterable, Sendable {
    case still
    case fade
    case slide
}

public enum VideoFilter: String, Codable, CaseIterable, Sendable {
    case normal
    case warm
    case cool
    case vivid
    case monochrome
}

public enum ChapterTransition: String, Codable, CaseIterable, Sendable {
    case cut
    case crossfade
    case colorDip

    /// The initial duration when choosing this style. Edits are stored on the chapter.
    public var durationMilliseconds: Int {
        switch self {
        case .cut: 0
        case .crossfade, .colorDip: FiveQLimits.defaultTransitionDurationMilliseconds
        }
    }
}

public struct TransitionAccentColor: Codable, Hashable, Sendable {
    public let red: UInt8
    public let green: UInt8
    public let blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public static let black = Self(red: 0, green: 0, blue: 0)
    public static let fiveQBlue = Self(red: 43, green: 120, blue: 183)

    public var redComponent: Double { Double(red) / 255 }
    public var greenComponent: Double { Double(green) / 255 }
    public var blueComponent: Double { Double(blue) / 255 }

    public var usesDarkForeground: Bool {
        let luminance = 0.2126 * Self.linearized(redComponent)
            + 0.7152 * Self.linearized(greenComponent)
            + 0.0722 * Self.linearized(blueComponent)
        return luminance > 0.179
    }

    private static func linearized(_ component: Double) -> Double {
        component <= 0.04045
            ? component / 12.92
            : pow((component + 0.055) / 1.055, 2.4)
    }
}

public struct LocalMediaReference: Codable, Hashable, Sendable {
    public let relativePath: String
    public let originalFilename: String?

    public init(relativePath: String, originalFilename: String? = nil) {
        self.relativePath = relativePath
        self.originalFilename = originalFilename
    }
}

public struct NormalizedCrop: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public static let fullFrame = Self(x: 0, y: 0, width: 1, height: 1)

    public var isValid: Bool {
        [x, y, width, height].allSatisfy(\.isFinite)
            && x >= 0
            && y >= 0
            && width > 0
            && height > 0
            && x + width <= 1
            && y + height <= 1
    }
}

public struct ClipEdit: Codable, Hashable, Sendable {
    public let source: LocalMediaReference
    public var trimStartMilliseconds: Int
    public var trimEndMilliseconds: Int
    public let sourceDurationMilliseconds: Int?
    public var filter: VideoFilter
    public var crop: NormalizedCrop
    /// Older drafts use their saved crop with black bars when needed.
    public var fitToFrame: Bool?
    public var backgroundColor: TransitionAccentColor?

    public init(
        source: LocalMediaReference,
        trimStartMilliseconds: Int = 0,
        trimEndMilliseconds: Int,
        sourceDurationMilliseconds: Int? = nil,
        filter: VideoFilter = .normal,
        crop: NormalizedCrop = .fullFrame,
        fitToFrame: Bool? = nil,
        backgroundColor: TransitionAccentColor? = nil
    ) {
        self.source = source
        self.trimStartMilliseconds = trimStartMilliseconds
        self.trimEndMilliseconds = trimEndMilliseconds
        self.sourceDurationMilliseconds = sourceDurationMilliseconds
        self.filter = filter
        self.crop = crop
        self.fitToFrame = fitToFrame
        self.backgroundColor = backgroundColor
    }

    public var durationMilliseconds: Int {
        max(0, trimEndMilliseconds - trimStartMilliseconds)
    }

    /// Keeps the current value inside a Slider's range while allowing a
    /// shortened clip to expand again up to its source or chapter limit.
    public func trimEndUpperBound(maximumClipDurationMilliseconds: Int) -> Int {
        let currentEnd = max(trimStartMilliseconds, trimEndMilliseconds)
        let sourceEnd = max(currentEnd, sourceDurationMilliseconds ?? currentEnd)
        let durationLimitedEnd = trimStartMilliseconds
            + max(0, maximumClipDurationMilliseconds)
        return max(currentEnd, min(sourceEnd, durationLimitedEnd))
    }
}

public struct MusicSelection: Codable, Hashable, Sendable {
    public enum Source: String, Codable, Sendable {
        case bundled
        case catalog
    }

    public let trackID: UUID
    /// Drafts written before the offline library only referenced the server catalog.
    public let source: Source?
    public var cueMilliseconds: Int
    public var musicVolume: Double
    public var originalAudioVolume: Double

    public init(
        trackID: UUID,
        source: Source? = nil,
        cueMilliseconds: Int = 0,
        musicVolume: Double = 0.35,
        originalAudioVolume: Double = 1
    ) {
        self.trackID = trackID
        self.source = source
        self.cueMilliseconds = cueMilliseconds
        self.musicVolume = musicVolume
        self.originalAudioVolume = originalAudioVolume
    }
}

public struct EditChapter: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let questionID: UUID
    public let questionText: String
    public let asker: ProfileSummary
    public var clip: ClipEdit?
    public var titleCardDurationMilliseconds: Int
    public var theme: TitleCardTheme
    // Optional so existing drafts keep their original type and shared accent.
    // These choices are baked into the video, not the publish manifest.
    public var titleColor: TransitionAccentColor?
    public var titleFont: TitleCardFont?
    public var titleAlignment: TitleCardAlignment?
    public var titleEntrance: TitleCardEntrance?
    public var transition: ChapterTransition {
        didSet {
            if transition == .cut { transitionDurationOverrideMilliseconds = nil }
        }
    }
    // Older drafts omit this field and retain the duration of their original style.
    private var transitionDurationOverrideMilliseconds: Int?
    public var transitionDurationMilliseconds: Int {
        get { transition == .cut ? 0 : transitionDurationOverrideMilliseconds ?? transition.durationMilliseconds }
        set {
            transitionDurationOverrideMilliseconds = transition == .cut || newValue == transition.durationMilliseconds
                ? nil : newValue
        }
    }

    public var hasValidTransitionDuration: Bool {
        let duration = transitionDurationMilliseconds
        if transition == .cut { return duration == 0 }
        return (FiveQLimits.minimumTransitionDurationMilliseconds ... FiveQLimits.maximumTransitionDurationMilliseconds)
            .contains(duration) && duration.isMultiple(of: FiveQLimits.transitionDurationStepMilliseconds)
    }

    public var transitionAccentColor: TransitionAccentColor
    public var music: MusicSelection?
    public var coverFrameMilliseconds: Int

    public init(
        id: UUID = UUID(),
        questionID: UUID,
        questionText: String,
        asker: ProfileSummary,
        clip: ClipEdit? = nil,
        titleCardDurationMilliseconds: Int = 3_000,
        theme: TitleCardTheme = .dark,
        titleColor: TransitionAccentColor? = nil,
        titleFont: TitleCardFont? = nil,
        titleAlignment: TitleCardAlignment? = nil,
        titleEntrance: TitleCardEntrance? = nil,
        transition: ChapterTransition = .cut,
        transitionDurationMilliseconds: Int? = nil,
        transitionAccentColor: TransitionAccentColor = .fiveQBlue,
        music: MusicSelection? = nil,
        coverFrameMilliseconds: Int = 0
    ) {
        self.id = id
        self.questionID = questionID
        self.questionText = questionText
        self.asker = asker
        self.clip = clip
        self.titleCardDurationMilliseconds = titleCardDurationMilliseconds
        self.theme = theme
        self.titleColor = titleColor
        self.titleFont = titleFont
        self.titleAlignment = titleAlignment
        self.titleEntrance = titleEntrance
        self.transition = transition
        self.transitionAccentColor = transitionAccentColor
        self.music = music
        self.coverFrameMilliseconds = coverFrameMilliseconds
        if let transitionDurationMilliseconds {
            self.transitionDurationMilliseconds = transitionDurationMilliseconds
        }
    }

    public var resolvedTitleAlignment: TitleCardAlignment { titleAlignment ?? .leading }

    public var resolvedTitleColor: TransitionAccentColor {
        titleColor ?? transitionAccentColor
    }

    public var totalDurationMilliseconds: Int {
        titleCardDurationMilliseconds
            + (clip?.durationMilliseconds ?? 0)
            + transitionDurationMilliseconds
    }
}

public struct EditRecipe: Codable, Hashable, Identifiable, Sendable {
    public static let currentVersion = 2

    public let id: UUID
    public let version: Int
    public var chapters: [EditChapter]
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        version: Int = Self.currentVersion,
        chapters: [EditChapter] = [],
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.version = version
        self.chapters = chapters
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// The ending belongs to the movie, never to a question or its cover time.
    public var renderedDurationMilliseconds: Int {
        guard !chapters.isEmpty else { return 0 }
        return chapters.reduce(FiveQLimits.endCardDurationMilliseconds) { $0 + $1.totalDurationMilliseconds }
    }

    public func validationErrors() -> [EditRecipeValidationError] {
        var errors: [EditRecipeValidationError] = []
        if chapters.isEmpty || chapters.count > FiveQLimits.maximumQuestionsPerReel {
            errors.append(.invalidChapterCount)
        }
        if Set(chapters.map(\.questionID)).count != chapters.count {
            errors.append(.duplicateQuestion)
        }
        for chapter in chapters {
            if chapter.clip == nil { errors.append(.missingClip(chapter.id)) }
            if let clip = chapter.clip, !clip.crop.isValid {
                errors.append(.invalidCrop(chapter.id))
            }
            if !(FiveQLimits.minimumTitleCardDurationMilliseconds ... FiveQLimits.maximumTitleCardDurationMilliseconds)
                .contains(chapter.titleCardDurationMilliseconds)
            {
                errors.append(.invalidTitleDuration(chapter.id))
            }
            if !chapter.hasValidTransitionDuration {
                errors.append(.invalidTransitionDuration(chapter.id))
            }
            if chapter.totalDurationMilliseconds > FiveQLimits.maximumChapterDurationMilliseconds {
                errors.append(.chapterTooLong(chapter.id))
            }
        }
        if renderedDurationMilliseconds > FiveQLimits.maximumReelDurationMilliseconds {
            errors.append(.reelTooLong)
        }
        return errors
    }

    public func timeline() -> [ChapterTimeline] {
        var reelOffset = 0
        return chapters.map { chapter in
            let title = MillisecondRange(
                start: reelOffset,
                duration: chapter.titleCardDurationMilliseconds
            )
            let answer = MillisecondRange(
                start: title.end,
                duration: chapter.clip?.durationMilliseconds ?? 0
            )
            let transition = MillisecondRange(
                start: answer.end,
                duration: chapter.transitionDurationMilliseconds
            )
            let result = ChapterTimeline(
                chapterID: chapter.id,
                chapterStartMilliseconds: reelOffset,
                titleRange: title,
                answerRange: answer,
                transitionRange: transition
            )
            reelOffset += result.chapterDurationMilliseconds
            return result
        }
    }
}

public enum EditRecipeValidationError: Error, Equatable, Sendable {
    case invalidChapterCount
    case duplicateQuestion
    case missingClip(UUID)
    case invalidCrop(UUID)
    case invalidTitleDuration(UUID)
    case invalidTransitionDuration(UUID)
    case chapterTooLong(UUID)
    case reelTooLong
}

public struct MillisecondRange: Codable, Hashable, Sendable {
    public let start: Int
    public let duration: Int

    public init(start: Int, duration: Int) {
        self.start = start
        self.duration = max(0, duration)
    }

    public var end: Int { start + duration }
}

public struct ChapterTimeline: Codable, Hashable, Identifiable, Sendable {
    public let chapterID: UUID
    public let chapterStartMilliseconds: Int
    public let titleRange: MillisecondRange
    public let answerRange: MillisecondRange
    public let transitionRange: MillisecondRange

    public var id: UUID { chapterID }
    public var chapterDurationMilliseconds: Int {
        titleRange.duration + answerRange.duration + transitionRange.duration
    }

    public init(
        chapterID: UUID,
        chapterStartMilliseconds: Int,
        titleRange: MillisecondRange,
        answerRange: MillisecondRange,
        transitionRange: MillisecondRange
    ) {
        self.chapterID = chapterID
        self.chapterStartMilliseconds = chapterStartMilliseconds
        self.titleRange = titleRange
        self.answerRange = answerRange
        self.transitionRange = transitionRange
    }
}

public struct PublishChapterManifest: Codable, Equatable, Sendable {
    public let position: Int
    public let questionID: UUID
    public let titleCardDurationMilliseconds: Int
    public let answerDurationMilliseconds: Int
    public let transitionDurationMilliseconds: Int
    public let totalDurationMilliseconds: Int
    public let theme: TitleCardTheme
    public let transition: ChapterTransition
    public let transitionAccentColor: TransitionAccentColor
    public let musicTrackID: UUID?
    public let coverFrameMilliseconds: Int

    public init(position: Int, chapter: EditChapter) {
        self.position = position
        questionID = chapter.questionID
        titleCardDurationMilliseconds = chapter.titleCardDurationMilliseconds
        answerDurationMilliseconds = chapter.clip?.durationMilliseconds ?? 0
        transitionDurationMilliseconds = chapter.transitionDurationMilliseconds
        totalDurationMilliseconds = chapter.totalDurationMilliseconds
        theme = chapter.theme
        transition = chapter.transition
        transitionAccentColor = chapter.transitionAccentColor
        // Local music is mixed into the uploaded audio. Only catalog tracks
        // have a server-side audio_tracks record to reference.
        musicTrackID = chapter.music.flatMap { $0.source == .bundled ? nil : $0.trackID }
        coverFrameMilliseconds = chapter.coverFrameMilliseconds
    }

    enum CodingKeys: String, CodingKey {
        case position, theme, transition, transitionAccentColor
        case questionID = "questionId"
        case titleCardDurationMilliseconds = "titleCardDurationMs"
        case answerDurationMilliseconds = "answerDurationMs"
        case transitionDurationMilliseconds = "transitionDurationMs"
        case totalDurationMilliseconds = "totalDurationMs"
        case musicTrackID = "musicTrackId"
        case coverFrameMilliseconds = "coverFrameMs"
    }

    // The validation worker matches these IDs against PostgreSQL uuid::text.
    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(position, forKey: .position)
        try fields.encode(questionID.uuidString.lowercased(), forKey: .questionID)
        try fields.encode(titleCardDurationMilliseconds, forKey: .titleCardDurationMilliseconds)
        try fields.encode(answerDurationMilliseconds, forKey: .answerDurationMilliseconds)
        try fields.encode(transitionDurationMilliseconds, forKey: .transitionDurationMilliseconds)
        try fields.encode(totalDurationMilliseconds, forKey: .totalDurationMilliseconds)
        try fields.encode(theme, forKey: .theme)
        try fields.encode(transition, forKey: .transition)
        try fields.encode(transitionAccentColor, forKey: .transitionAccentColor)
        try fields.encodeIfPresent(musicTrackID?.uuidString.lowercased(), forKey: .musicTrackID)
        try fields.encode(coverFrameMilliseconds, forKey: .coverFrameMilliseconds)
    }
}
