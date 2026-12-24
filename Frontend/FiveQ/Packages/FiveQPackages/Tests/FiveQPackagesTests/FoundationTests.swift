import Foundation
import FiveQData
import FiveQDesign
import FiveQDomain
import FiveQMedia
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@Test func configurationBuildsAStableVersionedURL() throws {
    let url = try APIConfiguration.mock.url(forPath: "/profiles/me")

    #expect(url.absoluteString == "https://api.fiveq.invalid/v1/profiles/me")
}

@Test func productionConfigurationUsesTheCustomAPIDomain() throws {
    let url = try APIConfiguration.production.url(forPath: "/health")

    #expect(url.absoluteString == "https://api.5q.io/v1/health")
}

@Test func universalLinksAcceptOnlyTheDedicated5QHost() throws {
    let profileID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    let reelID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!

    #expect(
        FiveQRoute(url: URL(string: "https://share.5q.io/profiles/\(profileID)")!)
            == .profile(profileID)
    )
    #expect(
        FiveQRoute(url: URL(string: "https://share.5q.io/reels/\(reelID)")!)
            == .reel(reelID)
    )
    #expect(FiveQRoute(url: URL(string: "https://api.5q.io/profiles/\(profileID)")!) == nil)
    #expect(FiveQRoute(url: URL(string: "https://example.com/profiles/\(profileID)")!) == nil)
    #expect(
        FiveQRoute(url: URL(string: "fiveq://profiles/\(profileID)")!)
            == .profile(profileID)
    )
    #expect(
        FiveQRoute(url: URL(string: "fiveq://profiles/\(profileID)/followers")!)
            == .followers(profileID)
    )
    #expect(
        FiveQRoute(url: URL(string: "https://share.5q.io/profiles/\(profileID)/following")!)
            == .following(profileID)
    )
}

@Test func cognitoSignUpPreservesServiceErrorsAndRequestContract() async throws {
    CognitoURLProtocolStub.statusCode = 400
    CognitoURLProtocolStub.headers = [:]
    CognitoURLProtocolStub.data = Data(
        #"{"__type":"InvalidPasswordException","message":"Password did not conform with policy."}"#.utf8
    )
    CognitoURLProtocolStub.capturedRequest = nil
    CognitoURLProtocolStub.capturedBody = nil

    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [CognitoURLProtocolStub.self]
    let session = URLSession(configuration: configuration)
    let repository = CognitoAuthRepository(
        configuration: CognitoConfiguration(
            region: "us-east-1",
            userPoolID: "us-east-1_test",
            clientID: "test-client"
        ),
        session: session
    )

    do {
        _ = try await repository.signUp(
            email: "person@example.com",
            password: "ValidPassword1!"
        )
        Issue.record("Expected Cognito to reject the stubbed signup")
    } catch let error as CognitoAuthError {
        #expect(error == .actionFailed(
            code: "InvalidPasswordException",
            message: "Password did not conform with policy."
        ))
        #expect(error.localizedDescription == "Password did not conform with policy.")
    }

    let request = try #require(CognitoURLProtocolStub.capturedRequest)
    #expect(request.value(forHTTPHeaderField: "X-Amz-Target") ==
        "AWSCognitoIdentityProviderService.SignUp")
    let body = try #require(CognitoURLProtocolStub.capturedBody)
    let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: String])
    #expect(object["ClientId"] == "test-client")
    #expect(object["Username"] == "person@example.com")

    CognitoURLProtocolStub.headers = [
        "x-amzn-errortype": "LimitExceededException:",
        "x-amzn-errormessage": "Daily email limit reached",
    ]
    CognitoURLProtocolStub.data = Data("not-json".utf8)

    do {
        _ = try await repository.signUp(
            email: "person@example.com",
            password: "ValidPassword1!"
        )
        Issue.record("Expected the header-only Cognito failure")
    } catch let error as CognitoAuthError {
        #expect(error == .actionFailed(
            code: "LimitExceededException",
            message: "Daily email limit reached"
        ))
        #expect(!error.localizedDescription.contains("error 0"))
    }

    session.invalidateAndCancel()
    CognitoURLProtocolStub.reset()
}

