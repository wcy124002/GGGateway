import Foundation

// MARK: - Thought Signature Cache

final class ThoughtSignatureCache: @unchecked Sendable {
    static let shared = ThoughtSignatureCache()
    static let functionCallFallbackSignature = "context_engineering_is_the_way_to_go"

    private struct Entry {
        let signature: String
        let expiresAt: Date
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private let ttl: TimeInterval = 2 * 3600

    init() {}

    func set(upstreamModel: String, toolCallID: String, signature: String) {
        let m = upstreamModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = toolCallID.trimmingCharacters(in: .whitespacesAndNewlines)
        let sig = signature.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !m.isEmpty, !id.isEmpty, !sig.isEmpty else { return }

        lock.lock()
        entries["pg/\(m):\(id)"] = Entry(signature: sig, expiresAt: Date().addingTimeInterval(ttl))
        lock.unlock()
    }

    func get(upstreamModel: String, toolCallID: String) -> String? {
        let m = upstreamModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = toolCallID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !m.isEmpty, !id.isEmpty else { return nil }
        let key = "pg/\(m):\(id)"

        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key] else { return nil }
        if Date() > entry.expiresAt {
            entries.removeValue(forKey: key)
            return nil
        }
        return entry.signature
    }

    static func requiresFunctionCallSignature(upstreamModel: String, supportedThinkingLevels: [String]? = nil) -> Bool {
        let lower = upstreamModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lower.hasPrefix("gemini-") else { return false }
        if lower.hasPrefix("gemini-3") || lower.hasPrefix("gemini-4") || lower == "gemini-helium" || lower.hasPrefix("gemini-helium-") {
            return true
        }
        if lower.hasPrefix("gemini-1") || lower.hasPrefix("gemini-2") || lower.hasPrefix("gemini-omni") {
            return false
        }
        if let levels = supportedThinkingLevels {
            return !levels.isEmpty
        }
        return true
    }
}

// MARK: - Tool Schema Cleaner

enum GeminiToolSchemaCleaner {
    private static let maxDepth = 24
    private static let maxExpandedNodes = 4_096
    private static let unsupportedKeys: Set<String> = [
        "$schema", "$defs", "definitions", "$id", "$comment", "strict",
        "additionalItems", "additionalProperties", "contains", "patternProperties",
        "dependencies", "propertyNames", "if", "then", "else",
        "contentEncoding", "contentMediaType", "example", "examples",
        "readOnly", "writeOnly", "title", "const"
    ]

    static func clean(_ value: JSONValue) -> JSONValue {
        var defs: [String: JSONValue] = [:]
        collectDefs(value, depth: 0, into: &defs)
        var remaining = maxExpandedNodes
        return cleanNode(value, depth: 0, defs: defs, visited: [], remaining: &remaining)
    }

    private static func collectDefs(_ value: JSONValue, depth: Int, into defs: inout [String: JSONValue]) {
        guard depth <= maxDepth else { return }
        switch value {
        case .object(let obj):
            for key in ["$defs", "definitions"] {
                if case .object(let defMap)? = obj[key] {
                    for (name, defVal) in defMap where defs[name] == nil {
                        defs[name] = defVal
                    }
                }
            }
            for (k, v) in obj where k != "$defs" && k != "definitions" {
                collectDefs(v, depth: depth + 1, into: &defs)
            }
        case .array(let arr):
            for item in arr {
                collectDefs(item, depth: depth + 1, into: &defs)
            }
        default:
            break
        }
    }

    private static func cleanNode(
        _ value: JSONValue, depth: Int, defs: [String: JSONValue], visited: Set<String>, remaining: inout Int,
        filterRequired: Bool = true
    ) -> JSONValue {
        guard depth <= maxDepth, remaining > 0 else { return .object([:]) }
        remaining -= 1
        switch value {
        case .array(let arr):
            var cleaned: [JSONValue] = []
            for item in arr {
                guard remaining > 0 else { break }
                cleaned.append(cleanNode(item, depth: depth + 1, defs: defs, visited: visited, remaining: &remaining))
            }
            return .array(cleaned)
        case .object(var obj):
            var branch = visited
            resolveRefs(&obj, defs: defs, visited: &branch, remaining: &remaining)

            if let order = obj["property_ordering"] {
                if obj["propertyOrdering"]?.arrayValue == nil {
                    obj["propertyOrdering"] = order
                }
                obj.removeValue(forKey: "property_ordering")
            }

            if let rawType = obj["type"] {
                if rawType.arrayValue?.contains(where: isNullType) == true {
                    obj["nullable"] = .bool(true)
                }
                if let normalized = normalizeType(rawType) {
                    obj["type"] = .string(normalized)
                } else {
                    obj.removeValue(forKey: "type")
                }
            }

            if case .object(let props)? = obj["properties"] {
                var cleanedProps: [String: JSONValue] = [:]
                for k in props.keys.sorted() {
                    guard remaining > 0, let v = props[k] else { break }
                    cleanedProps[k] = cleanNode(
                        v, depth: depth + 1, defs: defs, visited: branch, remaining: &remaining
                    )
                }
                obj["properties"] = .object(cleanedProps)
            } else {
                obj.removeValue(forKey: "properties")
            }

            if let rawItems = obj["items"] {
                obj["items"] = cleanNode(
                    rawItems, depth: depth + 1, defs: defs, visited: branch, remaining: &remaining
                )
            }

            // Composition branches are already cleaned. Merging after local children avoids expanding them twice.
            mergeUnionOrAllOf(&obj, key: "allOf", mergeAll: true, depth: depth, defs: defs, visited: branch, remaining: &remaining)
            mergeUnionOrAllOf(&obj, key: "anyOf", mergeAll: false, depth: depth, defs: defs, visited: branch, remaining: &remaining)
            mergeUnionOrAllOf(&obj, key: "oneOf", mergeAll: false, depth: depth, defs: defs, visited: branch, remaining: &remaining)

            if obj["type"] == nil {
                if obj["properties"] != nil {
                    obj["type"] = .string("OBJECT")
                } else if obj["items"] != nil {
                    obj["type"] = .string("ARRAY")
                }
            }

            if obj["type"]?.stringValue == "OBJECT", obj["properties"] == nil {
                obj["properties"] = .object([:])
            }
            if obj["type"]?.stringValue == "ARRAY", obj["items"] == nil {
                obj["items"] = .object([:])
            }

            if filterRequired, let required = obj.removeValue(forKey: "required")?.arrayValue,
               let properties = obj["properties"]?.objectValue {
                let filtered = required.filter { item in
                    item.stringValue.flatMap { properties[$0] } != nil
                }
                if !filtered.isEmpty {
                    obj["required"] = .array(filtered)
                }
            }

            obj.removeValue(forKey: "$ref")
            for k in unsupportedKeys {
                obj.removeValue(forKey: k)
            }
            return .object(obj)
        default:
            return value
        }
    }

