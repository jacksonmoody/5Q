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
        case .invalidChapterCount:
            "Choose one to five questions for your video."
        case .duplicateQuestion:
            "Each question can appear only once in a video."
        case .missingClip:
            "Add an answer clip for each question."
        case .unsafeMediaPath:
            "An answer clip is unavailable. Replace it with a video from this device."
        case .invalidTrim:
            "Check the start and end points of each answer clip."
        case .invalidCrop:
            "Adjust the crop to fit within the video frame."
        case .invalidTitleDuration:
            "Choose a valid duration for each question card."
        case .invalidTransitionDuration:
            "Choose a transition duration from 0.1 to 2.0 seconds."
        case .invalidCoverFrame:
            "Choose a cover frame inside the trimmed clip."
        case .invalidMusicCue:
            "Choose a music start time of zero or later."
        case .invalidMixLevel:
            "Choose an audio level between 0% and 100%."
        case .chapterTooLong:
            "Allow up to 60 seconds per question, including the title, answer and transition."
        case .reelTooLong:
            "Trim the video to five minutes, including the two-second 5Q ending."
        }
    }
}

/// Produces the canonical client timeline used by preview, export, and the
/// frozen publish manifest. Transition time is deliberately additive: the
/// chapter limit covers title + answer + transition exactly as the API does.
public enum MediaTimelineBuilder {
    public static func build(for recipe: EditRecipe, includeEndCard: Bool = true) throws -> CompositionTimeline {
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

        let duration = cursor + (includeEndCard ? FiveQLimits.endCardDurationMilliseconds : 0)
        guard duration <= FiveQLimits.maximumReelDurationMilliseconds else {
            throw MediaTimelineValidationError.reelTooLong(duration)
        }
        return CompositionTimeline(chapters: timelines, durationMilliseconds: duration)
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
