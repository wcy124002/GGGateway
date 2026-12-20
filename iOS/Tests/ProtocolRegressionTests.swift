import Foundation
import XCTest
@testable import GGGateway

final class ProtocolRegressionTests: XCTestCase {
    func testGeminiAliasesLeaveToolArgumentsAndSchemaPropertyNamesIntact() throws {
        let request = try JSONValue.parse("""
            {
              "contents": [
                {"role": "user", "parts": [{"text": "Read the file"}]},
                {"role": "model", "parts": [{"function_call": {"name": "read",
                    "args": {"top_k": 3, "nested": {"mime_type": "text/plain"}}}}]},
                {"role": "user", "parts": [{"function_response": {"name": "read",
                    "response": {"mime_type": "text/plain", "top_k": 3}}},
                    {"inline_data": {"mime_type": "image/png", "data": "AA=="}}]}
              ],
              "generation_config": {"topK": null, "top_k": 12, "max_output_tokens": 400},
              "tools": [{"function_declarations": [{"name": "read",
                "parameters_json_schema": {"properties": {
                    "top_k": {"type": "integer"}, "mime_type": {"type": "string"}},
                    "required": ["top_k", "mime_type"]}}]}]
            }
            """)
        let spec = try XCTUnwrap(PlaygroundModelCatalog.resolve("pg-gemini-4-neon"))
        let result = try APIConverters.prepareNativeGeminiRequest(request, spec: spec)
        XCTAssertEqual(result["generationConfig"]?["topK"], .int(12))
        XCTAssertEqual(result["generationConfig"]?["maxOutputTokens"], .int(400))
        let function = result["contents"]?[1]?["parts"]?[0]
        XCTAssertEqual(function?["functionCall"]?["args"]?["top_k"], .int(3))
        XCTAssertEqual(function?["functionCall"]?["args"]?["nested"]?["mime_type"], .string("text/plain"))
        XCTAssertEqual(function?["thoughtSignature"], .string(ThoughtSignatureCache.functionCallFallbackSignature))
        XCTAssertTrue(ThoughtSignatureCache.requiresFunctionCallSignature(upstreamModel: "gemini-4-future-preview"))
        XCTAssertTrue(ThoughtSignatureCache.requiresFunctionCallSignature(upstreamModel: "gemini-4-neon", supportedThinkingLevels: []))
        XCTAssertTrue(ThoughtSignatureCache.requiresFunctionCallSignature(upstreamModel: "gemini-3-flash-preview", supportedThinkingLevels: []))
        XCTAssertTrue(ThoughtSignatureCache.requiresFunctionCallSignature(upstreamModel: "gemini-helium", supportedThinkingLevels: []))
        XCTAssertTrue(ThoughtSignatureCache.requiresFunctionCallSignature(upstreamModel: "gemini-helium", supportedThinkingLevels: ["MINIMAL", "LOW", "MEDIUM", "HIGH", "XHIGH"]))
        XCTAssertTrue(ThoughtSignatureCache.requiresFunctionCallSignature(upstreamModel: "gemini-lithium", supportedThinkingLevels: ["LOW", "HIGH"]))
        XCTAssertFalse(ThoughtSignatureCache.requiresFunctionCallSignature(upstreamModel: "gemini-lithium", supportedThinkingLevels: []))
        XCTAssertTrue(ThoughtSignatureCache.requiresFunctionCallSignature(upstreamModel: "gemini-helium"))
        XCTAssertFalse(ThoughtSignatureCache.requiresFunctionCallSignature(upstreamModel: "gemini-2.5-pro", supportedThinkingLevels: []))
        XCTAssertFalse(ThoughtSignatureCache.requiresFunctionCallSignature(upstreamModel: "gemini-2.5-pro", supportedThinkingLevels: ["LOW"]))
        XCTAssertFalse(ThoughtSignatureCache.requiresFunctionCallSignature(upstreamModel: "gemini-omni-1.2-flash"))
        XCTAssertFalse(ThoughtSignatureCache.requiresFunctionCallSignature(upstreamModel: "gemma-4-31b-it", supportedThinkingLevels: ["MINIMAL", "HIGH"]))

        let heliumSpec = try XCTUnwrap(PlaygroundModelCatalog.resolve("pg-gemini-helium"))
        let heliumResult = try APIConverters.prepareNativeGeminiRequest(request, spec: heliumSpec)
        XCTAssertEqual(heliumResult["contents"]?[1]?["parts"]?[0]?["thoughtSignature"], .string(ThoughtSignatureCache.functionCallFallbackSignature))
        for tier in [AccountTier.free, .pro, .proTrial, .ultra, .ultraTrial] {
            XCTAssertEqual(ModelQuotaStore.builtInCap(for: "gemini-helium", tier: tier), ModelQuotaStore.builtInCap(for: "gemini-4-hydrogen", tier: tier))
        }
        let toolResult = result["contents"]?[2]?["parts"]
        XCTAssertEqual(toolResult?[0]?["functionResponse"]?["response"]?["mime_type"], .string("text/plain"))
        XCTAssertEqual(toolResult?[1]?["inlineData"]?["mimeType"], .string("image/png"))
        let schema = result["tools"]?[0]?["functionDeclarations"]?[0]?["parametersJsonSchema"]
        XCTAssertEqual(schema?["properties"]?["top_k"]?["type"], .string("INTEGER"))
        XCTAssertEqual(schema?["properties"]?["mime_type"]?["type"], .string("STRING"))
        XCTAssertEqual(schema?["required"], .array([.string("top_k"), .string("mime_type")]))
    }