@Test func mockClientReturnsFixturesAndRecordsRequests() async throws {
    struct HealthResponse: Codable, Equatable, Sendable {
        let status: String
    }

    let request = APIRequest<HealthResponse>(method: .get, path: "/health")
    let fixture = try MockAPIFixture(
        for: request,
        response: HealthResponse(status: "ok")
    )
    let client = MockAPIClient(fixtures: [fixture])

    let response = try await client.send(request)

    #expect(response == HealthResponse(status: "ok"))
    #expect(await client.recordedRequests() == [request.key])
}

@Test func deviceRegistrationRequiresConfirmationForThisDevice() async throws {
    struct Reply: Codable {
        let deviceId: String
        let registered: Bool
    }
    let request = APIRequest<Reply>(method: .put, path: "/device-installations")
    let fixture = try MockAPIFixture(for: request, response: Reply(deviceId: "test-device", registered: true))
    let client = MockAPIClient(fixtures: [fixture])
    let repository = RESTRepository(api: client)
    let input = DeviceInstallationInput(
        deviceID: "test-device",
        deviceToken: String(repeating: "a", count: 64),
        environment: .sandbox
    )
    try await repository.registerDevice(input)
    #expect(await client.recordedRequests() == [request.key])

    let unavailable = try MockAPIFixture(for: request, response: Reply(deviceId: "test-device", registered: false))
    await #expect(throws: DeviceRegistrationError.unavailable) {
        try await RESTRepository(api: MockAPIClient(fixtures: [unavailable])).registerDevice(input)
    }
    let mismatch = try MockAPIFixture(for: request, response: Reply(deviceId: "other-device", registered: true))
    await #expect(throws: APITransportError.invalidResponse) {
        try await RESTRepository(api: MockAPIClient(fixtures: [mismatch])).registerDevice(input)
    }
}

@Test func answerableQuestionsUseTheFocusedCollectionRoute() async throws {
    let request = APIRequest<CursorPage<Question>>(
        method: .get,
        path: "/questions/answerable"
    )
    let fixture = try MockAPIFixture(
        for: request,
        response: CursorPage<Question>(items: [], nextCursor: nil)
    )
    let client = MockAPIClient(fixtures: [fixture])
    let repository = RESTRepository(api: client)

    _ = try await repository.answerableQuestions(cursor: "next-page", limit: 25)

    let requests = await client.recordedRequestDetails()
    let recorded = try #require(requests.first)
    #expect(recorded.key == request.key)
    #expect(recorded.queryItems == [
        RecordedQueryItem(name: "limit", value: "25"),
        RecordedQueryItem(name: "cursor", value: "next-page"),
    ])
    #expect(!recorded.queryItems.contains { $0.name == "box" })
}

@Test func profileRelationshipListsUseProfileScopedRoutes() async throws {
    let profileID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    let followersRequest = APIRequest<CursorPage<ProfileSummary>>(
        method: .get,
        path: "/profiles/\(profileID.uuidString)/followers"
    )
    let followingRequest = APIRequest<CursorPage<ProfileSummary>>(
        method: .get,
        path: "/profiles/\(profileID.uuidString)/following"
    )
    let emptyPage = CursorPage<ProfileSummary>(items: [], nextCursor: nil)
    let client = MockAPIClient(fixtures: [
        try MockAPIFixture(for: followersRequest, response: emptyPage),
        try MockAPIFixture(for: followingRequest, response: emptyPage),
    ])
    let repository = RESTRepository(api: client)

    _ = try await repository.followers(profileID: profileID, cursor: nil, limit: 25)
    _ = try await repository.following(
        profileID: profileID,
        cursor: "next-page",
        limit: 15
    )

    let requests = await client.recordedRequestDetails()
    #expect(requests.map(\.key) == [followersRequest.key, followingRequest.key])
    #expect(requests[0].queryItems == [RecordedQueryItem(name: "limit", value: "25")])
    #expect(requests[1].queryItems == [
        RecordedQueryItem(name: "limit", value: "15"),
        RecordedQueryItem(name: "cursor", value: "next-page"),
    ])
}

