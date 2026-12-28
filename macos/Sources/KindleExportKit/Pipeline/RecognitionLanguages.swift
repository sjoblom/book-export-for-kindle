import Foundation
import Vision

/// Turns the language Amazon gives a book ("ja", "pt-BR", "en_US") into what
/// Vision wants to be told. Without it Vision reads for its default
/// languages, and a script outside them — Japanese, say — comes back blank
/// rather than wrong, page after page.
enum RecognitionLanguages {
  /// What this Mac can read, in Vision's own BCP-47 spelling.
  static let supported: [String] = {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    return (try? request.supportedRecognitionLanguages()) ?? []
  }()

  enum Choice: Equatable {
    /// Leave Vision's defaults alone: the language is unknown, is English, or
    /// is one Vision doesn't list but whose alphabet it reads anyway.
    case visionDefault
    case languages([String])
    /// Vision has no support for the book's script.
    case unsupported(name: String)
  }

  static func choose(for bookLanguage: String?, supported: [String] = supported) -> Choice {
    let tag = (bookLanguage ?? "").trimmingCharacters(in: .whitespaces)
      .replacingOccurrences(of: "_", with: "-")
    guard !tag.isEmpty else { return .visionDefault }

    let language = Locale.Language(identifier: tag)
    guard let code = language.languageCode?.identifier(.alpha2) ?? language.languageCode?.identifier,
      code != "en", code != "und"
    else { return .visionDefault }

    func isSameLanguage(_ candidate: String) -> Bool {
      let other = Locale.Language(identifier: candidate).languageCode
      return (other?.identifier(.alpha2) ?? other?.identifier) == code
    }
    let sameLanguage = supported.filter(isSameLanguage)
    if !sameLanguage.isEmpty {
      // The closest spelling leads, since Vision prefers earlier entries. The
      // script decides before the region: zh-TW has to read as zh-Hant.
      let script = language.maximalIdentifier.split(separator: "-").dropFirst().first.map(String.init)
      func score(_ candidate: String) -> Int {
        if candidate.caseInsensitiveCompare(tag) == .orderedSame { return 0 }
        let other = Locale.Language(identifier: candidate).maximalIdentifier
        return other.split(separator: "-").dropFirst().first.map(String.init) == script ? 1 : 2
      }
      let ordered = sameLanguage.enumerated()
        .sorted { (score($0.element), $0.offset) < (score($1.element), $1.offset) }
        .map(\.element)
      // English last: names, titles and quotations in Latin letters.
      return .languages(ordered + supported.filter { $0 == "en-US" })
    }

    if language.script?.identifier ?? Self.likelyScript(language) == "Latn" { return .visionDefault }
    let name = Locale(identifier: "en").localizedString(forLanguageCode: code) ?? tag
    return .unsupported(name: name)
  }

  private static func likelyScript(_ language: Locale.Language) -> String? {
    language.maximalIdentifier.split(separator: "-").dropFirst().first.map(String.init)
  }
}
