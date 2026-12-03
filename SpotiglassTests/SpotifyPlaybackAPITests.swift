import XCTest

@testable import Spotiglass

@MainActor
final class SpotifyPlaybackAPITests: XCTestCase {
    private func makeAPI(_ responses: [QueueHTTPClient.Response]) -> (
        SpotifyPlaybackAPI, QueueHTTPClient, StaticPlaybackTokenProvider
    ) {
        let http = QueueHTTPClient(responses)
        let token = StaticPlaybackTokenProvider(token: "tok")
        let api = SpotifyPlaybackAPI(tokenProvider: token, httpClient: http)
        return (api, http, token)
    }

    // MARK: - Simple PUT/POST endpoints

    func testTransferPlaybackEncodesDeviceIDsAndPlayFlag() async throws {
        let (api, http, _) = makeAPI([.json("", statusCode: 204)])

        try await api.transferPlayback(to: "dev-1", play: true)

        let req = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(req.httpMethod, "PUT")
        XCTAssertEqual(req.url?.path, "/v1/me/player")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = try XCTUnwrap(req.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["device_ids"] as? [String], ["dev-1"])
        XCTAssertEqual(json["play"] as? Bool, true)
    }

    func testPlayURIResetsPositionToZeroAndSendsDeviceQuery() async throws {
        let (api, http, _) = makeAPI([.json("", statusCode: 204)])

        try await api.play(uri: "spotify:track:abc", deviceID: "dev-x")

        let req = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(req.httpMethod, "PUT")
        XCTAssertEqual(req.url?.path, "/v1/me/player/play")
        XCTAssertTrue(req.url?.query?.contains("device_id=dev-x") ?? false)
        let body = try XCTUnwrap(req.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["uris"] as? [String], ["spotify:track:abc"])
        XCTAssertEqual(json["position_ms"] as? Int, 0)
    }

    func testPlayContextSendsContextURIBody() async throws {
        let (api, http, _) = makeAPI([.json("", statusCode: 204)])

        try await api.play(contextURI: "spotify:playlist:p1", deviceID: "dev-x")

        let req = try XCTUnwrap(http.requests.first)
        let body = try XCTUnwrap(req.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["context_uri"] as? String, "spotify:playlist:p1")
    }

    func testPlayURIListTruncatesAtMaxQueuedURIs() async throws {
        let (api, http, _) = makeAPI([.json("", statusCode: 204)])
        let uris = (0..<150).map { "spotify:track:t\($0)" }

        try await api.play(uris: uris, deviceID: "d")

        let req = try XCTUnwrap(http.requests.first)
        let body = try XCTUnwrap(req.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let sent = try XCTUnwrap(json["uris"] as? [String])
        XCTAssertEqual(sent.count, 100, "must clamp to maxQueuedURIs (100)")
        XCTAssertEqual(sent.first, "spotify:track:t0")
        XCTAssertEqual(sent.last, "spotify:track:t99")
    }

    func testPlayURIListEmptyThrowsInvalidRequest() async {
        let (api, _, _) = makeAPI([])
        do {
            try await api.play(uris: [], deviceID: "d")
            XCTFail("expected throw")
        } catch let error as SpotifyAPIError {
            // Expected case, nothing to assert beyond the match.
            if case .invalidRequest = error {} else { XCTFail("got \(error)") }
        } catch {
            XCTFail("wrong error type \(error)")
        }
    }

    func testPauseAndResumeTargetDeviceWithPUTCommands() async throws {
        let (api, http, _) = makeAPI([
            .json("", statusCode: 204),
            .json("", statusCode: 204),
        ])

        try await api.pause(deviceID: "phone-1")
        try await api.resume(deviceID: "phone-1")

        XCTAssertEqual(http.requests.map(\.httpMethod), ["PUT", "PUT"])
        XCTAssertEqual(http.requests[0].url?.path, "/v1/me/player/pause")
        XCTAssertEqual(http.requests[1].url?.path, "/v1/me/player/play")
        XCTAssertTrue(http.requests.allSatisfy { $0.url?.query?.contains("device_id=phone-1") == true })
    }

    func testSeekIncludesPositionMillisecondsQuery() async throws {
        let (api, http, _) = makeAPI([.json("", statusCode: 204)])

        try await api.seek(to: 42000, deviceID: "d1")

        let req = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(req.url?.path, "/v1/me/player/seek")
        let q = req.url?.query ?? ""
        XCTAssertTrue(q.contains("position_ms=42000"))
        XCTAssertTrue(q.contains("device_id=d1"))
    }

    func testNextAndPreviousUsePOST() async throws {
        let (api, http, _) = makeAPI([
            .json("", statusCode: 204),
            .json("", statusCode: 204),
        ])

        try await api.next(deviceID: "d")
        try await api.previous(deviceID: "d")

        XCTAssertEqual(http.requests[0].httpMethod, "POST")
        XCTAssertEqual(http.requests[0].url?.path, "/v1/me/player/next")
        XCTAssertEqual(http.requests[1].httpMethod, "POST")
        XCTAssertEqual(http.requests[1].url?.path, "/v1/me/player/previous")
    }

    func testAddToQueuePassesURIAndDeviceAsQueryItems() async throws {
        let (api, http, _) = makeAPI([.json("", statusCode: 204)])

        try await api.addToQueue(uri: "spotify:track:x", deviceID: "d-99")

        let req = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.path, "/v1/me/player/queue")
        let q = req.url?.query ?? ""
        XCTAssertTrue(q.contains("uri=spotify:track:x") || q.contains("uri=spotify%3Atrack%3Ax"))
        XCTAssertTrue(q.contains("device_id=d-99"))
    }