@Test func engagementRepositoryUsesVersionedMutationContracts() async throws {
    let reelID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    let author = ProfileSummary(
        id: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!,
        handle: "viewer",
        displayName: "Viewer"
    )
    let comment = ReelComment(
        id: UUID(uuidString: "33333333-3333-4333-8333-333333333333")!,
        reelID: reelID,
        author: author,
        text: "A thoughtful answer.",
        createdAt: Date(timeIntervalSince1970: 1_700_000_000)
    )

    let likeRequest = APIRequest<ReelLikeResult>(
        method: .put,
        path: "/reels/\(reelID.uuidString)/like"
    )
    let unlikeRequest = APIRequest<ReelLikeResult>(
        method: .delete,
        path: "/reels/\(reelID.uuidString)/like"
    )
    let commentsRequest = APIRequest<CursorPage<ReelComment>>(
        method: .get,
        path: "/reels/\(reelID.uuidString)/comments"
    )
    let addCommentRequest = APIRequest<ReelComment>(
        method: .post,
        path: "/reels/\(reelID.uuidString)/comments"
    )
    let viewRequest = APIRequest<ReelViewResult>(
        method: .post,
        path: "/reels/\(reelID.uuidString)/views"
    )
    let shareRequest = APIRequest<ReelShareResult>(
        method: .post,
        path: "/reels/\(reelID.uuidString)/shares"
    )
    let client = MockAPIClient(fixtures: [
        try MockAPIFixture(
            for: likeRequest,
            response: ReelLikeResult(reelID: reelID, liked: true, likeCount: 8)
        ),
        try MockAPIFixture(
            for: unlikeRequest,
            response: ReelLikeResult(reelID: reelID, liked: false, likeCount: 7)
        ),
        try MockAPIFixture(
            for: commentsRequest,
            response: CursorPage(items: [comment], nextCursor: "next-page")
        ),
        try MockAPIFixture(for: addCommentRequest, response: comment),
        try MockAPIFixture(
            for: viewRequest,
            response: ReelViewResult(reelID: reelID, uniqueViewCount: 24)
        ),
        try MockAPIFixture(
            for: shareRequest,
            response: ReelShareResult(reelID: reelID, shareCount: 5)
        ),
    ])
    let repository = RESTRepository(api: client)
    let likeKey = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
    let unlikeKey = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
    let commentKey = UUID(uuidString: "66666666-6666-4666-8666-666666666666")!
    let shareKey = UUID(uuidString: "77777777-7777-4777-8777-777777777777")!

    #expect(try await repository.setLiked(
        reelID: reelID,
        liked: true,
        idempotencyKey: likeKey
    ).likeCount == 8)
    #expect(try await repository.setLiked(
        reelID: reelID,
        liked: false,
        idempotencyKey: unlikeKey
    ).liked == false)
    #expect(try await repository.comments(
        reelID: reelID,
        cursor: "first-page",
        limit: 25
    ).items == [comment])
    #expect(try await repository.addComment(
        reelID: reelID,
        text: "A thoughtful answer.",
        idempotencyKey: commentKey
    ) == comment)
    #expect(try await repository.recordView(reelID: reelID).uniqueViewCount == 24)
    #expect(try await repository.recordShare(
        reelID: reelID,
        idempotencyKey: shareKey
    ).shareCount == 5)

    let requests = await client.recordedRequestDetails()
    #expect(requests.map(\.key) == [
        likeRequest.key,
        unlikeRequest.key,
        commentsRequest.key,
        addCommentRequest.key,
        viewRequest.key,
        shareRequest.key,
    ])
    #expect(requests[0].headers["Idempotency-Key"] == likeKey.uuidString.lowercased())
    #expect(requests[1].headers["Idempotency-Key"] == unlikeKey.uuidString.lowercased())
    #expect(requests[2].queryItems == [
        RecordedQueryItem(name: "limit", value: "25"),
        RecordedQueryItem(name: "cursor", value: "first-page"),
    ])
    let commentBody = try #require(requests[3].body)
    let commentObject = try #require(
        JSONSerialization.jsonObject(with: commentBody) as? [String: String]
    )
    #expect(commentObject == ["text": "A thoughtful answer."])
    #expect(requests[3].headers["Idempotency-Key"] == commentKey.uuidString.lowercased())
    #expect(requests[4].headers.isEmpty)
    #expect(requests[4].body == nil)
    #expect(requests[5].headers["Idempotency-Key"] == shareKey.uuidString.lowercased())
}

