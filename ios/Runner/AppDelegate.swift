import BackgroundTasks
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    excludeDownloadsFromBackup()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  /// Keeps the downloaded videos (DownloadService's `videos` folder) out of
  /// iCloud and computer backups: they can be fetched again and would fill
  /// the user's storage. Marking the folder covers everything in it, copies
  /// from older versions included.
  private func excludeDownloadsFromBackup() {
    let files = FileManager.default
    guard let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    else { return }
    var videos = support.appendingPathComponent("videos", isDirectory: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    do {
      try files.createDirectory(at: videos, withIntermediateDirectories: true)
      try videos.setResourceValues(values)
    } catch {
      NSLog("[BACKUP] could not exclude downloads: %@", "\(error)")
    }
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    ContinuedDownloadTask.shared.attach(
      messenger: engineBridge.applicationRegistrar.messenger())
  }
}

/// `vsl/continued_task`: an iOS 26+ continued-processing task
/// (BGContinuedProcessingTask) that keeps the app running in the background
/// while a user-started batch download runs, with its progress in a system
/// Live Activity. Driven from lib/services/batch_progress.dart.
///
/// Methods: `start` {title, subtitle, total} -> Int (the submission's id, 0
/// when it did not start), `update` {id, completed, total, subtitle},
/// `finish` {id, success}. Calls Dart's `expired` {id} when the system ended
/// the task or the user tapped Stop (indistinguishable). `update` and
/// `finish` for any id but the current submission's are ignored, so a late
/// call for an ended submission can never touch a newer one.
///
/// Every submission gets its own identifier `<bundle id>.downloads.<n>`
/// (Info.plist permits `$(PRODUCT_BUNDLE_IDENTIFIER).downloads.*`) and its
/// own launch handler, registered right before the submit: an identifier is
/// registered exactly once (a second registration kills the app), and a
/// late launch can always be matched to its own submission.
///
/// Everything runs on the main thread: the channel handler is called there,
/// the launch handlers are registered on the main queue and the expiration
/// handler hops to it.
final class ContinuedDownloadTask: NSObject {
  static let shared = ContinuedDownloadTask()

  private var channel: FlutterMethodChannel?

  /// Submission counter for unique identifiers (seeded from the clock so ids
  /// also differ from those of an earlier process).
  private var sequence = Int(Date().timeIntervalSince1970)

  /// The active submission (nil when none), and its task once the launch
  /// handler ran. Typed BGTask: a stored property cannot be limited to
  /// iOS 26.
  private var current: Int?
  private var task: BGTask?

  /// Outcomes of submissions that finished before their launch handler ran.
  private var earlyOutcomes: [Int: Bool] = [:]

  /// Last reported state, buffered until the launch handler runs.
  private var title = ""
  private var subtitle = ""
  private var shownSubtitle: String?
  private var completed: Int64 = 0
  private var total: Int64 = 0

  private override init() {
    super.init()
  }

