import UIKit
import Flutter
import WidgetKit

@main
@objc class AppDelegate: FlutterAppDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)

    if let registrar = registrar(forPlugin: "SureWidgetBridge") {
      let channel = FlutterMethodChannel(
        name: "am.sure.mobile/widget",
        binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler { call, result in
        WidgetBridge.handle(call, result: result)
      }
    }

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}

/// Writes the files the home screen widget reads from the shared App Group.
/// Keep the group lookup and generation handling in sync with SureWidgetStore
/// in the widget target.
enum WidgetBridge {
  private static let baseGroup = "group.am.sure.mobile"
  private static let configFile = "sure-widget-config.json"
  private static let snapshotFile = "sure-widget-snapshot.json"
  private static let generationFile = "sure-widget-generation.json"
  private static let paydaysFile = "paydays.json"

  static func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "isAvailable":
      // The widget extension needs iOS 17.
      if #available(iOS 17.0, *) {
        result(containerURL() != nil)
      } else {
        result(false)
      }

    case "update":
      guard let args = call.arguments as? [String: Any], let dir = containerURL() else {
        result(false)
        return
      }
      var generation = currentGeneration(in: dir)
      let snapshotURL = dir.appendingPathComponent(snapshotFile)
      var ok = true
      if var config = args["config"] as? [String: Any] {
        // Balances saved under another key, server or proxy headers belong to
        // that connection (a header can select another tenant), so drop them.
        // A new generation also makes a widget fetch still running with the
        // old connection discard its result.
        if let old = readObject(at: dir.appendingPathComponent(configFile)),
           (old["generation"] as? Int ?? 0) == generation,
           !sameConnection(old, config) {
          // Without the new generation an old fetch could save its result
          // under the new connection, so change nothing and report failure.
          guard write(["generation": generation + 1], to: dir.appendingPathComponent(generationFile)) else {
            result(false)
            return
          }
          generation += 1
          try? FileManager.default.removeItem(at: snapshotURL)
        }
        config["generation"] = generation
        ok = write(config, to: dir.appendingPathComponent(configFile)) && ok
      }
      if var snapshot = args["snapshot"] as? [String: Any] {
        // Cached data only fills an empty widget; it never replaces newer data.
        let replaceExisting = args["replaceExisting"] as? Bool ?? true
        if replaceExisting || !hasSnapshot(in: dir, generation: generation) {
          snapshot["generation"] = generation
          ok = write(snapshot, to: snapshotURL) && ok
        } else if let netWorth = snapshot["netWorth"] as? String,
                  let loadedAt = snapshot["netWorthUpdatedAt"] as? String,
                  var existing = readObject(at: snapshotURL),
                  let existingAt = (existing["netWorthUpdatedAt"] ?? existing["updatedAt"]) as? String,
                  loadedAt > existingAt {
          // Keep the saved accounts but take the net worth if it is newer than
          // the saved one. Both times are ISO 8601 UTC with whole seconds, so
          // they compare as strings.
          existing["netWorth"] = netWorth
          existing["netWorthUpdatedAt"] = loadedAt
          ok = write(existing, to: snapshotURL) && ok
        }
      }
      WidgetCenter.shared.reloadAllTimelines()
      result(ok)

    case "getPaydays":
      // Payday schedules per account (JSON object), as saved by setPaydays.
      // Only a missing file means "none yet": a read failure is reported, so
      // the app doesn't save over schedules it couldn't load.
      guard let dir = containerURL() else {
        result(FlutterError(code: "unavailable", message: "App Group container unavailable", details: nil))
        return
      }
      let url = dir.appendingPathComponent(paydaysFile)
      guard FileManager.default.fileExists(atPath: url.path) else {
        result("{}")
        return
      }
      guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
        result(FlutterError(code: "read_failed", message: "paydays.json could not be read", details: nil))
        return
      }
      result(text)

    case "setPaydays":
      // Not account data, so logout leaves it; the widget only uses it for
      // accounts it can see.
      guard let json = call.arguments as? String,
            let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
            let dir = containerURL() else {
        result(false)
        return
      }
      let ok = write(object, to: dir.appendingPathComponent(paydaysFile))
      WidgetCenter.shared.reloadAllTimelines()
      result(ok)

    case "clear":
      guard let dir = containerURL() else {
        result(true)  // No shared storage, so nothing to clear.
        return
      }
      // Invalidate first, so a widget fetch already in progress can't save
      // the old account's data after the files are deleted. If that fails,
      // report it: the files are still deleted, but the caller retries.
      let next: [String: Any] = ["generation": currentGeneration(in: dir) + 1]
      let invalidated = write(next, to: dir.appendingPathComponent(generationFile))
      for name in [configFile, snapshotFile] {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
      }
      WidgetCenter.shared.reloadAllTimelines()
      result(invalidated)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Same server, key and proxy headers (privacy settings don't matter).
  private static func sameConnection(_ a: [String: Any], _ b: [String: Any]) -> Bool {
    a["apiKey"] as? String == b["apiKey"] as? String
      && a["baseUrl"] as? String == b["baseUrl"] as? String
      && (a["headers"] as? [String: String] ?? [:]) == (b["headers"] as? [String: String] ?? [:])
  }

  private static func readObject(at url: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  private static func currentGeneration(in dir: URL) -> Int {
    readObject(at: dir.appendingPathComponent(generationFile))?["generation"] as? Int ?? 0
  }

  private static func hasSnapshot(in dir: URL, generation: Int) -> Bool {
    guard let snapshot = readObject(at: dir.appendingPathComponent(snapshotFile)) else { return false }
    return (snapshot["generation"] as? Int ?? 0) == generation
  }

  @discardableResult
  private static func write(_ object: Any, to url: URL) -> Bool {
    guard JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object) else { return false }
    do {
      try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      return true
    } catch {
      return false
    }
  }

  /// Re-signing tools such as AltStore and SideStore rename the App Group and
  /// record the new name under `ALTAppGroups`.
  static func containerURL() -> URL? {
    let info = Bundle.main.infoDictionary ?? [:]
    var groups = (info["ALTAppGroups"] as? [String]) ?? []
    if let configured = info["SureAppGroup"] as? String { groups.append(configured) }
    groups.append(baseGroup)

    for group in groups {
      if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) {
        return url
      }
    }
    return nil
  }
}
