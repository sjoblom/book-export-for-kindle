import Foundation

/// Holds off sleep while a book is being worked on. A Mac that dozes off
/// mid-capture drops the reader's connection and the book stops there.
///
/// Closing the lid, or choosing Sleep, still puts the Mac to sleep — nothing
/// an app does prevents that.
enum KeepAwake {
  enum Level {
    /// The Mac stays up; the display may turn off.
    case system
    /// The display stays on too. The reader is a web page, and WebKit's
    /// rendering is paced by the display: with it asleep, pages may never
    /// finish drawing.
    case systemAndDisplay
  }

  /// Run `body` with sleep held off until it returns or throws.
  static func during<T>(
    _ level: Level, reason: String, isolation _: isolated (any Actor)? = #isolation,
    _ body: () async throws -> T
  ) async rethrows -> T {
    var options: ProcessInfo.ActivityOptions = [.userInitiated, .idleSystemSleepDisabled]
    if level == .systemAndDisplay { options.insert(.idleDisplaySleepDisabled) }
    let activity = ProcessInfo.processInfo.beginActivity(options: options, reason: reason)
    defer { ProcessInfo.processInfo.endActivity(activity) }
    return try await body()
  }
}