  func attach(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "vsl/continued_task", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(nil)
        return
      }
      self.handle(call, result: result)
    }
    self.channel = channel
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "start":
      let submission = start(
        title: args["title"] as? String ?? "",
        subtitle: args["subtitle"] as? String ?? "",
        total: int64(args["total"]))
      result(NSNumber(value: submission))
    case "update":
      update(
        id: int64(args["id"]),
        completed: int64(args["completed"]),
        total: int64(args["total"]),
        subtitle: args["subtitle"] as? String)
      result(nil)
    case "finish":
      finish(
        id: int64(args["id"]),
        success: (args["success"] as? NSNumber)?.boolValue ?? false)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func int64(_ value: Any?) -> Int64 {
    return (value as? NSNumber)?.int64Value ?? 0
  }

  /// Whether [id] (from Dart) names the current submission.
  private func isCurrent(_ id: Int64) -> Bool {
    guard let submission = current else { return false }
    return Int64(submission) == id
  }

  /// The submission's id (> 0), or 0 when unavailable (SDK or OS older than
  /// iOS 26) or when the system refused the request; the app then behaves
  /// as before.
  private func start(title: String, subtitle: String, total: Int64) -> Int {
    #if compiler(>=6.2)
      if #available(iOS 26.0, *) {
        return submit(title: title, subtitle: subtitle, total: total)
      }
    #endif
    return 0
  }

  private func update(id: Int64, completed: Int64, total: Int64, subtitle: String?) {
    guard isCurrent(id) else { return }
    self.completed = completed
    self.total = total
    if let subtitle = subtitle {
      self.subtitle = subtitle
    }
    #if compiler(>=6.2)
      if #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask {
        apply(to: task)
      }
    #endif
  }

  private func finish(id: Int64, success: Bool) {
    guard let submission = current, isCurrent(id) else { return }
    end(submission, success: success)
  }

  /// Completes the current [submission]: now, or from its launch handler
  /// when that has not run yet.
  private func end(_ submission: Int, success: Bool) {
    current = nil
    guard let task = task else {
      // Not launched yet: its launch handler completes it on arrival.
      earlyOutcomes[submission] = success
      return
    }
    self.task = nil
    task.expirationHandler = nil
    task.setTaskCompleted(success: success)
  }

  #if compiler(>=6.2)
    @available(iOS 26.0, *)
    private func submit(title: String, subtitle: String, total: Int64) -> Int {
      if let previous = current {
        // Dart starts one task per batch, so a submission still open here
        // belongs to a batch that already ended (its finish is still on the
        // way, or it came from an earlier Dart isolate). End it: its late
        // finish carries its own id and no longer matches.
        end(previous, success: false)
      }
      guard let bundleId = Bundle.main.bundleIdentifier else { return 0 }
      sequence += 1
      let submission = sequence
      let identifier = "\(bundleId).downloads.\(submission)"
      let registered = BGTaskScheduler.shared.register(
        forTaskWithIdentifier: identifier, using: .main
      ) { [weak self] bgTask in
        self?.launched(bgTask, submission: submission)
      }
      guard registered else {
        NSLog("[CONTINUED] %@ is not a permitted identifier", identifier)
        return 0
      }
      // State first: the launch handler may run as soon as submit returns.
      current = submission
      task = nil
      self.title = title
      self.subtitle = subtitle
      shownSubtitle = nil
      completed = 0
      self.total = total
      let request = BGContinuedProcessingTaskRequest(
        identifier: identifier, title: title, subtitle: subtitle)
      // Fail instead of queueing: a task that starts late would track a
      // batch that is already half done (or over).
      request.strategy = .fail
      do {
        try BGTaskScheduler.shared.submit(request)
      } catch {
        NSLog("[CONTINUED] submit failed: %@", "\(error)")
        current = nil
        return 0
      }
      return submission
    }

    @available(iOS 26.0, *)
    private func launched(_ bgTask: BGTask, submission: Int) {
      guard submission == current,
        let task = bgTask as? BGContinuedProcessingTask
      else {
        // Finished before it launched (or not ours): end it right away.
        bgTask.setTaskCompleted(
          success: earlyOutcomes.removeValue(forKey: submission) ?? false)
        return
      }
      self.task = task
      task.expirationHandler = { [weak self, weak task] in
        DispatchQueue.main.async {
          guard let self = self, let task = task else { return }
          self.expired(task)
        }
      }
      apply(to: task)
    }

    @available(iOS 26.0, *)
    private func apply(to task: BGContinuedProcessingTask) {
      let units = max(total, 1)
      task.progress.totalUnitCount = units
      task.progress.completedUnitCount = min(max(completed, 0), units)
      if shownSubtitle != subtitle {
        shownSubtitle = subtitle
        task.updateTitle(title, subtitle: subtitle)
      }
    }

    /// The system ended the task, or the user tapped Stop: complete it and
    /// tell Dart, which only stops reporting (the downloads go on).
    @available(iOS 26.0, *)
    private func expired(_ expiredTask: BGContinuedProcessingTask) {
      guard let task = task, task === expiredTask, let submission = current
      else { return }
      self.task = nil
      current = nil
      task.setTaskCompleted(success: false)
      channel?.invokeMethod(
        "expired", arguments: ["id": NSNumber(value: submission)])
    }
  #endif
}