    func testNullOpenAIMaxCompletionTokensFallsBackToMaxTokens() throws {
        let spec = try XCTUnwrap(PlaygroundModelCatalog.resolve("pg-gemini-4-neon"))
        let request = try JSONValue.parse("""
            {"messages":[{"role":"user","content":"Hello"}],"max_completion_tokens":null,"max_tokens":123}
            """)
        let body = try APIConverters.openAIToGeminiRequest(request, spec: spec)
        XCTAssertEqual(body["generationConfig"]?["maxOutputTokens"], .int(123))
    }

    func testNullThinkingFieldsDoNotShadowValidAlternatives() throws {
        let spec = try XCTUnwrap(PlaygroundModelCatalog.resolve("pg-gemini-4-neon"))
        let first = try JSONValue.parse("""
            {"messages":[{"role":"user","content":"Hello"}],"thinking":null,
             "extra_body":{"thinking":{"type":"enabled","budget_tokens":null,"budgetTokens":257}}}
            """)
        let converted = try APIConverters.openAIToGeminiRequest(first, spec: spec)
        XCTAssertEqual(converted["generationConfig"]?["thinkingConfig"]?["thinkingBudget"], .int(257))

        let second = try JSONValue.parse("""
            {"messages":[{"role":"user","content":"Hello"}],
             "extra_body":{"google":{"thinking_config":null,"thinkingConfig":{"thinking_budget":384}}}}
            """)
        let alternative = try APIConverters.openAIToGeminiRequest(second, spec: spec)
        XCTAssertEqual(alternative["generationConfig"]?["thinkingConfig"]?["thinkingBudget"], .int(384))
    }