@Test func engagementDomainUsesThePublicShareHostAndCommentLimit() {
    let reelID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    let reel = Reel(
        id: reelID,
        author: ProfileSummary(id: UUID(), handle: "author", displayName: "Author"),
        chapters: [],
        media: ReelMedia(
            url: URL(string: "https://media.example.com/video.mp4")!,
            durationMilliseconds: 1_000,
            coverFrameMilliseconds: 0
        ),
        likeCount: 0,
        commentCount: 0,
        uniqueViewCount: 0,
        shareCount: 0,
        viewerHasLiked: false,
        publishedAt: .now
    )

    #expect(reel.shareURL.absoluteString ==
        "https://share.5q.io/reels/11111111-1111-4111-8111-111111111111")
    #expect(FiveQEngagementLimits.maximumCommentLength == 500)
}

@Test func commentLengthMatchesPostgreSQLUnicodeCodePointSemantics() {
    let family = "👨‍👩‍👧‍👦"
    #expect(family.count == 1)
    #expect(FiveQEngagementLimits.commentLength(family) == 7)

    let atLimit = String(repeating: "😀", count: 500)
    let overLimit = atLimit + "😀"
    #expect(FiveQEngagementLimits.commentLength(atLimit) == 500)
    #expect(FiveQEngagementLimits.commentLength(overLimit) == 501)
}

@Test func inMemoryEngagementReplaysMutationKeysWithoutDoubleCounting() async throws {
    let repository = InMemoryFiveQRepository()
    let reelID = UUID(uuidString: "9CB3DF4B-10AA-4711-97A8-A94F064AE95A")!
    let commentKey = UUID(uuidString: "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA")!
    let shareKey = UUID(uuidString: "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB")!

    let firstComment = try await repository.addComment(
        reelID: reelID,
        text: "Exact replay",
        idempotencyKey: commentKey
    )
    let replayedComment = try await repository.addComment(
        reelID: reelID,
        text: "Exact replay",
        idempotencyKey: commentKey
    )
    #expect(replayedComment == firstComment)

    do {
        _ = try await repository.addComment(
            reelID: reelID,
            text: "Changed payload",
            idempotencyKey: commentKey
        )
        Issue.record("Expected a changed payload to conflict with its prior key")
    } catch let error as PreviewRepositoryError {
        #expect(error == .idempotencyConflict)
    }

    let firstShare = try await repository.recordShare(
        reelID: reelID,
        idempotencyKey: shareKey
    )
    let replayedShare = try await repository.recordShare(
        reelID: reelID,
        idempotencyKey: shareKey
    )
    #expect(replayedShare == firstShare)

    let reel = try await repository.reel(id: reelID)
    #expect(reel.commentCount == 2)
    #expect(reel.shareCount == 4)
}

@Test func foregroundPlaybackThresholdCountsOnlyContiguousForegroundPlayback() {
    let start = Date(timeIntervalSince1970: 10_000)
    var threshold = ForegroundPlaybackThreshold()

    var reached = threshold.recordTick(at: start, isForeground: true, isPlaying: true)
    #expect(!reached)
    for quarterSecond in 1 ..< 12 {
        reached = threshold.recordTick(
            at: start.addingTimeInterval(Double(quarterSecond) * 0.25),
            isForeground: true,
            isPlaying: true
        )
        #expect(!reached)
    }
    reached = threshold.recordTick(
        at: start.addingTimeInterval(3),
        isForeground: true,
        isPlaying: true
    )
    #expect(reached)
    #expect(threshold.didReachThreshold)
    reached = threshold.recordTick(
        at: start.addingTimeInterval(3.25),
        isForeground: true,
        isPlaying: true
    )
    #expect(!reached)

    threshold.reset()
    reached = threshold.recordTick(at: start, isForeground: true, isPlaying: true)
    #expect(!reached)
    reached = threshold.recordTick(
        at: start.addingTimeInterval(0.5),
        isForeground: true,
        isPlaying: true
    )
    #expect(!reached)
    reached = threshold.recordTick(
        at: start.addingTimeInterval(10),
        isForeground: false,
        isPlaying: true
    )
    #expect(!reached)
    reached = threshold.recordTick(
        at: start.addingTimeInterval(10.25),
        isForeground: true,
        isPlaying: true
    )
    #expect(!reached)
    #expect(threshold.accumulatedDuration == 0.5)
}

