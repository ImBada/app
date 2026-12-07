import Foundation

struct WebVideoReportedResult: Equatable, Sendable {
    let filePath: String
    let title: String
    let formatID: String?
    let width: Int?
    let height: Int?
    let framesPerSecond: Double?
    let videoCodec: String?
    let audioCodec: String?
}

struct WebVideoMediaInfo: Equatable, Sendable {
    let width: Int
    let height: Int
    let videoCodec: String
    let audioCodec: String?
}

enum WebVideoFFmpegOutputParser {
    private static let codecPattern = try! NSRegularExpression(
        pattern: #": (?:Video|Audio):\s*([^\s,(]+)"#
    )
    private static let dimensionsPattern = try! NSRegularExpression(
        pattern: #"\b([1-9][0-9]{0,4})x([1-9][0-9]{0,4})\b"#
    )

    static func mediaInfo(from stderr: String) -> WebVideoMediaInfo? {
        let lines = stderr.split(whereSeparator: \.isNewline).map(String.init)
        guard let videoLine = lines.first(where: { $0.contains(": Video: ") }),
              let videoCodec = codec(in: videoLine),
              let dimensions = dimensions(in: videoLine) else { return nil }
        let audioLine = lines.first(where: { $0.contains(": Audio: ") })
        let audioCodec: String?
        if let audioLine {
            guard let parsedCodec = codec(in: audioLine) else { return nil }
            audioCodec = parsedCodec
        } else {
            audioCodec = nil
        }
        return WebVideoMediaInfo(
            width: dimensions.width,
            height: dimensions.height,
            videoCodec: videoCodec,
            audioCodec: audioCodec
        )
    }

    private static func codec(in line: String) -> String? {
        guard let match = firstMatch(codecPattern, in: line),
              let range = Range(match.range(at: 1), in: line) else { return nil }
        return String(line[range])
    }

    private static func dimensions(in line: String) -> (width: Int, height: Int)? {
        guard let match = firstMatch(dimensionsPattern, in: line),
              let widthRange = Range(match.range(at: 1), in: line),
              let heightRange = Range(match.range(at: 2), in: line),
              let width = Int(line[widthRange]),
              let height = Int(line[heightRange]) else { return nil }
        return (width, height)
    }

    private static func firstMatch(
        _ expression: NSRegularExpression,
        in string: String
    ) -> NSTextCheckingResult? {
        expression.firstMatch(
            in: string,
            range: NSRange(string.startIndex..<string.endIndex, in: string)
        )
    }
}

enum WebVideoOutputEvent: Equatable, Sendable {
    case progress(WebVideoProgress)
    case processing
    case result(WebVideoReportedResult)
}

enum WebVideoOutputParser {
    static let maximumLineBytes = 64 * 1_024

    static func parse(line: String) -> WebVideoOutputEvent? {
        guard line.utf8.count <= maximumLineBytes else { return nil }
        if line.hasPrefix(WebVideoCommandBuilder.processingPrefix) {
            return .processing
        }
        if line.hasPrefix(WebVideoCommandBuilder.progressPrefix) {
            let json = String(line.dropFirst(WebVideoCommandBuilder.progressPrefix.count))
            guard let object = jsonObject(json) else { return nil }
            let downloaded = int64(object["downloaded_bytes"])
            let total = int64(object["total_bytes"])
                ?? int64(object["total_bytes_estimate"])
            let fraction: Double?
            if let downloaded, let total, total > 0 {
                fraction = min(max(Double(downloaded) / Double(total), 0), 1)
            } else {
                fraction = nil
            }
            return .progress(WebVideoProgress(
                fractionCompleted: fraction,
                downloadedBytes: downloaded,
                totalBytes: total,
                bytesPerSecond: double(object["speed"]),
                etaSeconds: int(object["eta"])
            ))
        }
        if line.hasPrefix(WebVideoCommandBuilder.resultPrefix) {
            let json = String(line.dropFirst(WebVideoCommandBuilder.resultPrefix.count))
            guard let object = jsonObject(json),
                  let filePath = object["filepath"] as? String,
                  let title = object["title"] as? String,
                  !filePath.isEmpty,
                  !title.isEmpty else { return nil }
            return .result(WebVideoReportedResult(
                filePath: filePath,
                title: title,
                formatID: object["format_id"] as? String,
                width: int(object["width"]),
                height: int(object["height"]),
                framesPerSecond: double(object["fps"]),
                videoCodec: object["vcodec"] as? String,
                audioCodec: object["acodec"] as? String
            ))
        }
        return nil
    }

    private static func jsonObject(_ string: String) -> [String: Any]? {
        guard let data = string.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any] else { return nil }
        return dictionary
    }

    private static func int64(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber else { return nil }
        return number.int64Value
    }

    private static func int(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber else { return nil }
        return number.intValue
    }

    private static func double(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber else { return nil }
        let result = number.doubleValue
        return result.isFinite ? result : nil
    }
}