    func testSetShuffleSerializesBoolAsLowercaseString() async throws {
        let (api, http, _) = makeAPI([
            .json("", statusCode: 204),
            .json("", statusCode: 204),
        ])

        try await api.setShuffle(enabled: true, deviceID: "d")
        try await api.setShuffle(enabled: false, deviceID: "d")

        XCTAssertTrue(http.requests[0].url?.query?.contains("state=true") ?? false)
        XCTAssertTrue(http.requests[1].url?.query?.contains("state=false") ?? false)
    }

    func testSetRepeatSendsRawValueState() async throws {
        let (api, http, _) = makeAPI([
            .json("", statusCode: 204),
            .json("", statusCode: 204),
            .json("", statusCode: 204),
        ])

        try await api.setRepeat(mode: .off, deviceID: "d")
        try await api.setRepeat(mode: .context, deviceID: "d")
        try await api.setRepeat(mode: .track, deviceID: "d")

        XCTAssertTrue(http.requests[0].url?.query?.contains("state=off") ?? false)
        XCTAssertTrue(http.requests[1].url?.query?.contains("state=context") ?? false)
        XCTAssertTrue(http.requests[2].url?.query?.contains("state=track") ?? false)
    }

    // MARK: - GET endpoints

    func testFetchQueuePreservesCurrentURIQueueOccurrences() async throws {
        let (api, _, _) = makeAPI([
            .json(
                """
                {
                  "currently_playing": {
                    "id": "cur",
                    "name": "Now",
                    "artists": [{"id":"a1","name":"A"}],
                    "duration_ms": 100,
                    "explicit": false,
                    "uri": "spotify:track:cur"
                  },
                  "queue": [
                    {
                      "id": "cur",
                      "name": "Queued copy",
                      "artists": [{"id":"a1","name":"A"}],
                      "duration_ms": 100,
                      "explicit": false,
                      "uri": "spotify:track:cur"
                    }
                  ]
                }
                """),
            .json(
                """
                {
                  "currently_playing": {
                    "id": "cur",
                    "name": "Now",
                    "artists": [{"id":"a1","name":"A"}],
                    "duration_ms": 100,
                    "explicit": false,
                    "uri": "spotify:track:cur"
                  },
                  "queue": [
                    {
                      "id": "cur-1",
                      "name": "Queued copy 1",
                      "artists": [{"id":"a1","name":"A"}],
                      "duration_ms": 100,
                      "explicit": false,
                      "uri": "spotify:track:cur"
                    },
                    {
                      "id": "cur-2",
                      "name": "Queued copy 2",
                      "artists": [{"id":"a1","name":"A"}],
                      "duration_ms": 100,
                      "explicit": false,
                      "uri": "spotify:track:cur"
                    }
                  ]
                }
                """),
        ])

        let oneOccurrence = try await api.fetchQueue()
        let twoOccurrences = try await api.fetchQueue()

        XCTAssertEqual(oneOccurrence.queue.count, 1)
        XCTAssertEqual(twoOccurrences.queue.count, 2)
        guard case .server(playing: .track(let playing)?) = oneOccurrence.origin else {
            return XCTFail("the answer says what it thinks plays (#777): \(oneOccurrence.origin)")
        }
        XCTAssertEqual(playing.uri, "spotify:track:cur")
        XCTAssertEqual(
            twoOccurrences.queue.compactMap { item in
                if case .track(let track) = item { return track.uri }
                return nil
            }, ["spotify:track:cur", "spotify:track:cur"])
    }

    func testFetchQueueDecodesEpisodeViaShowDiscriminator() async throws {
        let (api, _, _) = makeAPI([
            .json(
                """
                {
                  "currently_playing": null,
                  "queue": [
                    {
                      "id": "ep1",
                      "name": "Episode 1",
                      "show": {"id":"s1","name":"Show","images":[]},
                      "duration_ms": 600000,
                      "uri": "spotify:episode:ep1"
                    }
                  ]
                }
                """)
        ])

        let response = try await api.fetchQueue()

        XCTAssertEqual(response.queue.count, 1)
        XCTAssertEqual(response.origin, .server(playing: nil))
        if case .episode(let e) = response.queue[0] {
            XCTAssertEqual(e.id, "ep1")
            XCTAssertEqual(e.showName, "Show")
        } else {
            XCTFail("expected episode item")
        }
    }

