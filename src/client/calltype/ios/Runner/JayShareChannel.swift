import Flutter
import UIKit

// Foreground-only bridge. The app scans at startup/resume, so sharing works
// even when iOS does not launch Runner from the share extension.
enum JayShareChannel {
  static func install(_ messenger: FlutterBinaryMessenger) -> FlutterMethodChannel {
    let channel = FlutterMethodChannel(name: "jay/share", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      guard UIApplication.shared.applicationState == .active else {
        result(FlutterError(code: "share_background", message: nil, details: nil)); return
      }
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          let fm = FileManager.default
          guard let group = fm.containerURL(forSecurityApplicationGroupIdentifier: "group.cz.zcloud.jay") else {
            throw ShareError.unavailable
          }
          let root = group.appendingPathComponent("shares", isDirectory: true)
          if call.method == "clear" {
            guard let id = call.arguments as? String, UUID(uuidString: id)?.uuidString.lowercased() == id else { throw ShareError.invalid }
            let url = root.appendingPathComponent(id)
            if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
            DispatchQueue.main.async { result(nil) }; return
          }
          guard call.method == "pending" else {
            DispatchQueue.main.async { result(FlutterMethodNotImplemented) }; return
          }
          if !fm.fileExists(atPath: root.path) { DispatchQueue.main.async { result([]) }; return }
          var rows: [[String: Any]] = []
          for dir in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) {
            let attrs = try dir.resourceValues(forKeys: [.contentModificationDateKey])
            if Date().timeIntervalSince(attrs.contentModificationDate ?? .distantPast) > 86400 { try? fm.removeItem(at: dir); continue }
            let manifest = dir.appendingPathComponent("manifest.json")
            guard fm.fileExists(atPath: manifest.path) else { continue }
            let data = try Data(contentsOf: manifest)
            guard data.count <= 131072, var row = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = row["id"] as? String, id == dir.lastPathComponent,
              UUID(uuidString: id)?.uuidString.lowercased() == id,
              let items = row["items"] as? [[String: Any]], items.count <= 20 else { throw ShareError.invalid }
            row["items"] = try items.map { item -> [String: Any] in
              guard let name = item["file"] as? String, !name.isEmpty,
                !name.contains("/"), !name.contains("\\"), name != ".", name != ".." else { throw ShareError.invalid }
              let file = dir.appendingPathComponent(name)
              guard file.resolvingSymlinksInPath().deletingLastPathComponent() == dir.resolvingSymlinksInPath() else { throw ShareError.invalid }
              let info = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
              guard info.isRegularFile == true, let size = info.fileSize, size == (item["size"] as? NSNumber)?.intValue else { throw ShareError.invalid }
              var value = item; value["path"] = file.path
              return value
            }
            rows.append(row)
          }
          rows.sort { ($0["createdAt"] as? Int64 ?? 0) < ($1["createdAt"] as? Int64 ?? 0) }
          let ready = rows
          DispatchQueue.main.async { result(ready) }
        } catch { DispatchQueue.main.async { result(FlutterError(code: "share_failed", message: nil, details: nil)) } }
      }
    }
    return channel
  }
  private enum ShareError: Error { case invalid, unavailable }
}
