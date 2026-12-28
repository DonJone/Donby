import Foundation

public enum CastSubtitleConverter {
    private struct SubtitleCue {
        let startMs: Int64
        let endMs: Int64
        let text: String
        let order: Int
    }

    public static func convertToWebVTT(text: String, fileExtension: String?) -> String {
        let normalized = normalizeLineEndings(stripBOM(text))
        let trimmedLeading = normalized.drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" })
        if isWebVTT(trimmedLeading) {
            return String(trimmedLeading)
        }

        let cues: [SubtitleCue]
        if isASS(normalized, fileExtension: fileExtension) {
            cues = parseASS(normalized)
        } else {
            cues = parseSRT(normalized)
        }
        return formatWebVTT(cues)
    }

    public static func convertToSRT(text: String, fileExtension: String?) -> String {
        let normalized = normalizeLineEndings(stripBOM(text))
        let trimmedLeading = normalized.drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" })

        if isWebVTT(trimmedLeading) {
            let cues = parseWebVTT(String(trimmedLeading))
            return formatSRT(cues)
        }

        if isASS(normalized, fileExtension: fileExtension) {
            let cues = parseASS(normalized)
            return formatSRT(cues)
        }

        if normalized.contains("-->") {
            let cues = parseSRT(normalized)
            if !cues.isEmpty {
                return formatSRT(cues)
            }
            return normalized.replacingOccurrences(of: "\n", with: "\r\n")
        }

        return ""
    }

    public static func convertToASS(text: String, fileExtension: String?) -> String {
        let normalized = normalizeLineEndings(stripBOM(text))
        let trimmedLeading = normalized.drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" })

        if isASS(normalized, fileExtension: fileExtension) {
            return normalized
        }

        let cues: [SubtitleCue]
        if isWebVTT(trimmedLeading) {
            cues = parseWebVTT(String(trimmedLeading))
        } else {
            cues = parseSRT(normalized)
        }
        return formatASS(cues)
    }

    public static func makeAsset(
        data: Data,
        fileExtension: String?,
        title: String,
        language: String
    ) -> CastSubtitleAsset? {
        guard let decoded = SubtitleTextDecoder.decode(data: data, fileExtension: fileExtension) else {
            return nil
        }

        let vtt = convertToWebVTT(text: decoded.text, fileExtension: fileExtension)
        guard !parseWebVTT(vtt).isEmpty else {
            return nil
        }

        let srt = convertToSRT(text: decoded.text, fileExtension: fileExtension)
        let ass = convertToASS(text: decoded.text, fileExtension: fileExtension)
        let vttData = Data(vtt.utf8)
        let srtData: Data? = srt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil
            : Data(srt.utf8)
        let assData: Data? = ass.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil
            : Data(ass.utf8)

        return CastSubtitleAsset(
            title: title,
            language: language,
            webVTTData: vttData,
            srtData: srtData,
            assData: assData
        )
    }

    // MARK: - Format Detection

    private static func stripBOM(_ text: String) -> String {
        if text.hasPrefix("\u{FEFF}") {
            return String(text.dropFirst())
        }
        return text
    }

    private static func normalizeLineEndings(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func isWebVTT(_ trimmedLeading: Substring) -> Bool {
        guard trimmedLeading.hasPrefix("WEBVTT") else { return false }
        let afterHeader = trimmedLeading.dropFirst(6)
        guard let next = afterHeader.first else { return true }
        return next == "\n" || next == " " || next == "\t"
    }

    private static func isASS(_ normalized: String, fileExtension: String?) -> Bool {
        if let ext = fileExtension?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            let cleanExt = ext.hasPrefix(".") ? String(ext.dropFirst()) : ext
            if cleanExt == "ass" || cleanExt == "ssa" {
                return true
            }
        }
        let lower = normalized.lowercased()
        return lower.contains("[events]") && lower.contains("dialogue:")
    }

    // MARK: - ASS / SSA Parser