    func testWireEncoderUsesToolAndThinkingAliasesWhenCanonicalValuesAreNull() throws {
        let request = try JSONValue.parse("""
            {"contents":[{"role":"user","parts":[{"text":"Hello"}]}],
             "generationConfig":{"thinkingConfig":null,"thinking_config":{"thinkingBudget":null,"thinking_budget":192}},
             "toolConfig":{"functionCallingConfig":null,"function_calling_config":{"mode":"ANY",
               "allowedFunctionNames":null,"allowed_function_names":["kept"]}},
             "tools":[{"functionDeclarations":[{"name":"omitted"},{"name":"kept","parameters":{"type":"object",
               "properties":{"first":{"type":"string"},"last":{"type":"string"}},
               "propertyOrdering":null,"property_ordering":["last","first"]}}]}]}
            """)
        let wire = JSONValue.array(try MakerSuiteWireEncoder.encodeRequest(request, upstreamModel: "gemini-4-neon"))
        let thinking = wire[MakerSuiteWireEncoder.RequestSlot.config]?[MakerSuiteWireEncoder.ConfigSlot.thinking]
        XCTAssertEqual(thinking?[1], .int(192))
        let functions = wire[MakerSuiteWireEncoder.RequestSlot.tools]?[0]?[1]
        XCTAssertEqual(functions?.arrayValue?.count, 1)
        XCTAssertEqual(functions?[0]?[0], .string("kept"))
        XCTAssertEqual(functions?[0]?[2]?[MakerSuiteWireEncoder.SchemaSlot.propertyOrdering], .array([.string("last"), .string("first")]))
    }

    func testOpenAIStreamFinishesWithToolCallsWhenTheUpstreamReasonIsMissing() throws {
        let converter = APIConverters.OpenAIStreamConverter(requestedModel: "neon", upstreamModel: "gemini-4-neon")
        let part = GeminiPartDecoded(functionCall: (id: "call_1", name: "lookup", args: .object([:])))
        let piece = try XCTUnwrap(converter.convert(GeminiDecodedChunk(parts: [part], hasCandidate: true)))
        XCTAssertEqual(piece["choices"]?[0]?["delta"]?["tool_calls"]?[0]?["id"], .string("call_1"))
        XCTAssertEqual(converter.finish()?["choices"]?[0]?["finish_reason"], .string("tool_calls"))
    }

    func testPlaywrightStorageStateAcceptsSessionThirdPartyCookieAndPrefersValidPersistentCookie() throws {
        let input = """
            {"cookies":[
              {"name":"__Secure-3PAPISID","value":"session","domain":".google.com","path":"/","expires":-1},
              {"name":"__Secure-3PAPISID","value":"persistent","domain":".google.com","path":"/","expires":4102444800},
              {"name":"SAPISID","value":"old","domain":".google.com","path":"/","expires":2},
              {"name":"SID","value":"expired","domain":".google.com","path":"/","expires":0},
              {"name":"HSID","value":"expired","domain":".google.com","path":"/","expires":-2}
            ],"origins":[{"origin":"https://aistudio.google.com","localStorage":[]}]}
            """
        var session = StoredSession()
        session.cookies = try CookieImport.parse(input)
        XCTAssertEqual(session.cookies.map(\.value), ["session", "persistent"])
        XCTAssertNil(session.cookies[0].expiresAt)
        XCTAssertTrue(session.hasSAPISID)
        XCTAssertEqual(session.sapisidValues?.sapisid, "persistent")
        XCTAssertEqual(session.sapisidValues?.sapisid3p, "persistent")
        XCTAssertEqual(session.effectiveCookies().map(\.value), ["persistent"])

        let sessionCookie = session.cookies[0]
        session.cookies = [AuthCookieRecord(name: "SAPISID", value: "expired", expiresAt: 2)]
        XCTAssertFalse(session.hasSAPISID)
        XCTAssertThrowsError(try CookieImport.parse("""
            {"cookies":[{"name":"SAPISID","value":"old","domain":".google.com","expires":0}]}
            """))
        session.cookies = [sessionCookie]
        XCTAssertTrue(session.hasSAPISID)
        XCTAssertEqual(session.sapisidValues?.sapisid3p, "session")
    }