@MainActor
@Test func playbackStartsMuted() {
    #expect(PlaybackCoordinator().isMuted)
}

@Test func productDefaultsMatchTheProductionContract() {
    #expect(FiveQLimits.maximumQuestionsPerReel == 5)
    #expect(FiveQLimits.maximumChapterDurationMilliseconds == 60_000)
    #expect(FiveQSpacing.medium == 16)
}

@Test func transitionAccentColorRoundTripsWithTheColorDipWireValue() throws {
    let custom = TransitionAccentColor(red: 17, green: 83, blue: 241)

    let encoded = try JSONEncoder().encode(custom)
    let decoded = try JSONDecoder().decode(TransitionAccentColor.self, from: encoded)

    #expect(decoded == custom)
    #expect(ChapterTransition.colorDip.rawValue == "colorDip")
    #expect(try JSONDecoder().decode(
        ChapterTransition.self,
        from: Data(#""colorDip""#.utf8)
    ) == .colorDip)
}

@Test func transitionAccentColorChoosesAReadableTitleForeground() {
    #expect(!TransitionAccentColor.black.usesDarkForeground)
    #expect(!TransitionAccentColor.fiveQBlue.usesDarkForeground)
    #expect(TransitionAccentColor(red: 255, green: 255, blue: 255).usesDarkForeground)
    #expect(TransitionAccentColor(red: 244, green: 196, blue: 84).usesDarkForeground)
}

@Test func reelChaptersPreservePublishedTransitionAccentColors() throws {
    let accent = TransitionAccentColor(red: 221, green: 72, blue: 146)
    let chapter = ReelChapter(
        id: UUID(),
        position: 1,
        questionID: UUID(),
        questionText: "What should the transition feel like?",
        asker: ProfileSummary(id: UUID(), handle: "asker", displayName: "Asker"),
        timelineStartMilliseconds: 0,
        titleDurationMilliseconds: 3_000,
        answerDurationMilliseconds: 10_000,
        transitionDurationMilliseconds: 300,
        totalDurationMilliseconds: 13_300,
        theme: .dark,
        transition: .colorDip,
        transitionAccentColor: accent
    )

    let encoded = try FiveQJSON.encoder().encode(chapter)
    let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    let encodedAccent = try #require(object["transitionAccentColor"] as? [String: Any])
    let decoded = try FiveQJSON.decoder().decode(ReelChapter.self, from: encoded)

    #expect(encodedAccent["red"] as? Int == 221)
    #expect(encodedAccent["green"] as? Int == 72)
    #expect(encodedAccent["blue"] as? Int == 146)
    #expect(decoded.transitionAccentColor == accent)
}

@Test func contactNameNormalizationMatchesBackendFixtures() {
    let fixtures: [(String, String)] = [
        ("José García", "9296e1d84b951e31a83a4b212c607e4502e4d378efc85850477e31a0ae01a75f"),
        ("Ａｌｉｃｅ  Smith", "038bd15a1ecf0f7b85db10beda1695eda811ed2b1e9cddb94962446b3a7b08c5"),
        ("İpek IŞIK", "44c2ea9174519f4f1581a253d4d827d615c6f102e12719cd70ec5fb650629e19"),
        ("Straße", "16d96952087774fee069b7585d3991b24d90c181c09b2129b4908c35baa7f0c0"),
        ("ﬃ Test", "ee378b50dceca3e7ea041ba0567c61e81a8d5334929aa208e11f1542bc4354f4"),
        ("Ångström", "b35727cee9bfa4223fd39fd5333c59931ea840f3ea5fc32061a40b366ce350d0"),
    ]
    for (name, expected) in fixtures {
        #expect(ContactNameHasher.hash(name) == expected)
    }
}

@Test func profileInputsAlwaysEnableContactNameDiscovery() throws {
    let input = ProfileInput(
        handle: "always_visible",
        displayName: "Always Visible",
        contactNameDiscoverable: false
    )

    #expect(input.contactNameDiscoverable)

    let data = try JSONEncoder().encode(input)
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["contactNameDiscoverable"] as? Bool == true)
    #expect(object["removeAvatar"] as? Bool == false)
}