    func testFetchPlayerSnapshotReturnsNilOn204() async throws {
        let (api, _, _) = makeAPI([.json("", statusCode: 204)])

        let snapshot = try await api.fetchPlayerSnapshot()

        XCTAssertNil(snapshot)
    }

    func testFetchPlayerSnapshotDecodesTransportAndActiveDevice() async throws {
        let (api, _, _) = makeAPI([
            .json(
                """
                {
                  "shuffle_state": true,
                  "repeat_state": "context",
                  "is_playing": true,
                  "device": {
                    "id": "d1",
                    "is_active": true,
                    "is_restricted": false,
                    "name": "MacBook",
                    "type": "Computer"
                  }
                }
                """)
        ])

        let snapshot = try await api.fetchPlayerSnapshot()

        let unwrapped = try XCTUnwrap(snapshot)
        XCTAssertTrue(unwrapped.transport.shuffle)
        XCTAssertEqual(unwrapped.transport.repeatMode, .context)
        XCTAssertTrue(unwrapped.isPlaying)
        XCTAssertEqual(unwrapped.activeDevice?.deviceID, "d1")
        XCTAssertEqual(unwrapped.activeDevice?.name, "MacBook")
    }

    func testFetchPlayerSnapshotDecodesTrackItemAndProgress() async throws {
        let (api, _, _) = makeAPI([
            .json(
                """
                {
                  "shuffle_state": true,
                  "repeat_state": "context",
                  "is_playing": true,
                  "progress_ms": 42000,
                  "item": {
                    "type": "track",
                    "id": "track-1",
                    "name": "Remote song",
                    "artists": [{"id":"artist-1","name":"Remote artist"}],
                    "album": {
                      "id": "album-1",
                      "name": "Remote album",
                      "images": [{"url":"https://example.com/album.png","height":640,"width":640}]
                    },
                    "duration_ms": 180000,
                    "explicit": false,
                    "uri": "spotify:track:track-1"
                  },
                  "device": {
                    "id": "phone-1",
                    "is_active": true,
                    "is_restricted": false,
                    "name": "Phone",
                    "type": "Smartphone"
                  }
                }
                """)
        ])

        let snapshot = try await api.fetchPlayerSnapshot()
        let unwrapped = try XCTUnwrap(snapshot)

        XCTAssertEqual(unwrapped.progressMilliseconds, 42000)
        guard case .track(let track) = try XCTUnwrap(unwrapped.item) else {
            return XCTFail("expected a track item")
        }
        XCTAssertEqual(track.name, "Remote song")
        XCTAssertEqual(track.artists, ["Remote artist"])
        XCTAssertEqual(track.albumName, "Remote album")
        XCTAssertEqual(unwrapped.playbackNowPlaying?.positionMilliseconds, 42000)
        XCTAssertEqual(unwrapped.playbackNowPlaying?.albumArtURL?.absoluteString, "https://example.com/album.png")
    }

    func testFetchPlayerSnapshotDecodesEpisodeAndNullItem() async throws {
        let (api, _, _) = makeAPI([
            .json(
                """
                {
                  "shuffle_state": false,
                  "repeat_state": "off",
                  "is_playing": false,
                  "progress_ms": 12000,
                  "item": {
                    "type": "episode",
                    "id": "episode-1",
                    "name": "Remote episode",
                    "show": {"id":"show-1","name":"Remote show"},
                    "images": [{"url":"https://example.com/show.png","height":640,"width":640}],
                    "duration_ms": 600000,
                    "is_playable": true,
                    "uri": "spotify:episode:episode-1"
                  },
                  "device": {
                    "id": "phone-1",
                    "is_active": true,
                    "is_restricted": false,
                    "name": "Phone",
                    "type": "Smartphone"
                  }
                }
                """),
            .json(
                """
                {
                  "shuffle_state": false,
                  "repeat_state": "off",
                  "is_playing": false,
                  "progress_ms": null,
                  "item": null,
                  "device": null
                }
                """),
        ])

        let episodeResponse = try await api.fetchPlayerSnapshot()
        let episodeSnapshot = try XCTUnwrap(episodeResponse)
        XCTAssertEqual(episodeSnapshot.progressMilliseconds, 12000)
        guard case .episode(let episode) = try XCTUnwrap(episodeSnapshot.item) else {
            return XCTFail("expected an episode item")
        }
        XCTAssertEqual(episode.name, "Remote episode")
        XCTAssertEqual(episode.showName, "Remote show")
        XCTAssertEqual(episodeSnapshot.playbackNowPlaying?.artists, ["Remote show"])
        XCTAssertEqual(episodeSnapshot.playbackNowPlaying?.positionMilliseconds, 12000)

        let emptyResponse = try await api.fetchPlayerSnapshot()
        let emptySnapshot = try XCTUnwrap(emptyResponse)
        XCTAssertNil(emptySnapshot.item)
        XCTAssertNil(emptySnapshot.progressMilliseconds)
        XCTAssertNil(emptySnapshot.playbackNowPlaying)
    }

