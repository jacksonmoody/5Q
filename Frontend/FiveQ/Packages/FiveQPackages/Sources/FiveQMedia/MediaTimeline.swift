import Foundation
import FiveQDomain

public struct CompositionTimeline: Equatable, Sendable {
    public let chapters: [ChapterTimeline]
    public let durationMilliseconds: Int

    public init(chapters: [ChapterTimeline], durationMilliseconds: Int) {
        self.chapters = chapters
        self.durationMilliseconds = durationMilliseconds
    }
}

public enum MediaTimelineValidationError: Error, Equatable, Sendable {
    case unsupportedRecipeVersion(Int)
    case invalidChapterCount(Int)
    case duplicateQuestion(UUID)
    case missingClip(UUID)
    case unsafeMediaPath(UUID)
    case invalidTrim(UUID)
    case invalidCrop(UUID)
    case invalidTitleDuration(UUID)
    case invalidTransitionDuration(UUID)
    case invalidCoverFrame(UUID)
    case invalidMusicCue(UUID)
    case invalidMixLevel(UUID)
    case chapterTooLong(chapterID: UUID, durationMilliseconds: Int)
    case reelTooLong(Int)
}

extension MediaTimelineValidationError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .unsupportedRecipeVersion(version):
            "Edit recipe version \(version) is not supported."
        case let .invalidChapterCount(count):
            "A video must contain one to five chapters; this recipe contains \(count)."
        case let .duplicateQuestion(questionID):
            "Question \(questionID) appears more than once in the recipe."
        case let .missingClip(chapterID):
            "Chapter \(chapterID) does not have an answer clip."
        case let .unsafeMediaPath(chapterID):
            "Chapter \(chapterID) contains an unsafe local-media path."
        case let .invalidTrim(chapterID):
            "Chapter \(chapterID) has an invalid clip trim range."
        case let .invalidCrop(chapterID):
            "Chapter \(chapterID) has an invalid normalized crop rectangle."
        case let .invalidTitleDuration(chapterID):
            "Chapter \(chapterID) has an invalid title-card duration."
        case .invalidTransitionDuration:
            "Choose a transition duration from 0.1 to 2.0 seconds."
        case let .invalidCoverFrame(chapterID):
            "Chapter \(chapterID) has a cover frame outside its trimmed answer."
        case let .invalidMusicCue(chapterID):
            "Chapter \(chapterID) has a negative music cue."
        case let .invalidMixLevel(chapterID):
            "Chapter \(chapterID) has an audio level outside zero through one."
        case let .chapterTooLong(chapterID, duration):
            "Chapter \(chapterID) is \(duration) ms; title, answer, and transition together may not exceed 60000 ms."
        case let .reelTooLong(duration):
            "The video is \(duration) ms; it may not exceed 300000 ms."
        }
    }
}

