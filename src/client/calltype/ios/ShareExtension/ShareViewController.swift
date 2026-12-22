import UIKit
import UniformTypeIdentifiers

// The extension stages only. It never sees the chat DB, keys or recipients,
// and uses no private API to open Runner from an extension.
final class ShareViewController: UIViewController {
  private let cap: Int64 = 512 * 1024 * 1024
  private var total: Int64 = 0
  private var files: [[String: Any]] = []
  private var texts: [String] = []
  private let label = UILabel()
  private let done = UIButton(type: .system)
  private var started = false

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    label.text = "Saving for Jay..."
    label.numberOfLines = 0
    label.textAlignment = .center
    done.setTitle("Done", for: .normal)
    done.addTarget(self, action: #selector(finish), for: .touchUpInside)
    done.isEnabled = false
    let stack = UIStackView(arrangedSubviews: [label, done])
    stack.axis = .vertical
    stack.spacing = 20
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
      stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
      stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24)])
    guard !started else { return }
    started = true
    let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
    let providers = items.flatMap { $0.attachments ?? [] }
    DispatchQueue.global(qos: .userInitiated).async {
      self.stage(providers)
    }
  }

  @objc private func finish() { extensionContext?.completeRequest(returningItems: nil) }
  private func show(_ text: String) {
    DispatchQueue.main.async { self.label.text = text; self.done.isEnabled = true }
  }

  private func stage(_ providers: [NSItemProvider]) {
    let fm = FileManager.default
    guard let container = fm.containerURL(forSecurityApplicationGroupIdentifier: "group.cz.zcloud.jay") else {
      show("Sharing is unavailable. Open Jay and try again."); return
    }
    let root = container.appendingPathComponent("shares", isDirectory: true)
    let id = UUID().uuidString.lowercased()
    let dir = root.appendingPathComponent(id, isDirectory: true)
    do {
      try fm.createDirectory(at: root, withIntermediateDirectories: true)
      for old in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) {
        let values = try old.resourceValues(forKeys: [.contentModificationDateKey])
        if Date().timeIntervalSince(values.contentModificationDate ?? .distantPast) > 86400 {
          try? fm.removeItem(at: old)
        }
      }
      guard !providers.isEmpty, providers.count <= 20,
        try fm.contentsOfDirectory(atPath: root.path).count < 20 else { throw StageError.invalid }
      try fm.createDirectory(at: dir, withIntermediateDirectories: false,
        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
      var protected = dir
      var values = URLResourceValues(); values.isExcludedFromBackup = true
      try protected.setResourceValues(values)
      // Account for files already waiting for review, not just this batch.
      if let existing = fm.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
        for case let url as URL in existing {
          let attrs = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
          if attrs.isRegularFile == true { total += Int64(attrs.fileSize ?? 0) }
        }
      }
      load(providers, index: 0, dir: dir) { error in
        if error != nil { try? fm.removeItem(at: dir); self.show("Could not save this share. Open Jay and try again."); return }
        do {
          let text = self.texts.joined(separator: "\n")
          guard text.utf8.count <= 65536, !text.isEmpty || !self.files.isEmpty else { throw StageError.invalid }
          let manifest: [String: Any] = ["v": 1, "id": id,
            "createdAt": Int64(Date().timeIntervalSince1970 * 1000), "text": text, "items": self.files]
          let data = try JSONSerialization.data(withJSONObject: manifest)
          try data.write(to: dir.appendingPathComponent("manifest.json"), options: .atomic)
          self.show("Saved for Jay. Open Jay to choose a chat and send.")
        } catch { try? fm.removeItem(at: dir); self.show("Could not save this share. Please try again.") }
      }
    } catch { try? fm.removeItem(at: dir); show("Could not save this share. Please try again.") }
  }

  private enum StageError: Error { case invalid }
  private func load(_ providers: [NSItemProvider], index: Int, dir: URL, complete: @escaping (Error?) -> Void) {
    if index == providers.count { complete(nil); return }
    let provider = providers[index]
    let next: (Error?) -> Void = { error in
      if let error = error { complete(error) }
      else { self.load(providers, index: index + 1, dir: dir, complete: complete) }
    }
    // Select one representation per item. File representations are copied
    // INSIDE the callback, while their temporary provider URL is still valid.
    if let type = provider.registeredTypeIdentifiers.first(where: { value in
      guard let type = UTType(value) else { return false }
      return type.conforms(to: .data) && !type.conforms(to: .text) && !type.conforms(to: .url)
    }) {
      provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
        guard let url = url, error == nil else { next(error ?? StageError.invalid); return }
        do { try self.copy(url, provider: provider, type: UTType(type), dir: dir); next(nil) }
        catch { next(error) }
      }
    } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
      provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
        guard let url = item as? URL, url.isFileURL, error == nil else { next(error ?? StageError.invalid); return }
        do { try self.copy(url, provider: provider, type: UTType(filenameExtension: url.pathExtension), dir: dir); next(nil) }
        catch { next(error) }
      }
    } else {
      let type = provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) ? UTType.url : UTType.plainText
      provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, error in
        if let text = item as? String { self.texts.append(text); next(nil) }
        else if let url = item as? URL, !url.isFileURL { self.texts.append(url.absoluteString); next(nil) }
        else { next(error ?? StageError.invalid) }
      }
    }
  }

  private func copy(_ source: URL, provider: NSItemProvider, type: UTType?, dir: URL) throws {
    guard source.isFileURL else { throw StageError.invalid }
    let scoped = source.startAccessingSecurityScopedResource()
    defer { if scoped { source.stopAccessingSecurityScopedResource() } }
    let attrs = try source.resourceValues(forKeys: [.isRegularFileKey])
    guard attrs.isRegularFile == true,
      let input = InputStream(url: source) else { throw StageError.invalid }
    let target = dir.appendingPathComponent(String(files.count))
    guard let output = OutputStream(url: target, append: false) else { throw StageError.invalid }
    input.open(); output.open()
    defer { input.close(); output.close() }
    var count: Int64 = 0
    var buffer = [UInt8](repeating: 0, count: 65536)
    while true {
      let n = input.read(&buffer, maxLength: 65536)
      if n == 0 { break }
      guard n > 0 else { throw input.streamError ?? StageError.invalid }
      count += Int64(n); total += Int64(n)
      guard total <= cap else { throw StageError.invalid }
      try buffer.withUnsafeBufferPointer { ptr in
        var written = 0
        while written < n {
          let w = output.write(ptr.baseAddress!.advanced(by: written), maxLength: n - written)
          guard w > 0 else { throw output.streamError ?? StageError.invalid }
          written += w
        }
      }
    }
    try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: target.path)
    let raw = provider.suggestedName ?? source.lastPathComponent
    let bad = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:<>\"|?*"))
    let name = String(raw.unicodeScalars.map { bad.contains($0) ? "_" : String($0) }.joined().prefix(200))
    files.append(["file": target.lastPathComponent, "name": name.isEmpty ? "shared-file" : name,
      "mime": type?.preferredMIMEType ?? "application/octet-stream", "size": count])
  }
}