    func testFetchPlayerSnapshotDecodesOptionalVolumePercent() async throws {
        let (api, _, _) = makeAPI([
            .json(
                """
                {
                  "shuffle_state": false,
                  "repeat_state": "off",
                  "is_playing": false,
                  "device": {
                    "id": "d1",
                    "is_active": true,
                    "is_restricted": false,
                    "name": "MacBook",
                    "type": "computer",
                    "volume_percent": 35
                  }
                }
                """)
        ])

        let snapshot = try await api.fetchPlayerSnapshot()

        XCTAssertEqual(snapshot?.activeDevice?.volumePercent, 35)
    }

    func testFetchPlayerSnapshotVolumeMappingIsSafeForOutOfRangeAndMissingValues() async throws {
        let (api, _, _) = makeAPI([
            .json(
                """
                {
                  "shuffle_state": false,
                  "repeat_state": "off",
                  "is_playing": false,
                  "device": {
                    "id": "d1",
                    "is_active": true,
                    "is_restricted": false,
                    "name": "MacBook",
                    "type": "computer",
                    "volume_percent": 150
                  }
                }
                """),
            .json(
                """
                {
                  "shuffle_state": false,
                  "repeat_state": "off",
                  "is_playing": false,
                  "device": {
                    "id": "d1",
                    "is_active": true,
                    "is_restricted": false,
                    "name": "MacBook",
                    "type": "computer"
                  }
                }
                """),
            .json(
                """
                {
                  "shuffle_state": false,
                  "repeat_state": "off",
                  "is_playing": false,
                  "device": {
                    "id": "d1",
                    "is_active": true,
                    "is_restricted": false,
                    "name": "MacBook",
                    "type": "computer",
                    "volume_percent": -20
                  }
                }
                """),
        ])

        let clampedHigh = try await api.fetchPlayerSnapshot()
        let missing = try await api.fetchPlayerSnapshot()
        let clampedLow = try await api.fetchPlayerSnapshot()

        XCTAssertEqual(try XCTUnwrap(clampedHigh?.activeDevice?.volumeFraction), 1.0, accuracy: 0.000_001)
        XCTAssertNil(missing?.activeDevice?.volumeFraction)
        XCTAssertEqual(try XCTUnwrap(clampedLow?.activeDevice?.volumeFraction), 0.0, accuracy: 0.000_001)
    }

    func testFetchPlayerSnapshotUnknownRepeatStateFallsBackToOff() async throws {
        let (api, _, _) = makeAPI([
            .json(
                """
                {"shuffle_state": false, "repeat_state": "bogus", "is_playing": false}
                """)
        ])

        let snapshot = try await api.fetchPlayerSnapshot()

        XCTAssertEqual(snapshot?.transport.repeatMode, .off)
    }

    func testFetchAvailableDevicesDecodesList() async throws {
        let (api, _, _) = makeAPI([
            .json(
                """
                {"devices":[
                  {"id":"d1","is_active":true,"is_restricted":false,"name":"A","type":"Computer"},
                  {"id":"d2","is_active":false,"is_restricted":true,"name":"B","type":"Speaker"}
                ]}
                """)
        ])

        let devices = try await api.fetchAvailableDevices()

        XCTAssertEqual(devices.count, 2)
        XCTAssertEqual(devices[0].deviceID, "d1")
        XCTAssertTrue(devices[0].isActive)
        XCTAssertTrue(devices[1].isRestricted)
    }

    // MARK: - Error mapping

    func testPostErrorMapping401_403_404_429_500() async {
        let cases: [(Int, [String: String], (SpotifyAPIError) -> Bool)] = [
            (401, [:], { if case .unauthorized = $0 { true } else { false } }),
            (403, [:], { if case .forbidden = $0 { true } else { false } }),
            (404, [:], { if case .notFound = $0 { true } else { false } }),
            (429, ["Retry-After": "3"], { if case .rateLimited(let retry) = $0 { retry == 3 } else { false } }),
            (500, [:], { if case .server = $0 { true } else { false } }),
        ]
        for (status, headers, validate) in cases {
            let response = QueueHTTPClient.Response.json(
                #"{"error":{"status":\#(status),"message":"oops"}}"#,
                statusCode: status,
                headers: headers
            )
            // A 401 is sent once more with a refreshed token; it maps when that one is refused too.
            let (api, _, _) = makeAPI(status == 401 ? [response, response] : [response])
            do {
                try await api.next(deviceID: "d")
                XCTFail("expected throw for \(status)")
            } catch let e as SpotifyAPIError {
                XCTAssertTrue(validate(e), "wrong mapping for \(status): \(e)")
            } catch {
                XCTFail("expected SpotifyAPIError for \(status), got \(error)")
            }
        }
    }