    func testRestoredCookieRecordsCannotTurnExpiredCredentialsIntoSessionCookies() {
        for expiresAt in [0.0, -1.0, -2.0, 2.0] {
            XCTAssertNil(AuthCookieRecord(name: "SID", value: "expired", expiresAt: expiresAt).toHTTPCookie())
        }
        XCTAssertNotNil(AuthCookieRecord(name: "SID", value: "session").toHTTPCookie())
    }

    func testAllCookieImportFormatsDropBlankValuesBeforeSaving() throws {
        for input in [
            "Cookie: SAPISID=valid; SID=; HSID=  ",
            #"{"SAPISID":"valid","SID":"","HSID":"   "}"#,
            #"[{"name":"SAPISID","value":"valid"},{"name":"SID","value":""},{"name":"HSID","value":"   "}]"#
        ] {
            XCTAssertEqual(try CookieImport.parse(input).map(\.name), ["SAPISID"])
        }
    }

    func testHistoricalBlankCookiesDoNotRestoreIntoWebKitOrCountAsLogin() {
        let cookies = [
            AuthCookieRecord(name: "SAPISID", value: ""),
            AuthCookieRecord(name: "SAPISID", value: " \n\t "),
            AuthCookieRecord(name: " \t ", value: "fixture")
        ]
        XCTAssertTrue(cookies.compactMap { $0.toHTTPCookie() }.isEmpty)
        var session = StoredSession()
        session.cookies = cookies
        XCTAssertFalse(session.hasSAPISID)
        XCTAssertTrue(session.effectiveCookies().isEmpty)
    }

    func testWebLoginExitConfirmationOnlyProtectsUnsavedSessions() {
        var session = StoredSession()
        XCTAssertEqual(WebLoginSaveState(session: session, existing: nil), .signedOut)
        session.cookies = [AuthCookieRecord(name: "SAPISID", value: "first")]
        session.email = "one@example.com"
        XCTAssertEqual(WebLoginSaveState(session: session, existing: nil), .unsaved)

        var account = AccountProfile(id: UUID(), label: "Account")
        account.session = session
        session.cookies.append(AuthCookieRecord(name: "SIDCC", value: "rotated"))
        XCTAssertEqual(WebLoginSaveState(session: session, existing: account), .saved)
        session.authUserIndex = "1"
        XCTAssertEqual(WebLoginSaveState(session: session, existing: account), .unsaved)
        session.authUserIndex = "0"
        session.email = "two@example.com"
        XCTAssertEqual(WebLoginSaveState(session: session, existing: account), .unsaved)
        session = account.session
        session.cookies = [AuthCookieRecord(name: "SAPISID", value: "second")]
        XCTAssertEqual(WebLoginSaveState(session: session, existing: account), .unsaved)
        account.loginRequired = true
        XCTAssertEqual(WebLoginSaveState(session: account.session, existing: account), .unsaved)
        XCTAssertEqual(WebLoginSaveState(session: StoredSession(), existing: account), .signedOut)
    }

    func testFirstSignerMetadataPreservesCredentialRevision() {
        var imported = StoredSession()
        imported.cookies = [AuthCookieRecord(name: "SAPISID", value: "session")]

        var discovered = imported
        discovered.authUserIndex = "1"
        discovered.email = "account@example.com"
        XCTAssertFalse(discovered.invalidatesCredentialRevision(comparedTo: imported))

        var replaced = discovered
        replaced.email = "another@example.com"
        XCTAssertTrue(replaced.invalidatesCredentialRevision(comparedTo: discovered))
        replaced = discovered
        replaced.cookies = []
        XCTAssertTrue(replaced.invalidatesCredentialRevision(comparedTo: discovered))
    }