/// Produces the canonical client timeline used by preview, export, and the
/// frozen publish manifest. Transition time is deliberately additive: the
/// chapter limit covers title + answer + transition exactly as the API does.
public enum MediaTimelineBuilder {
    public static func build(for recipe: EditRecipe) throws -> CompositionTimeline {
        guard recipe.version == EditRecipe.currentVersion else {
            throw MediaTimelineValidationError.unsupportedRecipeVersion(recipe.version)
        }
        guard (1 ... FiveQLimits.maximumQuestionsPerReel).contains(recipe.chapters.count) else {
            throw MediaTimelineValidationError.invalidChapterCount(recipe.chapters.count)
        }

        var seenQuestions: Set<UUID> = []
        var timelines: [ChapterTimeline] = []
        var cursor = 0

        for chapter in recipe.chapters {
            guard seenQuestions.insert(chapter.questionID).inserted else {
                throw MediaTimelineValidationError.duplicateQuestion(chapter.questionID)
            }
            guard let clip = chapter.clip else {
                throw MediaTimelineValidationError.missingClip(chapter.id)
            }
            guard isSafeRelativePath(clip.source.relativePath) else {
                throw MediaTimelineValidationError.unsafeMediaPath(chapter.id)
            }
            guard clip.trimStartMilliseconds >= 0,
                  clip.trimEndMilliseconds > clip.trimStartMilliseconds
            else {
                throw MediaTimelineValidationError.invalidTrim(chapter.id)
            }
            guard clip.crop.isValid else {
                throw MediaTimelineValidationError.invalidCrop(chapter.id)
            }
            guard (FiveQLimits.minimumTitleCardDurationMilliseconds ... FiveQLimits.maximumTitleCardDurationMilliseconds)
                .contains(chapter.titleCardDurationMilliseconds)
            else {
                throw MediaTimelineValidationError.invalidTitleDuration(chapter.id)
            }
            guard chapter.hasValidTransitionDuration else {
                throw MediaTimelineValidationError.invalidTransitionDuration(chapter.id)
            }
            guard (0 ..< clip.durationMilliseconds).contains(chapter.coverFrameMilliseconds) else {
                throw MediaTimelineValidationError.invalidCoverFrame(chapter.id)
            }
            if let music = chapter.music {
                guard music.cueMilliseconds >= 0 else {
                    throw MediaTimelineValidationError.invalidMusicCue(chapter.id)
                }
                guard (0 ... 1).contains(music.musicVolume),
                      (0 ... 1).contains(music.originalAudioVolume),
                      music.musicVolume.isFinite,
                      music.originalAudioVolume.isFinite
                else {
                    throw MediaTimelineValidationError.invalidMixLevel(chapter.id)
                }
            }

            let title = MillisecondRange(
                start: cursor,
                duration: chapter.titleCardDurationMilliseconds
            )
            let answer = MillisecondRange(
                start: title.end,
                duration: clip.durationMilliseconds
            )
            let transition = MillisecondRange(
                start: answer.end,
                duration: chapter.transitionDurationMilliseconds
            )
            let duration = transition.end - cursor
            guard duration <= FiveQLimits.maximumChapterDurationMilliseconds else {
                throw MediaTimelineValidationError.chapterTooLong(
                    chapterID: chapter.id,
                    durationMilliseconds: duration
                )
            }

            timelines.append(
                ChapterTimeline(
                    chapterID: chapter.id,
                    chapterStartMilliseconds: cursor,
                    titleRange: title,
                    answerRange: answer,
                    transitionRange: transition
                )
            )
            cursor = transition.end
        }

        guard cursor <= FiveQLimits.maximumReelDurationMilliseconds else {
            throw MediaTimelineValidationError.reelTooLong(cursor)
        }
        return CompositionTimeline(chapters: timelines, durationMilliseconds: cursor)
    }

    private static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\") else {
            return false
        }
        let components = NSString(string: path).pathComponents
        return !components.contains("..") && !components.contains("~")
    }
}

public protocol LocalMediaResolving: Sendable {
    func url(for reference: LocalMediaReference) async throws -> URL
}

public enum LocalMediaResolverError: Error, Equatable, Sendable {
    case unsafeRelativePath
    case fileNotFound
}

/// Resolves persisted draft references without permitting a recipe to escape
/// its Application Support media root.
public actor RootedLocalMediaResolver: LocalMediaResolving {
    private let rootDirectory: URL

    public init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory.standardizedFileURL.resolvingSymlinksInPath()
    }

    public func url(for reference: LocalMediaReference) throws -> URL {
        let candidate = rootDirectory
            .appendingPathComponent(reference.relativePath, isDirectory: false)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let rootPath = rootDirectory.path.hasSuffix("/") ? rootDirectory.path : rootDirectory.path + "/"
        guard candidate.path.hasPrefix(rootPath) else {
            throw LocalMediaResolverError.unsafeRelativePath
        }
        guard FileManager.default.fileExists(atPath: candidate.path) else {
            throw LocalMediaResolverError.fileNotFound
        }
        return candidate
    }
}

public protocol MusicAssetResolving: Sendable {
    func url(forTrackID trackID: UUID) async throws -> URL
}