    func testRetryAfterHeaderHTTPDateFormatParsed() async {
        // Sat, 01 Jan 2050 00:00:00 GMT is well in the future relative to test execution.
        let (api, _, _) = makeAPI([
            .json(
                #"{"error":{"status":429,"message":"slow"}}"#,
                statusCode: 429,
                headers: ["Retry-After": "Sat, 01 Jan 2050 00:00:00 GMT"]
            )
        ])
        do {
            try await api.next(deviceID: "d")
            XCTFail("expected throw")
        } catch let .rateLimited(retry) as SpotifyAPIError {
            XCTAssertNotNil(retry)
            XCTAssertGreaterThan(retry ?? 0, 0)
        } catch {
            XCTFail("\(error)")
        }
    }

    func testMalformedRetryAfterHeaderReturnsNilRetry() async {
        let (api, _, _) = makeAPI([
            .json(
                #"{"error":{"status":429,"message":"slow"}}"#,
                statusCode: 429,
                headers: ["Retry-After": "not-a-number-or-date"]
            )
        ])
        do {
            try await api.next(deviceID: "d")
            XCTFail("expected throw")
        } catch let .rateLimited(retry) as SpotifyAPIError {
            XCTAssertNil(retry)
        } catch {
            XCTFail("\(error)")
        }
    }

    // MARK: - GET retry (only for retryable paths)