    func testAdoptingLoginCookiesClearsMetadataFromPreviousGoogleAccount() {
        var session = StoredSession()
        session.email = "previous@example.com"
        session.apiKey = "previous"
        session.accountTier = .ultra
        session.templateHeaders = ["x-goog-authuser": "1", "x-aistudio-g1-tier": "ultra"]
        session.authUserIndex = "1"

        let cookies = [AuthCookieRecord(name: "SAPISID", value: "current")]
        session.replaceLoginCookies(cookies, authUserIndex: nil)
        XCTAssertEqual(session.cookies, cookies)
        XCTAssertTrue(session.email.isEmpty)
        XCTAssertTrue(session.apiKey.isEmpty)
        XCTAssertTrue(session.templateHeaders.isEmpty)
        XCTAssertEqual(session.accountTier, .unknown)
        XCTAssertEqual(session.authUserIndex, "1")
        session.replaceLoginCookies(cookies, authUserIndex: 3, email: " current@example.com ")
        XCTAssertEqual(session.authUserIndex, "3")
        XCTAssertEqual(session.email, "current@example.com")
    }

    func testReloginClearsRestrictionsWithoutResettingAccountCounters() {
        var profile = AccountProfile(id: UUID(), label: "Account", failureCount: 3)
        profile.loginRequired = true
        profile.verificationRequiredMessage = "Verification required"
        profile.cooldowns["*"] = CooldownEntry(until: Date().addingTimeInterval(60), reason: "test")
        profile.resetLoginRestrictions()
        XCTAssertNil(profile.loginRequired)
        XCTAssertNil(profile.verificationRequiredMessage)
        XCTAssertTrue(profile.cooldowns.isEmpty)
        XCTAssertEqual(profile.failureCount, 3)
    }