    private static func parseASS(_ normalized: String) -> [SubtitleCue] {
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        let hasEventsSection = normalized.lowercased().contains("[events]")

        var inEvents = !hasEventsSection
        var startIdx = 1
        var endIdx = 2
        var textIdx = 9
        var cues: [SubtitleCue] = []
        var order = 0

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix(";") {
                continue
            }

            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                inEvents = trimmed.lowercased() == "[events]"
                continue
            }

            guard inEvents else { continue }

            let lower = trimmed.lowercased()
            if lower.hasPrefix("format:") {
                let body = trimmed.dropFirst(7)
                let fields = body
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if let s = fields.firstIndex(of: "start") { startIdx = s }
                if let e = fields.firstIndex(of: "end") { endIdx = e }
                if let t = fields.firstIndex(of: "text") { textIdx = t }
                continue
            }

            guard lower.hasPrefix("dialogue:") else { continue }
            let payload = trimmed.dropFirst(9).drop(while: { $0 == " " || $0 == "\t" })
            let parts = splitASSFields(String(payload), maxFields: textIdx + 1)
            guard parts.count > max(startIdx, max(endIdx, textIdx)) else { continue }

            guard let startMs = parseASSTimestamp(parts[startIdx]),
                  let endMs = parseASSTimestamp(parts[endIdx]),
                  endMs > startMs else {
                continue
            }

            let cleaned = cleanASSText(parts[textIdx])
            guard !cleaned.isEmpty else { continue }