    private static func resolveRefs(
        _ obj: inout [String: JSONValue], defs: [String: JSONValue], visited: inout Set<String>, remaining: inout Int
    ) {
        while let ref = obj.removeValue(forKey: "$ref")?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) {
            let name = ref.components(separatedBy: "/").last ?? ref
            guard remaining > 0, visited.count < maxDepth, !name.isEmpty, case .object(var resolved)? = defs[name],
                  visited.insert(name).inserted else { return }
            remaining -= 1
            resolved.merge(obj) { _, local in local }
            obj = resolved
        }
    }

    private static func mergeUnionOrAllOf(
        _ obj: inout [String: JSONValue],
        key: String,
        mergeAll: Bool,
        depth: Int,
        defs: [String: JSONValue],
        visited: Set<String>,
        remaining: inout Int
    ) {
        guard let options = obj.removeValue(forKey: key)?.arrayValue else { return }
        if mergeAll {
            for option in options {
                guard remaining > 0 else { break }
                let cleaned = cleanNode(
                    option, depth: depth + 1, defs: defs, visited: visited, remaining: &remaining, filterRequired: false
                )
                if let fields = cleaned.objectValue { mergeAllOfFields(&obj, fields) }
            }
            return
        }

        var alternatives: [JSONValue] = []
        for option in options {
            guard remaining > 0 else { break }
            if let type = option["type"], isNullType(type) {
                obj["nullable"] = .bool(true)
                continue
            }
            let cleaned = cleanNode(
                option, depth: depth + 1, defs: defs, visited: visited, remaining: &remaining
            )
            if let type = cleaned["type"], isNullType(type) {
                obj["nullable"] = .bool(true)
            } else if cleaned.objectValue != nil {
                alternatives.append(cleaned)
            }
        }

        if alternatives.count > 1, key == "anyOf" {
            obj[key] = .array(alternatives)
        } else if let fields = alternatives.first?.objectValue {
            mergeAllOfFields(&obj, fields)
        }
    }

    private static func mergeAllOfFields(_ schema: inout [String: JSONValue], _ fields: [String: JSONValue]) {
        for (key, value) in fields {
            switch key {
            case "properties":
                guard let properties = value.objectValue else { continue }
                var combined = schema[key]?.objectValue ?? [:]
                combined.merge(properties) { current, added in
                    guard var existing = current.objectValue, let other = added.objectValue else { return current }
                    mergeAllOfFields(&existing, other)
                    return .object(existing)
                }
                schema[key] = .object(combined)
            case "items":
                if var current = schema[key]?.objectValue, let other = value.objectValue {
                    mergeAllOfFields(&current, other)
                    schema[key] = .object(current)
                } else if schema[key] == nil {
                    schema[key] = value
                }
            case "required", "propertyOrdering":
                guard let names = value.arrayValue else { continue }
                var combined = schema[key]?.arrayValue ?? []
                var known = Set(combined.compactMap(\.stringValue))
                for name in names {
                    if let nameString = name.stringValue, known.insert(nameString).inserted { combined.append(name) }
                }
                schema[key] = .array(combined)
            default:
                if schema[key] == nil { schema[key] = value }
            }
        }
    }

    private static func isNullType(_ value: JSONValue) -> Bool {
        value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "null"
    }

    private static func normalizeType(_ raw: JSONValue) -> String? {
        if let str = raw.stringValue {
            return uppercaseType(str)
        }
        if let arr = raw.arrayValue {
            for item in arr {
                if let s = item.stringValue, s.lowercased() != "null", let mapped = uppercaseType(s) {
                    return mapped
                }
            }
            if arr.contains(where: isNullType) { return "NULL" }
        }
        return nil
    }

    private static func uppercaseType(_ raw: String) -> String? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "object", "array", "string", "number", "integer", "boolean", "null":
            return lower.uppercased()
        default:
            return nil
        }
    }
}

// MARK: - API Protocol Converters (OpenAI / Gemini)

enum APIConverters {
    enum ConversionError: LocalizedError {
        case invalidPayload(String)

        var errorDescription: String? {
            switch self {
            case .invalidPayload(let msg): return msg
            }
        }
    }

    // MARK: Gemini Native Request Normalization

    static func prepareNativeGeminiRequest(
        _ rawBody: JSONValue,
        spec: PlaygroundModelSpec,
        cache: ThoughtSignatureCache = .shared
    ) throws -> JSONValue {
        guard case .object(let rawObj) = rawBody else {
            throw ConversionError.invalidPayload("Request body must be a JSON object")
        }
        var root = normalizeGeminiObjectAliases(rawObj, context: .request)
        guard let contents = root["contents"]?.arrayValue, !contents.isEmpty else {
            throw ConversionError.invalidPayload("contents must be a non-empty array")
        }
        try validateGeminiMedia(contents: contents, systemInstruction: root["systemInstruction"])

        var genConfig = root["generationConfig"]?.objectValue ?? [:]
        genConfig.removeValue(forKey: "presencePenalty")
        genConfig.removeValue(forKey: "frequencyPenalty")
        genConfig.removeValue(forKey: "presence_penalty")
        genConfig.removeValue(forKey: "frequency_penalty")
        for key in ["responseSchema", "responseJsonSchema"] {
            if let schema = genConfig[key], !schema.isNull {
                genConfig[key] = GeminiToolSchemaCleaner.clean(schema)
            }
        }
        applyBrowserThinkingDefaults(&genConfig, spec: spec)
        root["generationConfig"] = .object(genConfig)

        if let tools = root["tools"]?.arrayValue {
            root["tools"] = .array(cleanToolsArray(tools))
        }

        root["contents"] = .array(injectThoughtSignatures(
            into: contents,
            upstreamModel: spec.upstreamModel,
            supportedThinkingLevels: spec.supportedThinkingLevels,
            cache: cache
        ))
        return .object(root)
    }

    // MARK: OpenAI -> Gemini