    func testFetchPlayerSnapshotRetriesOn500ThenSucceeds() async throws {
        let (api, http, _) = makeAPI([
            .json(#"{"error":{"status":500,"message":"boom"}}"#, statusCode: 500),
            .json(#"{"shuffle_state":false,"repeat_state":"off","is_playing":false}"#),
        ])

        let snapshot = try await api.fetchPlayerSnapshot()

        XCTAssertNotNil(snapshot)
        XCTAssertEqual(http.requests.count, 2, "should retry once on 500")
    }

    func testFetchAvailableDevicesRetriesOn429UsingRetryAfter() async throws {
        let (api, http, _) = makeAPI([
            .json(#"{"error":{"status":429,"message":"slow"}}"#, statusCode: 429, headers: ["Retry-After": "0"]),
            .json(#"{"devices":[]}"#),
        ])

        _ = try await api.fetchAvailableDevices()

        XCTAssertEqual(http.requests.count, 2)
    }

    func testFetchQueueDoesNotRetryOn500_BecauseQueuePathIsNotInRetryList() async {
        let (api, http, _) = makeAPI([
            .json(#"{"error":{"status":500,"message":"boom"}}"#, statusCode: 500)
        ])

        do {
            _ = try await api.fetchQueue()
            XCTFail("expected throw")
        } catch {
            XCTAssertEqual(http.requests.count, 1, "fetchQueue must not retry")
        }
    }

    func testFetchPlayerSnapshotEventuallyFailsAfterMaxRetries() async {
        let (api, http, _) = makeAPI([
            .json(#"{"error":{"status":500,"message":"boom"}}"#, statusCode: 500, headers: ["Retry-After": "0"]),
            .json(#"{"error":{"status":500,"message":"boom"}}"#, statusCode: 500, headers: ["Retry-After": "0"]),
            .json(#"{"error":{"status":500,"message":"boom"}}"#, statusCode: 500, headers: ["Retry-After": "0"]),
        ])

        do {
            _ = try await api.fetchPlayerSnapshot()
            XCTFail("expected throw")
        } catch let e as SpotifyAPIError {
            // Expected case, nothing to assert beyond the match.
            if case .server = e {} else { XCTFail("got \(e)") }
            XCTAssertEqual(http.requests.count, 3, "must give up after maxGETRetryAttempts")
        } catch {
            XCTFail("wrong error \(error)")
        }
    }

    func testFetchPlayerSnapshotRetriesOnTransientNetworkError() async throws {
        let http = FlakyThenJSONHTTPClient(
            failures: [URLError(.timedOut)],
            finalJSON: #"{"shuffle_state":false,"repeat_state":"off","is_playing":false}"#
        )
        let api = SpotifyPlaybackAPI(tokenProvider: StaticPlaybackTokenProvider(token: "t"), httpClient: http)

        let snapshot = try await api.fetchPlayerSnapshot()
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(http.attempts, 2)
    }

    func testFetchPlayerSnapshotCoalescesConcurrentCallers() async throws {
        let held = MockCallHold()
        let http = CountingHeldHTTPClient(
            hold: held,
            json: #"{"shuffle_state":true,"repeat_state":"off","is_playing":true}"#
        )
        let api = SpotifyPlaybackAPI(tokenProvider: StaticPlaybackTokenProvider(token: "t"), httpClient: http)

        let first = Task { try await api.fetchPlayerSnapshot() }
        let didStartFetch = await held.entered.wait(timeout: .seconds(mustHappenTimeout))
        XCTAssertTrue(didStartFetch, "the first caller should start the GET")
        let second = Task { try await api.fetchPlayerSnapshot() }
        // Until the second caller joined the GET under way, or sent its own (which releases the hold).
        let deadline = ContinuousClock.now + .seconds(mustHappenTimeout)
        while await api.joinedPlayerSnapshotCallers() == 0, http.requestsStarted < 2, ContinuousClock.now < deadline {
            await Task.yield()
        }
        held.release()
        let (firstSnapshot, secondSnapshot) = try await (first.value, second.value)

        XCTAssertEqual(
            http.requestsStarted, 1, "Concurrent fetchPlayerSnapshot calls must share one GET /v1/me/player.")
        let shared = try XCTUnwrap(firstSnapshot, "the first caller got no snapshot")
        XCTAssertTrue(shared.isPlaying)
        XCTAssertEqual(secondSnapshot, shared, "the caller that joined must get the same snapshot")
    }

    func testFetchPlayerSnapshotPropagatesNonRetryableURLError() async {
        let http = AlwaysFailHTTPClient(error: URLError(.userAuthenticationRequired))
        let api = SpotifyPlaybackAPI(tokenProvider: StaticPlaybackTokenProvider(token: "t"), httpClient: http)
        do {
            _ = try await api.fetchPlayerSnapshot()
            XCTFail("expected throw")
        } catch let e as URLError {
            XCTAssertEqual(e.code, .userAuthenticationRequired)
        } catch {
            XCTFail("\(error)")
        }
    }
}

// MARK: - Log lines (#636)

extension SpotifyPlaybackAPITests {
    /// The player poll fails twice offline: one line says it retries, one says it gave up, each
    /// with the error's code and neither with the token.
    func testAFailingPlayerReadLogsTheRetryAndTheFailureWithTheCode() async throws {
        let marker = UUID().uuidString
        let http = FlakyThenJSONHTTPClient(
            failures: [
                URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: "first \(marker)"]),
                URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "second \(marker)"]),
            ],
            finalJSON: "{}"
        )
        let api = SpotifyPlaybackAPI(
            tokenProvider: StaticPlaybackTokenProvider(token: "token-\(marker)"), httpClient: http)

        do {
            _ = try await api.fetchPlayerSnapshot()
            XCTFail("expected throw")
        } catch {}

        let lines = try SpotiglassLogReader.lines(containing: marker)
        let retry = try XCTUnwrap(lines.first { $0.contains("first \(marker)") }, "\(lines)")
        XCTAssertTrue(retry.contains("[INFO] [api] Spotify GET /v1/me/player failed on attempt 1"), retry)
        XCTAssertTrue(retry.contains("\(NSURLErrorDomain) \(URLError.timedOut.rawValue)"), retry)
        XCTAssertTrue(retry.contains("retrying in"), retry)
        let failed = lines.filter { $0.contains("[ERROR]") }
        XCTAssertEqual(failed.count, 1, "\(failed)")
        XCTAssertTrue(failed[0].contains("Spotify GET /v1/me/player failed on attempt 2"), failed[0])
        XCTAssertTrue(failed[0].contains("\(NSURLErrorDomain) \(URLError.badServerResponse.rawValue)"), failed[0])
        XCTAssertFalse(lines.joined().contains("token-"), "The token reached the log: \(lines)")
    }

    /// A player read Spotify answers with an error status: one line with the status and
    /// Spotify's message.
    func testAPlayerReadSpotifyRejectsLogsOneLineWithTheStatus() async throws {
        let marker = UUID().uuidString
        let (api, _, _) = makeAPI([
            .json(#"{"error":{"status":404,"message":"no device \#(marker)"}}"#, statusCode: 404)
        ])

        do {
            _ = try await api.fetchQueue()
            XCTFail("expected throw")
        } catch {}

        let failed = try SpotiglassLogReader.lines(containing: marker).filter { $0.contains("[ERROR]") }
        XCTAssertEqual(failed.count, 1, "\(failed)")
        XCTAssertTrue(failed[0].contains("Spotify GET /v1/me/player/queue -> status=404"), failed[0])
    }

    /// A command that fails before any answer, with the error URLSession really gives: its
    /// address (the device in the query) rides along. One error line with the code and without
    /// the token; the Mac's log keeps the address (#734), the copy for a bug report hides the device.
    func testAFailingSendLogsTheCodeWithoutTheTokenAndTheReportCopyHidesTheDevice() async throws {
        let marker = UUID().uuidString
        let http = TimingOutWithTheRequestsAddressHTTPClient(description: "timed out \(marker)")
        let api = SpotifyPlaybackAPI(
            tokenProvider: StaticPlaybackTokenProvider(token: "token-\(marker)"), httpClient: http)

        do {
            try await api.setShuffle(enabled: true, deviceID: "device-\(marker)")
            XCTFail("expected throw")
        } catch {}

        let failed = try SpotiglassLogReader.lines(containing: marker).filter { $0.contains("[ERROR]") }
        XCTAssertEqual(failed.count, 1, "\(failed)")
        let line = failed[0]
        XCTAssertTrue(line.contains("Spotify PUT /v1/me/player/shuffle failed"), line)
        XCTAssertTrue(line.contains("\(NSURLErrorDomain) \(URLError.timedOut.rawValue)"), line)
        XCTAssertTrue(line.contains("device_id=device-\(marker)"), "The fixture must carry the address: \(line)")
        XCTAssertFalse(line.contains("token-"), line)
        var cleaner = BugReportLogCopy.Cleaner(ownWords: [], salt: Data(count: 16))
        let reported = cleaner.clean(line)
        XCTAssertFalse(reported.contains("device-"), reported)
        XCTAssertTrue(reported.contains("\(NSURLErrorDomain) \(URLError.timedOut.rawValue)"), reported)
    }

    /// A command a newer one replaced comes back as URLSession's "cancelled" (-999): nothing
    /// failed, so it is no error line.
    func testACancelledSendIsNotLoggedAsAnError() async throws {
        let marker = UUID().uuidString
        let http = AlwaysFailHTTPClient(
            error: URLError(.cancelled, userInfo: [NSLocalizedDescriptionKey: "cancelled \(marker)"]))
        let api = SpotifyPlaybackAPI(tokenProvider: StaticPlaybackTokenProvider(token: "t"), httpClient: http)

        do {
            try await api.setShuffle(enabled: true, deviceID: "device-1")
            XCTFail("expected throw")
        } catch {}

        let lines = try SpotiglassLogReader.lines(containing: marker)
        XCTAssertFalse(lines.contains { $0.contains("[ERROR]") }, "\(lines)")
        XCTAssertTrue(
            lines.contains { $0.contains("[INFO] [api] Spotify PUT /v1/me/player/shuffle cancelled") }, "\(lines)")
    }

    /// A player read URLSession cancels (-999) is not retried and leaves no error line.
    func testACancelledPlayerReadIsNotLoggedAsAnError() async throws {
        let marker = UUID().uuidString
        let http = AlwaysFailHTTPClient(
            error: URLError(.cancelled, userInfo: [NSLocalizedDescriptionKey: "cancelled \(marker)"]))
        let api = SpotifyPlaybackAPI(tokenProvider: StaticPlaybackTokenProvider(token: "t"), httpClient: http)

        do {
            _ = try await api.fetchPlayerSnapshot()
            XCTFail("expected throw")
        } catch {}

        let lines = try SpotiglassLogReader.lines(containing: marker)
        XCTAssertFalse(lines.contains { $0.contains("[ERROR]") }, "\(lines)")
    }
}

// MARK: - 401 refresh (#598)

extension SpotifyPlaybackAPITests {
    /// The player poll got a 401 when the token ran out between refreshes: it went to the player
    /// as is and the bar kept reading every 2 s. Now the token is refreshed once and the read
    /// sent again, like the rest of the API does.
    func testPlayerRead401RefreshesTheTokenOnceAndAsksAgain() async throws {
        let http = QueueHTTPClient([
            .json(#"{"error":{"status":401,"message":"The access token expired"}}"#, statusCode: 401),
            .json(#"{"shuffle_state":false,"repeat_state":"off","is_playing":true,"device":null,"item":null}"#),
        ])
        let token = RefreshingPlaybackTokenProvider()
        let api = SpotifyPlaybackAPI(tokenProvider: token, httpClient: http)

        let snapshot = try await api.fetchPlayerSnapshot()

        XCTAssertEqual(snapshot?.isPlaying, true)
        XCTAssertEqual(token.rejectedTokens, ["old"])
        XCTAssertEqual(
            http.requests.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer old", "Bearer new"])
    }

    func testPlayerCommand401RefreshesTheTokenOnceAndSendsAgain() async throws {
        let http = QueueHTTPClient([
            .json(#"{"error":{"status":401,"message":"The access token expired"}}"#, statusCode: 401),
            .json("", statusCode: 204),
        ])
        let token = RefreshingPlaybackTokenProvider()
        let api = SpotifyPlaybackAPI(tokenProvider: token, httpClient: http)

        try await api.pause(deviceID: "d")

        XCTAssertEqual(token.rejectedTokens, ["old"])
        XCTAssertEqual(
            http.requests.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer old", "Bearer new"])
    }

    /// The token refresh after a 401 that URLSession cancels (-999, a newer command replaced
    /// this one): the cancellation reaches the caller, nothing is sent again and no error line.
    func testACancelledTokenRefreshAfterA401IsNotLoggedAsAnError() async throws {
        let marker = UUID().uuidString
        let http = QueueHTTPClient([
            .json(#"{"error":{"status":401,"message":"The access token expired"}}"#, statusCode: 401)
        ])
        let api = SpotifyPlaybackAPI(
            tokenProvider: CancelledRefreshTokenProvider(
                error: URLError(.cancelled, userInfo: [NSLocalizedDescriptionKey: "cancelled \(marker)"])),
            httpClient: http)

        do {
            try await api.pause(deviceID: "d")
            XCTFail("expected throw")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .cancelled, "\(error)")
        }

        XCTAssertEqual(http.requests.count, 1)
        let lines = try SpotiglassLogReader.lines(containing: marker)
        XCTAssertFalse(lines.contains { $0.contains("[ERROR]") }, "\(lines)")
    }

    /// A second 401 means the sign-in itself is gone: no third request, and the player hears
    /// "unauthorized" (shown as "sign in again").
    func testPlayerRead401TwiceThrowsUnauthorizedWithoutAThirdRequest() async {
        let refused = QueueHTTPClient.Response.json(
            #"{"error":{"status":401,"message":"Invalid access token"}}"#, statusCode: 401)
        let http = QueueHTTPClient([refused, refused, refused])
        let token = RefreshingPlaybackTokenProvider()
        let api = SpotifyPlaybackAPI(tokenProvider: token, httpClient: http)

        await XCTAssertThrowsSpotifyAPIError(try await api.fetchPlayerSnapshot(), .unauthorized)
        XCTAssertEqual(http.requests.count, 2)
        XCTAssertEqual(token.rejectedTokens, ["old"])
    }
}

// MARK: - Test support

@MainActor
private final class StaticPlaybackTokenProvider: PlaybackAccessTokenProviding {
    let token: String
    init(token: String) { self.token = token }
    func playbackAccessToken() async throws -> String { token }
    func refreshedPlaybackAccessToken() async throws -> String { token }
}

/// Hands out a token, then fails the refresh a 401 asks for.
private final class CancelledRefreshTokenProvider: PlaybackAccessTokenProviding {
    let error: Error
    init(error: Error) { self.error = error }
    func playbackAccessToken() async throws -> String { "t" }
    func refreshedPlaybackAccessToken() async throws -> String { throw error }
}

/// Hands out "old" until a 401 asks for a refresh, then "new".
@MainActor
private final class RefreshingPlaybackTokenProvider: PlaybackAccessTokenProviding {
    private var token = "old"
    private(set) var rejectedTokens: [String] = []
    func playbackAccessToken() async throws -> String { token }
    func refreshedPlaybackAccessToken() async throws -> String {
        token = "new"
        return token
    }
    func refreshedPlaybackAccessToken(afterRejecting rejectedToken: String) async throws -> String {
        rejectedTokens.append(rejectedToken)
        return try await refreshedPlaybackAccessToken()
    }
}

private final class FlakyThenJSONHTTPClient: HTTPClient, @unchecked Sendable {
    private var failures: [Error]
    private let finalJSON: String
    private(set) var attempts: Int = 0

    init(failures: [Error], finalJSON: String) {
        self.failures = failures
        self.finalJSON = finalJSON
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        attempts += 1
        if !failures.isEmpty {
            throw failures.removeFirst()
        }
        let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data(finalJSON.utf8), resp)
    }
}

/// Fails the way URLSession does: the error carries the address it was sent to.
private struct TimingOutWithTheRequestsAddressHTTPClient: HTTPClient {
    let description: String
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw URLError(
            .timedOut,
            userInfo: [
                NSLocalizedDescriptionKey: description,
                NSURLErrorFailingURLErrorKey: request.url!,
                NSURLErrorFailingURLStringErrorKey: request.url!.absoluteString,
            ])
    }
}

private final class AlwaysFailHTTPClient: HTTPClient, @unchecked Sendable {
    let error: Error
    init(error: Error) { self.error = error }
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw error
    }
}

/// Counts requests and holds the first one until the test releases it.
private final class CountingHeldHTTPClient: HTTPClient, @unchecked Sendable {
    private let hold: MockCallHold
    private let json: String
    private let lock = NSLock()
    private var started = 0
    var requestsStarted: Int { lock.withLock { started } }

    init(hold: MockCallHold, json: String) {
        self.hold = hold
        self.json = json
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { started += 1 }
        await hold.pass()
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data(json.utf8), response)
    }
}

extension SpotifyPlaybackAPITests {
    /// Playback's device list used to sleep 8 s and send again inside a two-minute cooldown.
    func testPlaybackHandsBackALongCooldownWithoutSendingAgain() async {
        let http = QueueHTTPClient([
            .json(#"{"error":{"status":429,"message":"Slow"}}"#, statusCode: 429, headers: ["Retry-After": "120"]),
            .json(#"{"devices":[]}"#),
        ])
        let api = SpotifyPlaybackAPI(tokenProvider: StaticPlaybackTokenProvider(token: "t"), httpClient: http)
        do {
            _ = try await api.fetchAvailableDevices()
            XCTFail("expected rateLimited")
        } catch let .rateLimited(retryAfter) as SpotifyAPIError {
            XCTAssertEqual(retryAfter, 120)
        } catch {
            XCTFail("\(error)")
        }
        XCTAssertEqual(http.requests.count, 1)
    }
}