            cues.append(SubtitleCue(startMs: startMs, endMs: endMs, text: cleaned, order: order))
            order += 1
        }

        cues.sort { lhs, rhs in
            if lhs.startMs != rhs.startMs { return lhs.startMs < rhs.startMs }
            if lhs.endMs != rhs.endMs { return lhs.endMs < rhs.endMs }
            return lhs.order < rhs.order
        }
        return cues
    }

    private static func splitASSFields(_ line: String, maxFields: Int) -> [String] {
        guard maxFields > 1 else { return [line] }
        var result: [String] = []
        result.reserveCapacity(maxFields)
        var currentStart = line.startIndex
        var idx = line.startIndex

        while idx < line.endIndex && result.count < maxFields - 1 {
            if line[idx] == "," {
                result.append(String(line[currentStart..<idx]))
                idx = line.index(after: idx)
                currentStart = idx
            } else {
                idx = line.index(after: idx)
            }
        }
        result.append(String(line[currentStart..<line.endIndex]))
        return result
    }

    private static func parseASSTimestamp(_ raw: String) -> Int64? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let hours = Int64(parts[0]),
              let minutes = Int64(parts[1]) else {
            return nil
        }

        let secParts = parts[2].split(omittingEmptySubsequences: false, whereSeparator: { $0 == "." || $0 == "," })
        guard let first = secParts.first, !first.isEmpty, let seconds = Int64(first) else { return nil }
        let millis: Int64
        if secParts.count >= 2 {
            millis = parseFractionToMillis(String(secParts[1]))
        } else {
            millis = 0
        }
        return checkedMillis(hours, minutes, seconds, millis)
    }

    private static func cleanASSText(_ raw: String) -> String {
        var output = ""
        output.reserveCapacity(raw.count)

        var inDrawingMode = false
        var idx = raw.startIndex
        while idx < raw.endIndex {
            let ch = raw[idx]
            if ch == "{" {
                if let closeIdx = raw[idx...].firstIndex(of: "}") {
                    let tagContent = raw[raw.index(after: idx)..<closeIdx]
                    if let drawingState = detectASSDrawingToggle(tagContent) {
                        inDrawingMode = drawingState
                    }
                    idx = raw.index(after: closeIdx)
                    continue
                } else {
                    break
                }
            }
            if !inDrawingMode {
                output.append(ch)
            }
            idx = raw.index(after: idx)
        }

        let withBreaks = output
            .replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\h", with: " ")

        let cleanedLines = withBreaks
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        return cleanedLines.joined(separator: "\n")
    }

    private static func detectASSDrawingToggle(_ tagContent: Substring) -> Bool? {
        var result: Bool?
        var idx = tagContent.startIndex
        while idx < tagContent.endIndex {
            if tagContent[idx] == "\\" {
                let next = tagContent.index(after: idx)
                if next < tagContent.endIndex && tagContent[next] == "p" {
                    let afterP = tagContent.index(after: next)
                    if afterP < tagContent.endIndex {
                        let digit = tagContent[afterP]
                        if digit == "0" {
                            result = false
                        } else if digit >= "1" && digit <= "9" {
                            result = true
                        }
                    }
                }
            }
            idx = tagContent.index(after: idx)
        }
        return result
    }

    // MARK: - SRT & WebVTT Parsers

    private static func parseSRT(_ normalized: String) -> [SubtitleCue] {
        parseTimedLines(normalized, stripCurlyTags: true, skipVTTHeaders: false)
    }

    private static func parseWebVTT(_ normalized: String) -> [SubtitleCue] {
        parseTimedLines(normalized, stripCurlyTags: false, skipVTTHeaders: true)
    }

    private static func parseTimedLines(
        _ normalized: String,
        stripCurlyTags: Bool,
        skipVTTHeaders: Bool
    ) -> [SubtitleCue] {
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var cues: [SubtitleCue] = []
        var i = 0
        var order = 0

        if skipVTTHeaders {
            while i < lines.count {
                let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
                if trimmed.contains("-->") {
                    break
                }
                if trimmed.isEmpty {
                    i += 1
                    break
                }
                i += 1
            }
        }

        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                i += 1
                continue
            }

            if skipVTTHeaders && (line.hasPrefix("NOTE") || line.hasPrefix("STYLE") || line.hasPrefix("REGION")) {
                while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                    i += 1
                }
                continue
            }

            if !line.contains("-->") {
                i += 1
                continue
            }

            guard let (startMs, endMs) = parseArrowTimestampLine(line), endMs > startMs else {
                i += 1
                continue
            }
            i += 1

            var textLines: [String] = []
            while i < lines.count {
                let raw = lines[i]
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    i += 1
                    break
                }
                if i + 1 < lines.count
                    && isPureASCIIInteger(trimmed)
                    && lines[i + 1].contains("-->") {
                    break
                }
                if trimmed.contains("-->") {
                    break
                }
                let cleaned = stripCurlyTags ? stripCurlyBraces(trimmed) : trimmed
                if !cleaned.isEmpty {
                    textLines.append(cleaned)
                }
                i += 1
            }

            let joined = textLines.joined(separator: "\n")
            guard !joined.isEmpty else { continue }
            cues.append(SubtitleCue(startMs: startMs, endMs: endMs, text: joined, order: order))
            order += 1
        }

        return cues
    }

    private static func parseArrowTimestampLine(_ line: String) -> (Int64, Int64)? {
        guard let arrowRange = line.range(of: "-->") else { return nil }
        let startToken = line[..<arrowRange.lowerBound]
            .trimmingCharacters(in: .whitespaces)
        let rightRemainder = line[arrowRange.upperBound...]
            .trimmingCharacters(in: .whitespaces)
        let endToken = rightRemainder
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .first
            .map(String.init) ?? ""

        guard let startMs = parseFlexibleTimestamp(startToken),
              let endMs = parseFlexibleTimestamp(endToken) else {
            return nil
        }
        return (startMs, endMs)
    }

    private static func parseFlexibleTimestamp(_ token: String) -> Int64? {
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        let hours: Int64
        let minutes: Int64
        let secSub: Substring

        if parts.count == 3 {
            guard let h = Int64(parts[0]), let m = Int64(parts[1]) else { return nil }
            hours = h
            minutes = m
            secSub = parts[2]
        } else if parts.count == 2 {
            guard let m = Int64(parts[0]) else { return nil }
            hours = 0
            minutes = m
            secSub = parts[1]
        } else {
            return nil
        }

        let secParts = secSub.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "," || $0 == "." })
        guard let first = secParts.first, !first.isEmpty, let seconds = Int64(first) else { return nil }
        let millis: Int64 = secParts.count >= 2 ? parseFractionToMillis(String(secParts[1])) : 0
        return checkedMillis(hours, minutes, seconds, millis)
    }

    private static func checkedMillis(_ h: Int64, _ m: Int64, _ s: Int64, _ ms: Int64) -> Int64? {
        guard h >= 0, m >= 0, s >= 0, (0...999).contains(ms) else { return nil }
        func step(_ x: Int64, _ base: Int64, _ y: Int64) -> Int64? {
            let (p, mulOverflow) = x.multipliedReportingOverflow(by: base)
            guard !mulOverflow else { return nil }
            let (v, addOverflow) = p.addingReportingOverflow(y)
            return addOverflow ? nil : v
        }
        guard let minutes = step(h, 60, m),
              let seconds = step(minutes, 60, s) else { return nil }
        return step(seconds, 1000, ms)
    }

    private static func parseFractionToMillis(_ fraction: String) -> Int64 {
        let digits = fraction.prefix(3).filter { $0.isNumber }
        guard let val = Int64(digits) else { return 0 }
        switch digits.count {
        case 1:
            return val * 100
        case 2:
            return val * 10
        default:
            return val
        }
    }

    private static func stripCurlyBraces(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var idx = text.startIndex
        while idx < text.endIndex {
            if text[idx] == "{" {
                if let closeIdx = text[idx...].firstIndex(of: "}") {
                    idx = text.index(after: closeIdx)
                    continue
                } else {
                    break
                }
            }
            result.append(text[idx])
            idx = text.index(after: idx)
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    private static func isPureASCIIInteger(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    // MARK: - Formatting

    private static func formatWebVTT(_ cues: [SubtitleCue]) -> String {
        var output = "WEBVTT\n\n"
        for cue in cues {
            output += formatTimestamp(cue.startMs, decimalSeparator: ".")
            output += " --> "
            output += formatTimestamp(cue.endMs, decimalSeparator: ".")
            output += "\n"
            output += cue.text
            output += "\n\n"
        }
        return output
    }

    private static func formatSRT(_ cues: [SubtitleCue]) -> String {
        guard !cues.isEmpty else { return "" }
        var output = ""
        for (index, cue) in cues.enumerated() {
            output += "\(index + 1)\n"
            output += formatTimestamp(cue.startMs, decimalSeparator: ",")
            output += " --> "
            output += formatTimestamp(cue.endMs, decimalSeparator: ",")
            output += "\n"
            output += cue.text
            output += "\n\n"
        }
        return output
    }

    private static func formatASS(_ cues: [SubtitleCue]) -> String {
        guard !cues.isEmpty else { return "" }
        var output = """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 1920
        PlayResY: 1080
        WrapStyle: 0
        ScaledBorderAndShadow: yes

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,PingFang SC,64,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,3.2,1.5,2,60,60,48,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text

        """
        for cue in cues {
            let escaped = cue.text
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .replacingOccurrences(of: "\n", with: "\\N")
            output += "Dialogue: 0,\(formatASSTimestamp(cue.startMs)),\(formatASSTimestamp(cue.endMs)),Default,,0,0,0,,\(escaped)\n"
        }
        return output
    }

    private static func formatASSTimestamp(_ totalMs: Int64) -> String {
        let clamped = max(0, totalMs)
        let hours = clamped / 3_600_000
        let minutes = (clamped % 3_600_000) / 60_000
        let seconds = (clamped % 60_000) / 1000
        let centis = (clamped % 1000) / 10
        return String(format: "%lld:%02lld:%02lld.%02lld", hours, minutes, seconds, centis)
    }

    private static func formatTimestamp(_ totalMs: Int64, decimalSeparator: String) -> String {
        let clamped = max(0, totalMs)
        let hours = clamped / 3_600_000
        let minutes = (clamped % 3_600_000) / 60_000
        let seconds = (clamped % 60_000) / 1000
        let millis = clamped % 1000
        return String(
            format: "%02lld:%02lld:%02lld%@%03lld",
            hours,
            minutes,
            seconds,
            decimalSeparator,
            millis
        )
    }
}