    func testTemporaryChatURLKeepsAccountIndexInItsPath() throws {
        let account = try XCTUnwrap(PlaygroundHookScript.temporaryChatURL(authUserIndex: " 03 "))
        XCTAssertEqual(account.host, "aistudio.google.com")
        XCTAssertEqual(account.path, "/u/3/prompts/new_chat")
        XCTAssertEqual(PlaygroundHookScript.authUserIndex(in: account), 3)
        let brokenIndex = try XCTUnwrap(PlaygroundHookScript.temporaryChatURL(authUserIndex: "1/2?temporary=false"))
        XCTAssertEqual(brokenIndex.path, "/prompts/new_chat")
        XCTAssertEqual(PlaygroundHookScript.authUserIndex(in: brokenIndex), 0)
        XCTAssertEqual(URLComponents(url: brokenIndex, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, "true")
    }

    func testContentDigestMatchesOfficialPartSelection() throws {
        XCTAssertEqual(MakerSuiteWireEncoder.contentDigest(for: []), MakerSuiteWireEncoder.sha256Hex(""))

        let body: JSONValue = .object([
            "contents": .array([
                .object([
                    "role": .string("user"),
                    "parts": .array([
                        .object(["text": .string("hello")]),
                        .object(["inlineData": .object(["mimeType": .string("image/png"), "data": .string("AQID")])]),
                        .object(["fileData": .object(["mimeType": .string("drive-doc-id"), "fileUri": .string("https://example.invalid/doc")])])
                    ])
                ]),
                .object([
                    "role": .string("model"),
                    "parts": .array([
                        .object(["executableCode": .object(["language": .string("PYTHON"), "code": .string("print(1)")])]),
                        .object(["codeExecutionResult": .object(["outcome": .string("OUTCOME_OK"), "output": .string("1")])]),
                        .object(["functionCall": .object(["name": .string("ping"), "args": .object([:])])]),
                        .object(["text": .string("done")])
                    ])
                ])
            ])
        ])
        let wire = try MakerSuiteWireEncoder.encodeRequest(body, upstreamModel: "gemini-4-neon")
        XCTAssertEqual(
            MakerSuiteWireEncoder.contentDigest(for: wire),
            MakerSuiteWireEncoder.sha256Hex("hello AQID drive-doc-id    done")
        )
    }

    func testJSONValueParseSanitizesLoneSurrogatesWithoutCorruptingValidPairsOrEscapes() throws {
        let payload = Data(
            #"{"low":"hi \ude08","high":"hi \ud83d","pair":"hi \ud83d\ude08","doubleHigh":"a \ud83d\ud83d\ude08","reversed":"\ude08\ud83d","escapedBackslash":"\\ude08","escapedPlusLone":"\\\ude08","key\ude08":"ok"}"#.utf8
        )
        let parsed = try JSONValue.parse(payload)
        XCTAssertEqual(parsed["low"]?.stringValue, "hi \u{FFFD}")
        XCTAssertEqual(parsed["high"]?.stringValue, "hi \u{FFFD}")
        XCTAssertEqual(parsed["pair"]?.stringValue, "hi 😈")
        XCTAssertEqual(parsed["doubleHigh"]?.stringValue, "a \u{FFFD}😈")
        XCTAssertEqual(parsed["reversed"]?.stringValue, "\u{FFFD}\u{FFFD}")
        XCTAssertEqual(parsed["escapedBackslash"]?.stringValue, #"\ude08"#)
        XCTAssertEqual(parsed["escapedPlusLone"]?.stringValue, "\\\u{FFFD}")
        XCTAssertEqual(parsed["key\u{FFFD}"]?.stringValue, "ok")

        // Raw WTF-8 / CESU-8 3-byte surrogate inside JSON string literal.
        var rawWtf8 = Data(#"{"raw":""#.utf8)
        rawWtf8.append(contentsOf: [0xED, 0xB8, 0x88]) // U+DE08 in WTF-8
        rawWtf8.append(Data(#""}"#.utf8))
        let parsedRaw = try JSONValue.parse(rawWtf8)
        XCTAssertEqual(parsedRaw["raw"]?.stringValue, "\u{FFFD}")

        // Valid JSON without lone surrogates incurs zero rewrite.
        let clean = Data(#"{"ok":"hello \ud83d\ude08 \\ude08"}"#.utf8)
        XCTAssertNil(JSONValue.sanitizingLoneSurrogates(in: clean))

        // Genuinely invalid JSON still throws.
        XCTAssertThrowsError(try JSONValue.parse(Data(#"{"bad": "\uZZZZ"}"#.utf8)))
        XCTAssertThrowsError(try JSONValue.parse(Data("{broken".utf8)))
    }

    func testUnsupportedFileURIAndExternalImageURLReturn400WhileAllowingYouTube() throws {
        let spec = try XCTUnwrap(PlaygroundModelCatalog.resolve("pg-gemini-4-neon"))

        let discordGemini = try JSONValue.parse(Data(
            #"{"contents":[{"role":"user","parts":[{"text":"hi"},{"file_data":{"mime_type":"image/webp","file_uri":"https://media.discordapp.net/attachments/1/2/img.png?format=webp"}}]}]}"#.utf8
        ))
        XCTAssertThrowsError(try APIConverters.prepareNativeGeminiRequest(discordGemini, spec: spec))

        let discordOpenAI = try JSONValue.parse(Data(
            #"{"model":"pg-gemini-4-neon","messages":[{"role":"user","content":[{"type":"image_url","image_url":{"url":"https://media.discordapp.net/attachments/1/2/img.png"}}]}]}"#.utf8
        ))
        XCTAssertThrowsError(try APIConverters.openAIToGeminiRequest(discordOpenAI, spec: spec))

        let youtubeGemini = try JSONValue.parse(Data(
            #"{"contents":[{"role":"user","parts":[{"text":"watch"},{"file_data":{"mime_type":"video/mp4","file_uri":"https://www.youtube.com/watch?v=dQw4w9WgXcQ"}}]}]}"#.utf8
        ))
        let normalizedYT = try APIConverters.prepareNativeGeminiRequest(youtubeGemini, spec: spec)
        XCTAssertEqual(normalizedYT["contents"]?[0]?["parts"]?[1]?["fileData"]?["fileUri"]?.stringValue, "https://www.youtube.com/watch?v=dQw4w9WgXcQ")
    }

    func testOpenAIThoughtSignaturePassthroughPriorityAndResponseEmission() throws {
        let spec = try XCTUnwrap(PlaygroundModelCatalog.resolve("pg-gemini-helium"))
        let cache = ThoughtSignatureCache()
        cache.set(upstreamModel: spec.upstreamModel, toolCallID: "call_client", signature: "cached-client")
        cache.set(upstreamModel: spec.upstreamModel, toolCallID: "call_cached", signature: "cached-only")

        let request = try JSONValue.parse("""
            {
              "model": "pg-gemini-helium",
              "messages": [
                {"role": "user", "content": "Run tools"},
                {"role": "assistant", "content": null, "tool_calls": [
                  {"id": "call_client", "type": "function", "function": {"name": "a", "arguments": "{}"}, "extra_content": {"google": {"thought_signature": "client-sig"}}},
                  {"id": "call_cached", "type": "function", "function": {"name": "b", "arguments": "{}"}},
                  {"type": "function", "function": {"name": "no_id", "arguments": "{}"}}
                ]},
                {"role": "tool", "tool_call_id": "call_client", "content": "ok"},
                {"role": "tool", "tool_call_id": "call_cached", "content": "ok"},
                {"role": "assistant", "content": null, "tool_calls": [
                  {"id": "call_fallback", "type": "function", "function": {"name": "c", "arguments": "{}"}}
                ]},
                {"role": "tool", "tool_call_id": "call_fallback", "content": "ok"}
              ]
            }
            """)
        let gemini = try APIConverters.openAIToGeminiRequest(request, spec: spec, cache: cache)
        XCTAssertEqual(gemini["contents"]?[1]?["parts"]?[0]?["thoughtSignature"], .string("client-sig"))
        XCTAssertEqual(gemini["contents"]?[1]?["parts"]?[1]?["thoughtSignature"], .string("cached-only"))
        XCTAssertNil(gemini["contents"]?[1]?["parts"]?[2]?["thoughtSignature"])
        XCTAssertEqual(gemini["contents"]?[3]?["parts"]?[0]?["thoughtSignature"], .string(ThoughtSignatureCache.functionCallFallbackSignature))

        let part = GeminiPartDecoded(thoughtSignature: "upstream-sig", functionCall: (id: "call_out", name: "lookup", args: .object(["q": .string("hi")])))
        let streamCache = ThoughtSignatureCache()
        let streamConverter = APIConverters.OpenAIStreamConverter(requestedModel: "pg-gemini-helium", upstreamModel: spec.upstreamModel, cache: streamCache)
        let streamChunk = try XCTUnwrap(streamConverter.convert(GeminiDecodedChunk(parts: [part], hasCandidate: true)))
        XCTAssertEqual(streamChunk["choices"]?[0]?["delta"]?["tool_calls"]?[0]?["extra_content"]?["google"]?["thought_signature"], JSONValue.string("upstream-sig"))
        XCTAssertEqual(streamCache.get(upstreamModel: spec.upstreamModel, toolCallID: "call_out"), "upstream-sig")

        let syncCache = ThoughtSignatureCache()
        let merged = GeminiDecodedChunk(parts: [part], finishReason: "STOP", hasCandidate: true).toGeminiJSONValue()
        let syncResp = APIConverters.openAINonStreamResponse(from: merged, requestedModel: "pg-gemini-helium", upstreamModel: spec.upstreamModel, cache: syncCache)
        XCTAssertEqual(syncResp["choices"]?[0]?["message"]?["tool_calls"]?[0]?["extra_content"]?["google"]?["thought_signature"], JSONValue.string("upstream-sig"))
        XCTAssertEqual(syncCache.get(upstreamModel: spec.upstreamModel, toolCallID: "call_out"), "upstream-sig")
    }
}
