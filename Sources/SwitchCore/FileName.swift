import Foundation

/// Syntax recognition only: a name and a well-known extension (report.pdf, index.html).
/// Extensions that are also top-level domains (main.py, notes.md) are addresses already.
enum FileName {
    static let extensions: Set<String> = [
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "rtf", "csv", "odt", "ods", "epub", "fb2", "djvu",
        "json", "xml", "yaml", "yml", "html", "htm", "css", "toml", "ini", "cfg", "conf", "log", "sql", "lock",
        "js", "ts", "jsx", "tsx", "rb", "go", "kt", "cs", "php", "java", "swift", "cpp", "hpp", "bat", "lua", "vue",
        "zip", "rar", "tar", "gz", "iso", "exe", "msi", "dmg", "pkg", "apk", "ipa", "dll", "deb", "rpm", "jar",
        "png", "jpg", "jpeg", "gif", "svg", "webp", "bmp", "ico", "psd", "tiff", "heic",
        "mp3", "mp4", "avi", "mkv", "wav", "flac", "ogg", "webm", "m4a",
        "ttf", "otf", "woff", "torrent", "srt", "bak", "tmp", "db"
    ]

    static func recognizes(_ text: String) -> Bool {
        guard (4...128).contains(text.utf8.count), text.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { return false }
        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, let last = labels.last, extensions.contains(last.lowercased()),
              text.utf8.count - last.utf8.count - 1 >= 2 else { return false }
        return labels.allSatisfy { label in
            !label.isEmpty && label.utf8.allSatisfy {
                (97...122).contains($0) || (65...90).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
            }
        }
    }

    static func converted(_ text: String, source: KeyboardLayout, target: KeyboardLayout) -> String? {
        guard source.languages.contains(where: { $0 == .russian || $0 == .ukrainian }),
              target.languages.contains(where: { $0 == .english || $0 == .german }),
              text.unicodeScalars.contains(where: { (0x400...0x4ff).contains($0.value) }) else { return nil }
        // The period is either its key in the Latin layout (ю) or typed as itself.
        for preserve in [false, true] {
            if let output = source.convert(text, to: target, preservingPunctuation: preserve), recognizes(output) {
                return output
            }
        }
        return nil
    }
}
