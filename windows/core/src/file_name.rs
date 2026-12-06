//! Port of Sources/SwitchCore/FileName.swift: syntax recognition only, a name and a
//! well-known extension (report.pdf, index.html). Extensions that are also top-level
//! domains (main.py, notes.md) are addresses already.

use crate::language::Language;
use crate::layout::KeyboardLayout;

pub const EXTENSIONS: &[&str] = &[
    "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "rtf", "csv", "odt", "ods", "epub", "fb2", "djvu",
    "json", "xml", "yaml", "yml", "html", "htm", "css", "toml", "ini", "cfg", "conf", "log", "sql", "lock",
    "js", "ts", "jsx", "tsx", "rb", "go", "kt", "cs", "php", "java", "swift", "cpp", "hpp", "bat", "lua", "vue",
    "zip", "rar", "tar", "gz", "iso", "exe", "msi", "dmg", "pkg", "apk", "ipa", "dll", "deb", "rpm", "jar",
    "png", "jpg", "jpeg", "gif", "svg", "webp", "bmp", "ico", "psd", "tiff", "heic",
    "mp3", "mp4", "avi", "mkv", "wav", "flac", "ogg", "webm", "m4a",
    "ttf", "otf", "woff", "torrent", "srt", "bak", "tmp", "db",
];

pub fn recognizes(text: &str) -> bool {
    if !(4..=128).contains(&text.len()) || !text.bytes().all(|b| b > 32 && b < 127) {
        return false;
    }
    let labels: Vec<&str> = text.split('.').collect();
    let Some(last) = labels.last() else { return false };
    if labels.len() < 2 || !EXTENSIONS.contains(&last.to_ascii_lowercase().as_str()) || text.len() - last.len() - 1 < 2 {
        return false;
    }
    labels.iter().all(|label| {
        !label.is_empty() && label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    })
}

pub fn converted(text: &str, source: &KeyboardLayout, target: &KeyboardLayout) -> Option<String> {
    if !source.languages.iter().any(|l| matches!(l, Language::Russian | Language::Ukrainian))
        || !target.languages.iter().any(|l| matches!(l, Language::English | Language::German))
        || !text.chars().any(|c| ('\u{400}'..='\u{4ff}').contains(&c))
    {
        return None;
    }
    // The period is either its key in the Latin layout (ю) or typed as itself.
    for preserve in [false, true] {
        if let Some(output) = source.convert_with(text, target, preserve) {
            if recognizes(&output) {
                return Some(output);
            }
        }
    }
    None
}
