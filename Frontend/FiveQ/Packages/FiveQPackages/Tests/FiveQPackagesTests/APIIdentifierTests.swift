import FiveQData
import FiveQDomain
import Foundation
import Testing

@Test func questionsAndPublishManifestsMatchCanonicalDatabaseIDs() throws {
    let identifier = "ad1ce717-c996-4cd7-bc05-5061f625da4c"
    let id = try #require(UUID(uuidString: identifier))
    let input = QuestionInput(recipientID: id, text: "Where?", sourceChapterID: id)
    let questionData = try FiveQJSON.encoder().encode(input)
    let question = try #require(JSONSerialization.jsonObject(with: questionData) as? [String: String])
    #expect(question["recipientId"] == identifier)
    #expect(question["sourceChapterId"] == identifier)
    #expect(try FiveQJSON.decoder().decode(QuestionInput.self, from: questionData) == input)

    let manifest = PublishChapterManifest(position: 1, chapter: EditChapter(
        questionID: id,
        questionText: "Where?",
        asker: ProfileSummary(id: id, handle: "asker", displayName: "Asker"),
        clip: ClipEdit(source: LocalMediaReference(relativePath: "clip.mov"), trimEndMilliseconds: 1_500),
        music: MusicSelection(trackID: id)
    ))
    let manifestData = try FiveQJSON.encoder().encode(manifest)
    let chapter = try #require(JSONSerialization.jsonObject(with: manifestData) as? [String: Any])
    #expect(chapter["questionId"] as? String == identifier)
    #expect(chapter["musicTrackId"] as? String == identifier)
    #expect(try FiveQJSON.decoder().decode(PublishChapterManifest.self, from: manifestData) == manifest)
}

@Test func playbackAndRetryUseCanonicalUUIDs() async throws {
    let identifier = "ad1ce717-c996-4cd7-bc05-5061f625da4c"
    let id = try #require(UUID(uuidString: identifier))
    let client = MockAPIClient()
    let repository = RESTRepository(api: client)
    // The mock records each request before indicating there is no matching response.
    await #expect(throws: MockAPIClientError.self) {
        try await repository.playbackSession(reelID: id)
    }
    await #expect(throws: MockAPIClientError.self) {
        try await repository.retryAttempt(id: id)
    }
    let requests = await client.recordedRequestDetails()
    try #require(requests.count == 2)
    let body = try #require(requests[0].body)
    let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: String])
    #expect(payload["reelId"] == identifier)
    #expect(requests[1].key.path == "/reel-publish-attempts/\(identifier)/retry")
}