@Test func profileInputsRepresentAvatarRemovalExplicitly() throws {
    let input = ProfileInput(
        handle: "no_avatar",
        displayName: "No Avatar",
        removeAvatar: true
    )

    let data = try JSONEncoder().encode(input)
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["removeAvatar"] as? Bool == true)
    #expect(object["avatarUrl"] == nil)
}

@Test func publishManifestPositionsRemainOneBased() {
    let profile = ProfileSummary(id: UUID(), handle: "asker", displayName: "Asker")
    let chapters = (0 ..< 2).map { index in
        EditChapter(
            questionID: UUID(),
            questionText: "Question \(index)",
            asker: profile,
            clip: ClipEdit(
                source: LocalMediaReference(relativePath: "imports/\(index).mov"),
                trimEndMilliseconds: 1_000
            )
        )
    }
    let manifests = chapters.enumerated().map {
        PublishChapterManifest(position: $0.offset + 1, chapter: $0.element)
    }
    #expect(manifests.map(\.position) == [1, 2])
}

@Test func publishManifestUsesTheColorDipWireContract() throws {
    let customAccent = TransitionAccentColor(red: 204, green: 51, blue: 153)
    let chapter = EditChapter(
        questionID: UUID(),
        questionText: "Which color fits this answer?",
        asker: ProfileSummary(id: UUID(), handle: "asker", displayName: "Asker"),
        clip: ClipEdit(
            source: LocalMediaReference(relativePath: "imports/color-dip.mov"),
            trimEndMilliseconds: 1_000
        ),
        transition: .colorDip,
        transitionAccentColor: customAccent
    )
    let manifest = PublishChapterManifest(position: 1, chapter: chapter)

    let data = try FiveQJSON.encoder().encode(manifest)
    let object = try #require(
        JSONSerialization.jsonObject(with: data) as? [String: Any]
    )
    let encodedAccent = try #require(
        object["transitionAccentColor"] as? [String: Any]
    )

    #expect(object["transition"] as? String == "colorDip")
    #expect(encodedAccent["red"] as? Int == Int(customAccent.red))
    #expect(encodedAccent["green"] as? Int == Int(customAccent.green))
    #expect(encodedAccent["blue"] as? Int == Int(customAccent.blue))
}

@Test func shortenedClipCanReextendTowardItsSourceDuration() {
    var clip = ClipEdit(
        source: LocalMediaReference(relativePath: "imports/answer.mov"),
        trimEndMilliseconds: 20_000,
        sourceDurationMilliseconds: 90_000
    )

    #expect(clip.trimEndUpperBound(maximumClipDurationMilliseconds: 57_200) == 57_200)

    clip.trimStartMilliseconds = 10_000
    #expect(clip.trimEndUpperBound(maximumClipDurationMilliseconds: 57_200) == 67_200)
}

@Test func trimEndUpperBoundPreservesAnOverLimitCurrentValueForCorrection() {
    let clip = ClipEdit(
        source: LocalMediaReference(relativePath: "imports/answer.mov"),
        trimEndMilliseconds: 58_000,
        sourceDurationMilliseconds: 90_000
    )

    #expect(clip.trimEndUpperBound(maximumClipDurationMilliseconds: 54_700) == 58_000)
}

private final class CognitoURLProtocolStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var statusCode = 400
    nonisolated(unsafe) static var headers: [String: String] = [:]
    nonisolated(unsafe) static var data = Data()
    nonisolated(unsafe) static var capturedRequest: URLRequest?
    nonisolated(unsafe) static var capturedBody: Data?

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.capturedRequest = request
        Self.capturedBody = request.httpBody ?? request.httpBodyStream.flatMap(Self.read)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: Self.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: Self.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func reset() {
        statusCode = 400
        headers = [:]
        data = Data()
        capturedRequest = nil
        capturedBody = nil
    }

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while stream.hasBytesAvailable {
            let count = buffer.withUnsafeMutableBufferPointer { pointer in
                stream.read(pointer.baseAddress!, maxLength: pointer.count)
            }
            guard count > 0 else { break }
            result.append(contentsOf: buffer.prefix(count))
        }
        return result
    }
}