    static func openAIToGeminiRequest(
        _ req: JSONValue,
        spec: PlaygroundModelSpec,
        cache: ThoughtSignatureCache = .shared
    ) throws -> JSONValue {
        guard case .object(let obj) = req else {
            throw ConversionError.invalidPayload("Request body must be a JSON object")
        }
        guard let messages = obj["messages"]?.arrayValue, !messages.isEmpty else {
            throw ConversionError.invalidPayload("messages must be a non-empty array")
        }

        let onlySystem = messages.allSatisfy { msg in
            let role = (msg["role"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return role == "system" || role == "developer"
        }

        var systemInstructions: [String] = []
        var contents: [JSONValue] = []
        var toolCallNameByID: [String: String] = [:]
        var collectingSystem = true

        for msg in messages {
            let role = (msg["role"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if (role == "system" || role == "developer") && collectingSystem && !onlySystem {
                let text = extractOpenAITextContent(msg["content"])
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    systemInstructions.append(text)
                }
                continue
            }
            collectingSystem = false

            if role == "tool" {
                let callID = (msg["tool_call_id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                var fnName = (msg["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if fnName.isEmpty && !callID.isEmpty {
                    fnName = toolCallNameByID[callID] ?? ""
                }
                if fnName.isEmpty { fnName = "tool" }

                let (responseVal, mediaParts) = try normalizeOpenAIToolResult(msg["content"])
                var fr: [String: JSONValue] = [
                    "name": .string(fnName),
                    "response": responseVal
                ]
                if !callID.isEmpty {
                    fr["id"] = .string(callID)
                }
                let frPart = JSONValue.object(["functionResponse": .object(fr)])

                if var last = contents.last?.objectValue,
                   last["role"]?.stringValue == "user",
                   var lastParts = last["parts"]?.arrayValue,
                   lastParts.first?["functionResponse"] != nil {
                    lastParts.append(frPart)
                    lastParts.append(contentsOf: mediaParts)
                    last["parts"] = .array(lastParts)
                    contents[contents.count - 1] = .object(last)
                } else {
                    var newParts = [frPart]
                    newParts.append(contentsOf: mediaParts)
                    contents.append(.object([
                        "role": .string("user"),
                        "parts": .array(newParts)
                    ]))
                }
                continue
            }

            var parts = try openAIContentToGeminiParts(msg["content"])
            if let toolCalls = msg["tool_calls"]?.arrayValue {
                for tc in toolCalls {
                    let fnName = (tc["function"]?["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !fnName.isEmpty else { continue }
                    let tcID = (tc["id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !tcID.isEmpty {
                        toolCallNameByID[tcID] = fnName
                    }
                    let parsedArgs: JSONValue
                    if let argObj = tc["function"]?["arguments"]?.objectValue {
                        parsedArgs = .object(argObj)
                    } else {
                        parsedArgs = parseToolArguments(tc["function"]?["arguments"]?.stringValue ?? "{}")
                    }
                    var fcObj: [String: JSONValue] = [
                        "name": .string(fnName),
                        "args": parsedArgs
                    ]
                    if !tcID.isEmpty {
                        fcObj["id"] = .string(tcID)
                    }
                    var partObj: [String: JSONValue] = ["functionCall": .object(fcObj)]
                    let extraGoogle = tc["extra_content"]?["google"] ?? tc["extraContent"]?["google"]
                    let rawSignature = extraGoogle?["thought_signature"]?.stringValue
                        ?? extraGoogle?["thoughtSignature"]?.stringValue
                        ?? tc["thought_signature"]?.stringValue
                        ?? tc["thoughtSignature"]?.stringValue
                    if let sig = rawSignature?.trimmingCharacters(in: .whitespacesAndNewlines), !sig.isEmpty {
                        partObj["thoughtSignature"] = .string(sig)
                    }
                    parts.append(.object(partObj))
                }
            }

            if parts.isEmpty { continue }
            let geminiRole = (role == "assistant" || role == "model") ? "model" : "user"
            contents.append(.object([
                "role": .string(geminiRole),
                "parts": .array(parts)
            ]))
        }

        guard !contents.isEmpty else {
            throw ConversionError.invalidPayload("No valid conversation messages found")
        }

        var genConfig: [String: JSONValue] = ["candidateCount": .int(1)]
        if let thinkingCfg = openAIThinkingConfig(obj: obj, spec: spec) {
            genConfig["thinkingConfig"] = .object(thinkingCfg)
        }
        if let temp = obj["temperature"], !temp.isNull { genConfig["temperature"] = temp }
        if let topP = obj["top_p"], !topP.isNull { genConfig["topP"] = topP }
        if let topK = obj["top_k"], !topK.isNull { genConfig["topK"] = topK }
        if let maxTokens = obj["max_completion_tokens"], !maxTokens.isNull {
            genConfig["maxOutputTokens"] = maxTokens
        } else if let maxTokens = obj["max_tokens"], !maxTokens.isNull {
            genConfig["maxOutputTokens"] = maxTokens
        }
        if let stop = normalizeStopSequences(obj["stop"]), !stop.isEmpty {
            genConfig["stopSequences"] = .array(stop.map { .string($0) })
        }
        if case .object(let fmt)? = obj["response_format"] {
            let fmtType = (fmt["type"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if fmtType == "json_object" {
                genConfig["responseMimeType"] = .string("application/json")
            } else if fmtType == "json_schema" {
                genConfig["responseMimeType"] = .string("application/json")
                if let schema = fmt["json_schema"]?["schema"], !schema.isNull {
                    genConfig["responseSchema"] = GeminiToolSchemaCleaner.clean(schema)
                }
            }
        }
        applyBrowserThinkingDefaults(&genConfig, spec: spec)

        var root: [String: JSONValue] = [
            "contents": .array(injectThoughtSignatures(
                into: contents,
                upstreamModel: spec.upstreamModel,
                supportedThinkingLevels: spec.supportedThinkingLevels,
                cache: cache
            )),
            "generationConfig": .object(genConfig)
        ]

        if !systemInstructions.isEmpty {
            root["systemInstruction"] = .object([
                "parts": .array([.object(["text": .string(systemInstructions.joined(separator: "\n\n"))])])
            ])
        }

        var geminiTools = openAIToolsToGemini(obj["tools"]?.arrayValue ?? [])
        if obj["web_search_options"]?.objectValue != nil,
           !geminiTools.contains(where: { $0["googleSearch"] != nil }) {
            geminiTools.append(.object(["googleSearch": .object([:])]))
        }
        if !geminiTools.isEmpty {
            root["tools"] = .array(geminiTools)
            if let tc = openAIToolChoiceToGemini(obj["tool_choice"]) {
                root["toolConfig"] = tc
            }
        }

        return .object(root)
    }

    // MARK: - OpenAI Response Conversion

    static func openAINonStreamResponse(
        from mergedGemini: JSONValue,
        requestedModel: String,
        upstreamModel: String,
        cache: ThoughtSignatureCache = .shared
    ) -> JSONValue {
        let now = Int64(Date().timeIntervalSince1970)
        let id = "chatcmpl-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))"

        let candidates = responseCandidates(from: mergedGemini)
        var choices: [JSONValue] = []
        for (idx, cand) in candidates.enumerated() {
            let parts = cand["content"]?["parts"]?.arrayValue ?? []
            let extracted = extractPartsToOpenAI(parts, upstreamModel: upstreamModel, cache: cache)
            let finishReasonRaw = cand["finishReason"]?.stringValue ?? ""
            let finishMessage = cand["finishMessage"]?.stringValue ?? ""
            let finalContent = finishMessageFallback(extracted.content, finishReason: finishReasonRaw, finishMessage: finishMessage)
            var finishReason = mapOpenAIFinishReason(finishReasonRaw).mapped
            if finishReason.isEmpty { finishReason = "stop" }
            if isBlockedPrompt(mergedGemini) {
                finishReason = "content_filter"
            } else if !extracted.toolCalls.isEmpty && finishReasonRaw.uppercased() == "STOP" {
                finishReason = "tool_calls"
            }

            var message: [String: JSONValue] = [
                "role": .string("assistant"),
                "content": .string(finalContent)
            ]
            if !extracted.reasoning.isEmpty {
                message["reasoning_content"] = .string(extracted.reasoning)
            }
            if !extracted.toolCalls.isEmpty {
                message["tool_calls"] = .array(extracted.toolCalls)
            }
            let annotations = openAIAnnotations(from: cand["groundingMetadata"], parts: parts)
            if !annotations.isEmpty {
                message["annotations"] = .array(annotations)
            }

            choices.append(.object([
                "index": .int(Int64(idx)),
                "message": .object(message),
                "finish_reason": .string(finishReason)
            ]))
        }

        if choices.isEmpty {
            choices.append(.object([
                "index": .int(0),
                "message": .object(["role": .string("assistant"), "content": .string("")]),
                "finish_reason": .string("stop")
            ]))
        }

        let usage = extractOpenAIUsage(from: mergedGemini["usageMetadata"]) ?? .object([
            "prompt_tokens": .int(0),
            "completion_tokens": .int(0),
            "total_tokens": .int(0)
        ])

        return .object([
            "id": .string(id),
            "object": .string("chat.completion"),
            "created": .int(now),
            "model": .string(requestedModel),
            "choices": .array(choices),
            "usage": usage
        ])
    }

    private static func openAIAnnotations(from grounding: JSONValue?, parts: [JSONValue]) -> [JSONValue] {
        guard let sources = grounding?["groundingChunks"]?.arrayValue,
              let supports = grounding?["groundingSupports"]?.arrayValue else { return [] }

        var visibleParts: [Int: (text: String, offset: Int)] = [:]
        var offset = 0
        for (index, part) in parts.enumerated() {
            guard part["thought"]?.boolValue != true, let text = part["text"]?.stringValue else { continue }
            visibleParts[index] = (text, offset)
            offset += text.unicodeScalars.count
        }

        var annotations: [JSONValue] = []
        for support in supports {
            guard let segment = support["segment"],
                  let part = visibleParts[segment["partIndex"]?.intValue ?? 0],
                  let end = segment["endIndex"]?.intValue else { continue }
            let start = segment["startIndex"]?.intValue ?? 0
            let bytes = part.text.utf8
            guard start >= 0, start < end, end <= bytes.count else { continue }

            let scalars = part.text.unicodeScalars
            let startByte = bytes.index(bytes.startIndex, offsetBy: start)
            let endByte = bytes.index(bytes.startIndex, offsetBy: end)
            guard let lower = startByte.samePosition(in: scalars),
                  let upper = endByte.samePosition(in: scalars) else { continue }
            if let text = segment["text"]?.stringValue, !text.isEmpty,
               text != String(scalars[lower..<upper]) { continue }

            let startIndex = part.offset + scalars.distance(from: scalars.startIndex, to: lower)
            let endIndex = part.offset + scalars.distance(from: scalars.startIndex, to: upper)
            for index in support["groundingChunkIndices"]?.arrayValue ?? [] {
                guard let slot = index.intValue, sources.indices.contains(slot),
                      let web = sources[slot]["web"], let url = web["uri"]?.stringValue else { continue }
                let annotation: JSONValue = .object([
                    "type": .string("url_citation"),
                    "url_citation": .object([
                        "url": .string(url),
                        "title": .string(web["title"]?.stringValue ?? ""),
                        "start_index": .int(Int64(startIndex)),
                        "end_index": .int(Int64(endIndex))
                    ])
                ])
                if !annotations.contains(annotation) { annotations.append(annotation) }
            }
        }
        return annotations
    }

    final class OpenAIStreamConverter {
        private let id: String
        private let created: Int64
        private let requestedModel: String
        private let upstreamModel: String
        private let includeUsage: Bool
        private let includeGrounding: Bool
        private let cache: ThoughtSignatureCache
        private var sentRole = false
        private var emittedContent = false
        private var didFinish = false
        private var emittedUsage = false
        private var emittedToolCall = false
        private var nextToolCallIndex = 0
        private var toolIndexByID: [String: Int] = [:]
        private var cumulativeUsage = GeminiUsageMetadata()
        private var hasCumulativeUsage = false
        private var groundedParts: [GeminiPartDecoded] = []
        private var grounding = GeminiGroundingMetadata()
        private var pendingFinishReason: String?

        init(
            requestedModel: String,
            upstreamModel: String,
            includeUsage: Bool = true,
            includeGrounding: Bool = false,
            cache: ThoughtSignatureCache = .shared
        ) {
            self.id = "chatcmpl-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))"
            self.created = Int64(Date().timeIntervalSince1970)
            self.requestedModel = requestedModel
            self.upstreamModel = upstreamModel
            self.includeUsage = includeUsage
            self.includeGrounding = includeGrounding
            self.cache = cache
        }

        func convert(_ chunk: GeminiDecodedChunk) -> JSONValue? {
            guard !didFinish else { return nil }
            if includeGrounding {
                MakerSuiteWireDecoder.appendGroundedParts(chunk.parts, to: &groundedParts, coalesceSignedTail: true)
                if let metadata = chunk.groundingMetadata { grounding.merge(metadata) }
            }
            if let u = chunk.usageMetadata {
                hasCumulativeUsage = true
                cumulativeUsage.promptTokenCount = max(cumulativeUsage.promptTokenCount, u.promptTokenCount)
                cumulativeUsage.candidatesTokenCount = max(cumulativeUsage.candidatesTokenCount, u.candidatesTokenCount)
                cumulativeUsage.thoughtsTokenCount = max(cumulativeUsage.thoughtsTokenCount, u.thoughtsTokenCount)
                cumulativeUsage.cachedContentTokenCount = max(cumulativeUsage.cachedContentTokenCount, u.cachedContentTokenCount)
                cumulativeUsage.totalTokenCount = max(cumulativeUsage.totalTokenCount, u.totalTokenCount)
            }

            let geminiJSON = chunk.toGeminiJSONValue()
            let candidates = APIConverters.responseCandidates(from: geminiJSON)
            guard let cand = candidates.first else { return nil }

            var delta: [String: JSONValue] = [:]

            let parts = cand["content"]?["parts"]?.arrayValue ?? []
            let extracted = APIConverters.extractPartsToOpenAI(parts, upstreamModel: upstreamModel, cache: cache)
            if !extracted.content.isEmpty {
                delta["content"] = .string(extracted.content)
                if !extracted.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    emittedContent = true
                }
            }
            if !extracted.reasoning.isEmpty {
                delta["reasoning_content"] = .string(extracted.reasoning)
            }
            if !extracted.toolCalls.isEmpty {
                emittedToolCall = true
                var chunkCalls: [JSONValue] = []
                for tc in extracted.toolCalls {
                    let callID = tc["id"]?.stringValue ?? ""
                    let idx: Int
                    if !callID.isEmpty, let existing = toolIndexByID[callID] {
                        idx = existing
                    } else {
                        idx = nextToolCallIndex
                        nextToolCallIndex += 1
                        if !callID.isEmpty { toolIndexByID[callID] = idx }
                    }
                    var item = tc.objectValue ?? [:]
                    item["index"] = .int(Int64(idx))
                    chunkCalls.append(.object(item))
                }
                delta["tool_calls"] = .array(chunkCalls)
            }

            let rawReason = cand["finishReason"]?.stringValue ?? ""
            let mapped = APIConverters.mapOpenAIFinishReason(rawReason)
            if chunk.promptFeedback?.isBlocked == true {
                pendingFinishReason = "content_filter"
            } else if mapped.terminal, pendingFinishReason != "content_filter" {
                pendingFinishReason = emittedToolCall && mapped.mapped == "stop" && rawReason.uppercased() == "STOP"
                    ? "tool_calls" : mapped.mapped
            }

            if !emittedContent && mapped.terminal {
                let fallback = APIConverters.finishMessageFallback(
                    "", finishReason: rawReason, finishMessage: cand["finishMessage"]?.stringValue ?? ""
                )
                if !fallback.isEmpty {
                    delta["content"] = .string(fallback)
                    emittedContent = true
                }
            }

            guard !delta.isEmpty else { return nil }
            addRoleIfNeeded(to: &delta)
            return choiceChunk(delta: delta, finishReason: .null)
        }

        func finish() -> JSONValue? {
            guard !didFinish else { return nil }
            didFinish = true
            var delta: [String: JSONValue] = [:]
            addRoleIfNeeded(to: &delta)
            if let metadata = grounding.toJSONValue() {
                let parts = groundedParts.map { $0.toJSONValue() }
                let annotations = APIConverters.openAIAnnotations(from: metadata, parts: parts)
                if !annotations.isEmpty { delta["annotations"] = .array(annotations) }
            }
            let finishReason = pendingFinishReason ?? (emittedToolCall ? "tool_calls" : "stop")
            return choiceChunk(delta: delta, finishReason: .string(finishReason))
        }

        private func addRoleIfNeeded(to delta: inout [String: JSONValue]) {
            guard !sentRole else { return }
            sentRole = true
            delta["role"] = .string("assistant")
        }

        private func choiceChunk(delta: [String: JSONValue], finishReason: JSONValue) -> JSONValue {
            var payload: [String: JSONValue] = [
                "id": .string(id),
                "object": .string("chat.completion.chunk"),
                "created": .int(created),
                "model": .string(requestedModel),
                "choices": .array([
                    .object([
                        "index": .int(0),
                        "delta": .object(delta),
                        "finish_reason": finishReason
                    ])
                ])
            ]
            if includeUsage { payload["usage"] = .null }
            return .object(payload)
        }

        func trailingUsageChunkIfNeeded() -> JSONValue? {
            guard didFinish, includeUsage, hasCumulativeUsage, !emittedUsage else { return nil }
            emittedUsage = true
            return makeUsageOnlyChunk()
        }

        private func makeUsageOnlyChunk() -> JSONValue {
            var payload: [String: JSONValue] = [
                "id": .string(id),
                "object": .string("chat.completion.chunk"),
                "created": .int(created),
                "model": .string(requestedModel),
                "choices": .array([])
            ]
            if let usage = APIConverters.extractOpenAIUsage(from: cumulativeUsage.toJSONValue()) {
                payload["usage"] = usage
            }
            return .object(payload)
        }

    }

    // MARK: - Shared Private Helpers

    private static func applyBrowserThinkingDefaults(_ genConfig: inout [String: JSONValue], spec: PlaygroundModelSpec) {
        var thinking = genConfig["thinkingConfig"]?.objectValue ?? genConfig["thinking_config"]?.objectValue ?? [:]
        genConfig.removeValue(forKey: "thinking_config")

        if thinking["includeThoughts"]?.boolValue == nil {
            thinking["includeThoughts"] = .bool(true)
        }
        let rawLevel = thinking["thinkingLevel"]?.stringValue ?? thinking["thinking_level"]?.stringValue
        thinking.removeValue(forKey: "thinking_level")
        let upperLevel = rawLevel?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let explicitBudget = thinking["thinkingBudget"]?.protoIntValue ?? thinking["thinking_budget"]?.protoIntValue
        thinking.removeValue(forKey: "thinking_budget")
        if let explicitBudget {
            thinking["thinkingBudget"] = .int(Int64(explicitBudget))
        }
        let explicitlyDisabled = upperLevel == "NONE" || explicitBudget == 0

        if let suffixLevel = spec.thinkingLevel {
            thinking["thinkingLevel"] = .string(spec.clampThinkingLevel(suffixLevel) ?? suffixLevel)
            thinking.removeValue(forKey: "thinkingBudget")
        } else if explicitlyDisabled {
            if let lowestLevel = spec.effectiveThinkingLevels.first {
                thinking["thinkingLevel"] = .string(lowestLevel)
                thinking.removeValue(forKey: "thinkingBudget")
            } else {
                thinking.removeValue(forKey: "thinkingLevel")
                thinking["includeThoughts"] = .bool(false)
                thinking["thinkingBudget"] = .int(0)
            }
        } else if let upperLevel {
            if let clamped = spec.clampThinkingLevel(upperLevel) {
                thinking["thinkingLevel"] = .string(clamped)
                thinking.removeValue(forKey: "thinkingBudget")
            } else {
                thinking.removeValue(forKey: "thinkingLevel")
            }
        }
        genConfig["thinkingConfig"] = .object(thinking)
    }

    private static func openAIThinkingConfig(obj: [String: JSONValue], spec: PlaygroundModelSpec) -> [String: JSONValue]? {
        let extra = obj["extra_body"]?.objectValue ?? [:]
        let extraGoogleObj = extra["google"]?.objectValue
        let extraGoogleThinking = extraGoogleObj?["thinking_config"]?.objectValue ?? extraGoogleObj?["thinkingConfig"]?.objectValue ?? [:]

        let boolCandidates: [Bool?] = [
            obj["include_thoughts"]?.boolValue,
            obj["includeThoughts"]?.boolValue,
            extra["include_thoughts"]?.boolValue,
            extra["includeThoughts"]?.boolValue,
            extraGoogleThinking["include_thoughts"]?.boolValue,
            extraGoogleThinking["includeThoughts"]?.boolValue
        ]
        var includeThoughts = boolCandidates.compactMap { $0 }.first

        if spec.thinkingLevel != nil {
            return includeThoughts.map { ["includeThoughts": .bool($0)] }
        }

        let rawLevel: String? = [
            obj["thinking_level"]?.stringValue,
            obj["thinkingLevel"]?.stringValue,
            extra["thinking_level"]?.stringValue,
            extra["thinkingLevel"]?.stringValue,
            extraGoogleThinking["thinking_level"]?.stringValue,
            extraGoogleThinking["thinkingLevel"]?.stringValue
        ].compactMap { $0 }.first

        let budgetVal: Int? = [
            obj["thinking_budget"]?.protoIntValue,
            obj["thinkingBudget"]?.protoIntValue,
            extra["thinking_budget"]?.protoIntValue,
            extra["thinkingBudget"]?.protoIntValue,
            extraGoogleThinking["thinking_budget"]?.protoIntValue,
            extraGoogleThinking["thinkingBudget"]?.protoIntValue
        ].compactMap { $0 }.first

        let effortVal: String? = [
            obj["reasoning_effort"]?.stringValue,
            obj["reasoning"]?["effort"]?.stringValue,
            extra["reasoning_effort"]?.stringValue,
            extra["reasoning"]?["effort"]?.stringValue
        ].compactMap { $0 }.first

        var controlKey: String?
        var controlVal: JSONValue?
        let lowestLevel = spec.effectiveThinkingLevels.first

        if let thinking = obj["thinking"]?.objectValue ?? extra["thinking"]?.objectValue {
            let t = (thinking["type"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if t == "disabled" {
                if let lowestLevel {
                    controlKey = "thinkingLevel"
                    controlVal = .string(lowestLevel)
                    if includeThoughts == nil { includeThoughts = true }
                } else {
                    controlKey = "thinkingBudget"
                    controlVal = .int(0)
                    includeThoughts = false
                }
            } else if t == "enabled" {
                if let b = thinking["budget_tokens"]?.protoIntValue ?? thinking["budgetTokens"]?.protoIntValue {
                    if b == 0, let lowestLevel {
                        controlKey = "thinkingLevel"
                        controlVal = .string(lowestLevel)
                        if includeThoughts == nil { includeThoughts = true }
                    } else {
                        controlKey = "thinkingBudget"
                        controlVal = .int(Int64(b))
                        if includeThoughts == nil { includeThoughts = b != 0 }
                    }
                } else if spec.supportsThinkingLevelControl {
                    controlKey = "thinkingLevel"
                    let defaultLevel = spec.supportsThinkingLevel("HIGH") ? "HIGH" : (spec.effectiveThinkingLevels.last ?? "HIGH")
                    controlVal = .string(defaultLevel)
                    if includeThoughts == nil { includeThoughts = true }
                } else {
                    controlKey = "thinkingBudget"
                    controlVal = .int(1024)
                    if includeThoughts == nil { includeThoughts = true }
                }
            } else if t == "adaptive" {
                let eff = effortVal ?? "high"
                let mapped = mapEffortToControl(eff, spec: spec)
                controlKey = mapped.key
                controlVal = mapped.val
                if includeThoughts == nil && mapped.key != nil {
                    includeThoughts = mapped.key == "thinkingLevel" || mapped.val != .int(0)
                }
            }
        } else if let rawLevel {
            let mapped = mapEffortToControl(rawLevel, spec: spec)
            controlKey = mapped.key
            controlVal = mapped.val
            if includeThoughts == nil && mapped.key != nil {
                includeThoughts = mapped.key == "thinkingLevel" || mapped.val != .int(0)
            }
        } else if let budget = budgetVal {
            if budget == 0, let lowestLevel {
                controlKey = "thinkingLevel"
                controlVal = .string(lowestLevel)
                if includeThoughts == nil { includeThoughts = true }
            } else {
                controlKey = "thinkingBudget"
                controlVal = .int(Int64(budget))
                if includeThoughts == nil { includeThoughts = budget != 0 }
            }
        } else if let effort = effortVal {
            let mapped = mapEffortToControl(effort, spec: spec)
            controlKey = mapped.key
            controlVal = mapped.val
            if includeThoughts == nil && mapped.key != nil {
                includeThoughts = mapped.key == "thinkingLevel" || mapped.val != .int(0)
            }
        }

        if controlKey == nil && includeThoughts == nil {
            return nil
        }
        var out: [String: JSONValue] = [:]
        if let controlKey, let controlVal {
            out[controlKey] = controlVal
        }
        if let includeThoughts {
            out["includeThoughts"] = .bool(includeThoughts)
        }
        return out
    }

    private static func mapEffortToControl(_ effort: String, spec: PlaygroundModelSpec) -> (key: String?, val: JSONValue?) {
        let lower = effort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "none" {
            if let lowestLevel = spec.effectiveThinkingLevels.first {
                return ("thinkingLevel", .string(lowestLevel))
            }
            return ("thinkingBudget", .int(0))
        }
        if spec.supportsThinkingLevelControl {
            if let clamped = spec.clampThinkingLevel(lower) {
                return ("thinkingLevel", .string(clamped))
            }
            return (nil, nil)
        }
        switch lower {
        case "minimal": return ("thinkingBudget", .int(1))
        case "low": return ("thinkingBudget", .int(1024))
        case "medium": return ("thinkingBudget", .int(16000))
        case "high", "xhigh", "max": return ("thinkingBudget", .int(32000))
        default: return (nil, nil)
        }
    }

    private static func extractOpenAITextContent(_ content: JSONValue?) -> String {
        guard let content else { return "" }
        if let s = content.stringValue { return s }
        if let arr = content.arrayValue {
            return arr.compactMap { item in
                (item["type"]?.stringValue == "text") ? item["text"]?.stringValue : nil
            }.joined(separator: "\n")
        }
        if let s = content["text"]?.stringValue { return s }
        return ""
    }

    private static let unsupportedFileURIMessage = "不支持通过 file_data 传入外部链接或文件 URI，请改用 inline_data（Base64）传入"

    private static func isSupportedFileURI(_ raw: String?) -> Bool {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), (scheme == "https" || scheme == "http"),
              components.user == nil, components.password == nil,
              let host = components.host?.lowercased() else {
            return false
        }
        switch host {
        case "youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be":
            return !components.path.isEmpty && components.path != "/"
        default:
            return false
        }
    }

    private static func validateGeminiParts(_ parts: [JSONValue]) throws {
        for part in parts {
            if let fileField = part["fileData"], !fileField.isNull {
                guard let fileObj = fileField.objectValue,
                      isSupportedFileURI(fileObj["fileUri"]?.stringValue) else {
                    throw ConversionError.invalidPayload(unsupportedFileURIMessage)
                }
            }
            if let nested = part["functionResponse"]?["parts"]?.arrayValue, !nested.isEmpty {
                try validateGeminiParts(nested)
            }
        }
    }

    private static func validateGeminiMedia(contents: [JSONValue], systemInstruction: JSONValue?) throws {
        for content in contents {
            if let parts = content["parts"]?.arrayValue {
                try validateGeminiParts(parts)
            }
        }
        if let sysParts = systemInstruction?["parts"]?.arrayValue {
            try validateGeminiParts(sysParts)
        }
    }

    private static func openAIContentToGeminiParts(_ content: JSONValue?) throws -> [JSONValue] {
        guard let content else { return [] }
        if let s = content.stringValue {
            return s.isEmpty ? [] : [.object(["text": .string(s)])]
        }
        if let arr = content.arrayValue {
            var parts: [JSONValue] = []
            for item in arr {
                let type = item["type"]?.stringValue ?? ""
                if (type == "text" || type == "input_text"), let t = item["text"]?.stringValue, !t.isEmpty {
                    parts.append(.object(["text": .string(t)]))
                } else if type == "image_url" || type == "input_image" {
                    guard let url = item["image_url"]?["url"]?.stringValue ?? item["image_url"]?.stringValue,
                          let parsed = parseDataURI(url) else {
                        throw ConversionError.invalidPayload("请使用 Base64 data URL 传入图片")
                    }
                    parts.append(.object([
                        "inlineData": .object([
                            "mimeType": .string(parsed.mimeType),
                            "data": .string(parsed.base64)
                        ])
                    ]))
                } else if type == "input_audio", case .object(let audio)? = item["input_audio"] {
                    let rawData = (audio["data"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !rawData.isEmpty {
                        if let parsed = parseDataURI(rawData) {
                            parts.append(.object([
                                "inlineData": .object(["mimeType": .string(parsed.mimeType), "data": .string(parsed.base64)])
                            ]))
                        } else {
                            let fmt = (audio["format"]?.stringValue ?? "wav").lowercased()
                            let mime = audio["mime_type"]?.stringValue ?? audio["mimeType"]?.stringValue ?? "audio/\(fmt)"
                            parts.append(.object([
                                "inlineData": .object(["mimeType": .string(mime), "data": .string(rawData)])
                            ]))
                        }
                    }
                }
            }
            return parts
        }
        if let s = content["text"]?.stringValue, !s.isEmpty {
            return [.object(["text": .string(s)])]
        }
        return []
    }

    private static func parseDataURI(_ uri: String) -> (mimeType: String, base64: String)? {
        guard uri.hasPrefix("data:"), let comma = uri.firstIndex(of: ",") else { return nil }
        let meta = String(uri[uri.index(uri.startIndex, offsetBy: 5)..<comma])
        guard meta.hasSuffix(";base64") else { return nil }
        let mime = String(meta.dropLast(";base64".count))
        let body = String(uri[uri.index(after: comma)...])
        guard !body.isEmpty else { return nil }
        return (mime.isEmpty ? "application/octet-stream" : mime, body)
    }

    private static func openAIToolsToGemini(_ tools: [JSONValue]) -> [JSONValue] {
        var declarations: [JSONValue] = []
        var extraTools: [JSONValue] = []
        for tool in tools {
            let type = (tool["type"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if type == "google_search" || tool["googleSearch"] != nil {
                extraTools.append(.object(["googleSearch": .object([:])]))
                continue
            }
            guard type == "function", let fn = tool["function"]?.objectValue else { continue }
            guard let name = fn["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { continue }
            var decl: [String: JSONValue] = ["name": .string(name)]
            if let desc = fn["description"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
                decl["description"] = .string(desc)
            }
            if let params = fn["parameters"] {
                decl["parameters"] = GeminiToolSchemaCleaner.clean(params)
            }
            declarations.append(.object(decl))
        }
        var out = extraTools
        if !declarations.isEmpty {
            out.append(.object(["functionDeclarations": .array(declarations)]))
        }
        return out
    }

    private static func openAIToolChoiceToGemini(_ choice: JSONValue?) -> JSONValue? {
        guard let choice, !choice.isNull else { return nil }
        var mode = "VALIDATED"
        var allowed: [JSONValue] = []
        if let str = choice.stringValue {
            switch str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "none": mode = "NONE"
            case "required": mode = "ANY"
            case "auto": mode = "AUTO"
            default: break
            }
        } else if case .object(let obj) = choice,
                  (obj["type"]?.stringValue ?? "").lowercased() == "function",
                  let name = obj["function"]?["name"]?.stringValue, !name.isEmpty {
            mode = "ANY"
            allowed = [.string(name)]
        }
        var cfg: [String: JSONValue] = ["mode": .string(mode)]
        if !allowed.isEmpty { cfg["allowedFunctionNames"] = .array(allowed) }
        return .object(["functionCallingConfig": .object(cfg)])
    }

    private static func cleanToolsArray(_ tools: [JSONValue]) -> [JSONValue] {
        tools.map { tool in
            guard case .object(var obj) = tool else { return tool }
            if let decls = obj["functionDeclarations"]?.arrayValue {
                let cleaned = decls.map { decl -> JSONValue in
                    guard case .object(var d) = decl else { return decl }
                    if let p = d["parameters"] { d["parameters"] = GeminiToolSchemaCleaner.clean(p) }
                    if let p = d["parametersJsonSchema"] { d["parametersJsonSchema"] = GeminiToolSchemaCleaner.clean(p) }
                    return .object(d)
                }
                obj["functionDeclarations"] = .array(cleaned)
            }
            return .object(obj)
        }
    }

    private static func injectThoughtSignatures(
        into contents: [JSONValue],
        upstreamModel: String,
        supportedThinkingLevels: [String]?,
        cache: ThoughtSignatureCache
    ) -> [JSONValue] {
        let requiresSig = ThoughtSignatureCache.requiresFunctionCallSignature(
            upstreamModel: upstreamModel,
            supportedThinkingLevels: supportedThinkingLevels
        )
        var currentTurnStart = -1
        for (idx, c) in contents.enumerated().reversed() {
            if c["role"]?.stringValue?.lowercased() == "user" {
                let parts = c["parts"]?.arrayValue ?? []
                if !parts.isEmpty, !parts.contains(where: { $0["functionResponse"]?.objectValue != nil }) {
                    currentTurnStart = idx
                    break
                }
            }
        }
        var updated: [JSONValue] = []
        for (ci, content) in contents.enumerated() {
            guard case .object(var cObj) = content, let parts = cObj["parts"]?.arrayValue else {
                updated.append(content)
                continue
            }
            var firstFC = true
            var newParts: [JSONValue] = []
            for p in parts {
                guard case .object(var pObj) = p, let fc = pObj["functionCall"] else {
                    newParts.append(p)
                    continue
                }
                let needFallback = requiresSig && ci > currentTurnStart && firstFC
                firstFC = false
                if let existing = pObj["thoughtSignature"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
                    newParts.append(p)
                    continue
                }
                let callID = (fc["id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !callID.isEmpty, let cached = cache.get(upstreamModel: upstreamModel, toolCallID: callID) {
                    pObj["thoughtSignature"] = .string(cached)
                } else if needFallback {
                    pObj["thoughtSignature"] = .string(ThoughtSignatureCache.functionCallFallbackSignature)
                }
                newParts.append(.object(pObj))
            }
            cObj["parts"] = .array(newParts)
            updated.append(.object(cObj))
        }
        return updated
    }

    private static func extractPartsToOpenAI(
        _ parts: [JSONValue],
        upstreamModel: String,
        cache: ThoughtSignatureCache
    ) -> (content: String, reasoning: String, toolCalls: [JSONValue]) {
        var content = ""
        var reasoning = ""
        var toolCalls: [JSONValue] = []
        for part in parts {
            if let fc = part["functionCall"]?.objectValue,
               let name = fc["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty {
                let id = (fc["id"]?.stringValue?.isEmpty == false) ? fc["id"]!.stringValue! : generateToolCallID()
                let args = JSONValue.object(fc["args"]?.objectValue ?? [:]).encodedString()
                var toolCallObj: [String: JSONValue] = [
                    "id": .string(id),
                    "type": .string("function"),
                    "function": .object([
                        "name": .string(name),
                        "arguments": .string(args)
                    ])
                ]
                if let sig = part["thoughtSignature"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !sig.isEmpty {
                    cache.set(upstreamModel: upstreamModel, toolCallID: id, signature: sig)
                    toolCallObj["extra_content"] = .object([
                        "google": .object([
                            "thought_signature": .string(sig)
                        ])
                    ])
                }
                toolCalls.append(.object(toolCallObj))
                continue
            }
            if let text = part["text"]?.stringValue, !text.isEmpty {
                if part["thought"]?.boolValue == true {
                    reasoning += text
                } else {
                    content += text
                }
            }
        }
        return (content, reasoning, toolCalls)
    }

    private static func isBlockedPrompt(_ gemini: JSONValue) -> Bool {
        guard let reason = gemini["promptFeedback"]?["blockReason"]?.stringValue else { return false }
        return !reason.isEmpty && reason.uppercased() != "BLOCK_REASON_UNSPECIFIED"
    }

    private static func responseCandidates(from gemini: JSONValue) -> [JSONValue] {
        if let cands = gemini["candidates"]?.arrayValue, !cands.isEmpty {
            return cands
        }
        if isBlockedPrompt(gemini), let pf = gemini["promptFeedback"],
           let reason = pf["blockReason"]?.stringValue {
            var text = "blockReason: \(reason)"
            if let msg = pf["blockReasonMessage"]?.stringValue, !msg.isEmpty {
                text += "\nblockReasonMessage: \(msg)"
            }
            return [.object([
                "content": .object(["role": .string("model"), "parts": .array([.object(["text": .string(text)])])]),
                "finishReason": .string("SAFETY")
            ])]
        }
        return []
    }

    private static func extractOpenAIUsage(from raw: JSONValue?) -> JSONValue? {
        guard case .object(let u)? = raw else { return nil }
        let prompt = u["promptTokenCount"]?.int64Value ?? 0
        let candidates = u["candidatesTokenCount"]?.int64Value ?? 0
        let thoughts = u["thoughtsTokenCount"]?.int64Value ?? 0
        let cached = u["cachedContentTokenCount"]?.int64Value ?? 0
        let completionTotal = candidates + thoughts
        let total = u["totalTokenCount"]?.int64Value ?? (prompt + completionTotal)

        var usage: [String: JSONValue] = [
            "prompt_tokens": .int(prompt),
            "completion_tokens": .int(completionTotal),
            "total_tokens": .int(total),
            "completion_tokens_details": .object([
                "reasoning_tokens": .int(thoughts)
            ])
        ]
        if cached > 0 {
            usage["prompt_tokens_details"] = .object([
                "cached_tokens": .int(cached)
            ])
        }
        return .object(usage)
    }

    private static func normalizeOpenAIToolResult(_ content: JSONValue?) throws -> (JSONValue, [JSONValue]) {
        guard let content, !content.isNull else {
            return (.object(["result": .string("")]), [])
        }
        if let arr = content.arrayValue {
            var texts: [String] = []
            var images: [JSONValue] = []
            for item in arr {
                let t = item["type"]?.stringValue ?? ""
                if (t == "text" || t == "input_text"), let txt = item["text"]?.stringValue {
                    texts.append(txt)
                } else if t == "image_url" || t == "input_image" {
                    guard let url = item["image_url"]?["url"]?.stringValue ?? item["image_url"]?.stringValue,
                          let parsed = parseDataURI(url) else {
                        throw ConversionError.invalidPayload("请使用 Base64 data URL 传入图片")
                    }
                    images.append(.object([
                        "inlineData": .object(["mimeType": .string(parsed.mimeType), "data": .string(parsed.base64)])
                    ]))
                }
            }
            let joined = texts.joined(separator: "\n")
            return (normalizeToolResponseOutput(.string(joined)), images)
        }
        return (normalizeToolResponseOutput(content), [])
    }

    private enum GeminiObjectContext {
        case request, generation, thinking, content, part, media, tool, declaration, toolConfig, functionCalling, functionResponse

        var aliases: [String: String] {
            switch self {
            case .request:
                return [
                    "system_instruction": "systemInstruction", "safety_settings": "safetySettings",
                    "generation_config": "generationConfig", "tool_config": "toolConfig"
                ]
            case .generation:
                return [
                    "stop_sequences": "stopSequences", "max_output_tokens": "maxOutputTokens",
                    "top_p": "topP", "top_k": "topK", "candidate_count": "candidateCount",
                    "response_mime_type": "responseMimeType", "response_schema": "responseSchema",
                    "response_json_schema": "responseJsonSchema", "response_modalities": "responseModalities",
                    "media_resolution": "mediaResolution", "thinking_config": "thinkingConfig"
                ]
            case .thinking:
                return ["include_thoughts": "includeThoughts", "thinking_level": "thinkingLevel", "thinking_budget": "thinkingBudget"]
            case .part:
                return [
                    "inline_data": "inlineData", "file_data": "fileData", "function_call": "functionCall",
                    "function_response": "functionResponse", "executable_code": "executableCode",
                    "code_execution_result": "codeExecutionResult", "thought_signature": "thoughtSignature"
                ]
            case .media:
                return ["mime_type": "mimeType", "file_uri": "fileUri"]
            case .tool:
                return [
                    "function_declarations": "functionDeclarations", "google_search": "googleSearch",
                    "code_execution": "codeExecution", "google_maps": "googleMaps", "url_context": "urlContext"
                ]
            case .declaration:
                return ["parameters_json_schema": "parametersJsonSchema"]
            case .toolConfig:
                return ["function_calling_config": "functionCallingConfig"]
            case .functionCalling:
                return ["allowed_function_names": "allowedFunctionNames"]
            case .content, .functionResponse:
                return [:]
            }
        }

        func childContext(for key: String) -> Self? {
            switch (self, key) {
            case (.request, "generationConfig"): return .generation
            case (.request, "contents"), (.request, "systemInstruction"): return .content
            case (.request, "tools"): return .tool
            case (.request, "toolConfig"): return .toolConfig
            case (.generation, "thinkingConfig"): return .thinking
            case (.content, "parts"), (.functionResponse, "parts"): return .part
            case (.part, "inlineData"), (.part, "fileData"): return .media
            case (.part, "functionResponse"): return .functionResponse
            case (.tool, "functionDeclarations"): return .declaration
            case (.toolConfig, "functionCallingConfig"): return .functionCalling
            default: return nil
            }
        }
    }

    private static func normalizeGeminiObjectAliases(
        _ obj: [String: JSONValue], context: GeminiObjectContext
    ) -> [String: JSONValue] {
        let aliases = context.aliases
        var normalized: [String: JSONValue] = [:]
        for (key, value) in obj {
            let canonical = aliases[key] ?? key
            if canonical != key, let preferred = obj[canonical], !preferred.isNull { continue }
            if canonical == key, value.isNull, aliases.contains(where: { $0.value == key && obj[$0.key]?.isNull == false }) {
                continue
            }
            guard let child = context.childContext(for: canonical) else {
                normalized[canonical] = value
                continue
            }
            if let fields = value.objectValue {
                normalized[canonical] = .object(normalizeGeminiObjectAliases(fields, context: child))
            } else if let items = value.arrayValue {
                normalized[canonical] = .array(items.map { item in
                    guard let fields = item.objectValue else { return item }
                    return .object(normalizeGeminiObjectAliases(fields, context: child))
                })
            } else {
                normalized[canonical] = value
            }
        }
        return normalized
    }

    private static func mapOpenAIFinishReason(_ reason: String) -> (mapped: String, terminal: Bool) {
        switch reason.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "", "FINISH_REASON_UNSPECIFIED":
            return ("", false)
        case "STOP":
            return ("stop", true)
        case "MAX_TOKENS":
            return ("length", true)
        case let reason where MakerSuiteWireDecoder.isSafetyFinishReason(reason):
            return ("content_filter", true)
        default:
            return ("stop", true)
        }
    }

    private static func finishMessageFallback(_ content: String, finishReason: String, finishMessage: String) -> String {
        if !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return content
        }
        let msg = finishMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !msg.isEmpty else { return "" }
        let r = finishReason.trimmingCharacters(in: .whitespacesAndNewlines)
        return r.isEmpty ? "finishMessage: \(msg)" : "finishReason: \(r)\nfinishMessage: \(msg)"
    }

    private static func normalizeStopSequences(_ val: JSONValue?) -> [String]? {
        guard let val else { return nil }
        if let s = val.stringValue {
            return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : [s]
        }
        if let arr = val.arrayValue {
            let list = arr.compactMap { $0.stringValue }.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return list.isEmpty ? nil : list
        }
        return nil
    }

    private static func parseToolArguments(_ raw: String) -> JSONValue {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .object([:]) }
        if let parsed = try? JSONValue.parse(trimmed) { return parsed }
        return .object(["input": .string(raw)])
    }

    private static func normalizeToolResponseOutput(_ content: JSONValue?) -> JSONValue {
        guard let content, !content.isNull else {
            return .object(["result": .string("")])
        }
        if let str = content.stringValue {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return .object(["result": .string("")]) }
            if let parsed = try? JSONValue.parse(trimmed) {
                return caseIsObject(parsed) ? parsed : .object(["result": parsed])
            }
            return .object(["result": .string(str)])
        }
        return caseIsObject(content) ? content : .object(["result": content])
    }

    private static func caseIsObject(_ v: JSONValue) -> Bool {
        if case .object = v { return true }
        return false
    }

    private static func generateToolCallID() -> String {
        "call_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24).lowercased()
    }
}
