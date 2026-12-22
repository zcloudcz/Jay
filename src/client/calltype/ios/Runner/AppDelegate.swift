import AVFAudio
import CallKit
import CryptoKit
import Flutter
import PushKit
import Security
import UIKit
import UserNotifications
import WebRTC
import flutter_callkit_incoming

/// Native side of notifications (spec 2026-11-06, section 2, iOS):
/// - the APNs device token comes straight from UIKit, NOT from Firebase, over
///   the method channel `cz.zcloud.jay/apns` (see ApnsPushProvider in Dart);
/// - taps on SERVER pushes are forwarded to Dart with their data
///   (`type`, `conversationId`, `v`) so the app opens that conversation.
///   Taps on local notifications are left to flutter_local_notifications.
///
/// Call ringing on a closed app (spec 2026-11-06-call-ringing, section 2):
/// PushKit VoIP pushes are reported to CallKit through flutter_callkit_incoming
/// (its README / example AppDelegate), synchronously in the PushKit callback
/// as iOS requires. The Dart side (CallRingCoordinator) takes over from the
/// CallKit events; WebRTC audio runs on the session CallKit activates.
///
/// Private push (arch-private-push.md 6.2): a push through the gateway
/// carries no type or conversation id in clear. Alert taps forward the
/// encrypted `d` to Dart, which decrypts it. VoIP pushes
/// (`{"v":"2","k":"ring","callId","d"}`) are reported to CallKit from the
/// clear `callId`; `d` is decrypted natively with the push key Dart stored
/// in the keychain (`setPushKey`), and only adds the conversation. Without a
/// readable key (before the first unlock) the call still rings.
@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate,
  PKPushRegistryDelegate, CallkitIncomingAppDelegate
{
  private var apnsChannel: FlutterMethodChannel?
  private var shareChannel: FlutterMethodChannel?
  /// Dart calls waiting for `didRegisterForRemoteNotifications...`.
  private var pendingRegistrations: [FlutterResult] = []
  /// A server-push tap Dart has not received yet (cold start: the tap can
  /// arrive before the Dart side listens). Handed out by
  /// `takeLaunchNotification` or cleared once a live delivery succeeded.
  private var pendingTap: [String: String]?
  /// PushKit registry; must live as long as the app.
  private var voipRegistry: PKPushRegistry?
  /// The last VoIP token: PushKit can deliver it before the plugins are
  /// registered (implicit engine), so it is handed over again afterwards.
  private var voipToken: String?
  /// Used only when a VoIP push arrives before flutter_callkit_incoming is
  /// registered: iOS terminates an app that does not report a VoIP push.
  private lazy var fallbackProvider: CXProvider = {
    let configuration = CXProviderConfiguration()
    configuration.supportsVideo = false
    configuration.maximumCallsPerCallGroup = 1
    configuration.includesCallsInRecents = false
    return CXProvider(configuration: configuration)
  }()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Required by flutter_local_notifications (README, iOS setup) and by the
    // server-push tap handling below: FlutterAppDelegate forwards every
    // callback to the plugins.
    UNUserNotificationCenter.current().delegate = self as UNUserNotificationCenterDelegate
    // PushKit (flutter_callkit_incoming README / PUSHKIT.md), registered at
    // launch so the VoIP push that launched the app is delivered.
    let registry = PKPushRegistry(queue: DispatchQueue.main)
    registry.delegate = self
    registry.desiredPushTypes = [PKPushType.voIP]
    voipRegistry = registry
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  /// Registry key of the app's own channel. It also marks an engine whose
  /// plugins are registered (`hasPlugin`), see `startEngineForCall`.
  static let appChannelKey = "JayAppChannel"

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    let registry = engineBridge.pluginRegistry
    // WHY the check: an engine started for a call without a scene
    // (`startEngineForCall`) is the one the storyboard's view controller
    // takes over when the user opens Jay, and this callback runs for it
    // too. Registering every plugin a second time on the same engine
    // would double their channels. A new engine has no such key.
    if !registry.hasPlugin(AppDelegate.appChannelKey) {
      GeneratedPluginRegistrant.register(with: registry)
      // With the UIScene lifecycle the engine is created implicitly, so an
      // application-level channel is registered here, not in
      // didFinishLaunching.
      if let registrar = registry.registrar(forPlugin: AppDelegate.appChannelKey) {
        setUpAppChannel(registrar.messenger())
      }
    }
    // A share is consumed only by the scene-created foreground engine,
    // never by the headless call engine that also registers app channels.
    if !registry.hasPlugin("JayShareChannel"),
       let registrar = registry.registrar(forPlugin: "JayShareChannel") {
      shareChannel = JayShareChannel.install(registrar.messenger())
    }
    // The app is open now: the "tap to open" call notice has done its job.
    UNUserNotificationCenter.current().removeDeliveredNotifications(
      withIdentifiers: [AppDelegate.callWithoutEngineNotification])
    if let token = voipToken {
      SwiftFlutterCallkitIncomingPlugin.sharedInstance?.setDevicePushTokenVoIP(token)
    }
  }

  private func setUpAppChannel(_ messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "cz.zcloud.jay/apns", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handleApnsCall(call, result: result)
    }
    apnsChannel = channel
  }

  /// Starts the Flutter engine for a call that arrives while no scene
  /// exists (Jay was swiped away or never opened since the phone started;
  /// spec 2026-12-21-call-ring-fix-and-bug-report, C5 / D12).
  ///
  /// WHY: with the UIScene lifecycle the engine is created by the first
  /// scene. A VoIP push launches the app in the background WITHOUT a
  /// scene, so there was no engine, no flutter_callkit_incoming and no
  /// Dart code that could answer: the call was ended at once and only a
  /// notification was left.
  ///
  /// HOW: FlutterAppDelegate is a plugin registry. Asked for a registrar
  /// while no Flutter view controller exists, it creates its "launch
  /// engine" and runs `main()` headless (the path every app used before
  /// the scene lifecycle). When the user opens Jay later, the storyboard's
  /// view controller takes this same engine over: one Dart isolate, one
  /// database connection, a running call goes on.
  ///
  /// Locked phone (review 2 of 1.9.0, D12c): `main()` needs the device
  /// secret, the database key and the identity keys. Since 1.9.0 Dart
  /// keeps them in the keychain class "after first unlock" and writes a
  /// marker item once every item of an updated installation was moved
  /// (IosKeychainClass in secure_storage.dart). With that marker readable
  /// the engine starts on a locked phone too, so the call rings through
  /// CallKit and can be answered from the lock screen. Without it (the
  /// first launch after the update has not happened on an unlocked phone
  /// yet, or the phone was not unlocked since it started) a `main()` that
  /// cannot read its keys must not run: the notification fallback stays.
  ///
  /// UNVERIFIED until a TestFlight build: this host cannot compile Swift.
  private func startEngineForCall() {
    guard UIApplication.shared.isProtectedDataAvailable || IdentityKeychain.readableWhileLocked()
    else { return }
    // Nil when the launch engine was already handed to a view controller:
    // then there is nothing to start here.
    guard let registrar = self.registrar(forPlugin: AppDelegate.appChannelKey) else { return }
    GeneratedPluginRegistrant.register(with: self)
    setUpAppChannel(registrar.messenger())
    if let token = voipToken {
      SwiftFlutterCallkitIncomingPlugin.sharedInstance?.setDevicePushTokenVoIP(token)
    }
  }

  private func handleApnsCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "register":
      // The notification permission was requested before (Dart, through
      // flutter_local_notifications). The token arrives asynchronously.
      pendingRegistrations.append(result)
      UIApplication.shared.registerForRemoteNotifications()
    case "takeLaunchNotification":
      result(pendingTap)
      pendingTap = nil
    case "setPushKey":
      // Dart's copy of the private push key, for the PushKit handler that
      // runs before (or without) the Flutter engine.
      guard let encoded = call.arguments as? String,
        let key = PushDataCrypto.base64UrlDecode(encoded), key.count == 32,
        PushKeychain.store(key)
      else {
        result(FlutterError(code: "push_key", message: "not stored", details: nil))
        return
      }
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Background message sync (spec 2026-12-19-background-sync B2): a chat
  /// alert with `content-available` wakes the app; Dart fetches and stores
  /// the queued messages (channel method `backgroundPush`) and answers
  /// "newData", "noData" or "failed". The visible alert is shown by iOS
  /// either way, so every failure here only means "no early fetch".
  ///
  /// WHY no call to super: FlutterAppDelegate only forwards this callback
  /// to the plugins. None of them handles Jay's own APNs payload, and one
  /// that called the completion handler too would call it twice.
  ///
  /// The handler is called exactly once: by Dart's answer, or by the timer
  /// at 25 s (iOS allows about 30 s) when Dart did not answer. Both run on
  /// the main queue, so the flag needs no lock. Without a Flutter engine
  /// (a cold background launch before any scene exists) there is no
  /// channel: answer at once.
  override func application(
    _ application: UIApplication,
    didReceiveRemoteNotification userInfo: [AnyHashable: Any],
    fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
  ) {
    guard let channel = apnsChannel else {
      completionHandler(.noData)
      return
    }
    var finished = false
    let finish: (UIBackgroundFetchResult) -> Void = { result in
      if finished { return }
      finished = true
      completionHandler(result)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 25) { finish(.failed) }
    channel.invokeMethod("backgroundPush", arguments: nil) { answer in
      switch answer as? String {
      case "newData": finish(.newData)
      case "failed": finish(.failed)
      default: finish(.noData)
      }
    }
  }

  override func application(
    _ application: UIApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Foundation.Data
  ) {
    // Contract 1.1: `apns` tokens are sent as lowercase hex.
    let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
    let waiting = pendingRegistrations
    pendingRegistrations = []
    if waiting.isEmpty {
      // Unsolicited (token rotated by the OS): Dart re-registers it.
      apnsChannel?.invokeMethod("onToken", arguments: hex)
    }
    waiting.forEach { $0(hex) }
    super.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
  }

  override func application(
    _ application: UIApplication,
    didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {
    // Typical on the simulator or a build signed without the
    // aps-environment entitlement: Dart reports "not configured" and local
    // notifications keep working.
    let waiting = pendingRegistrations
    pendingRegistrations = []
    waiting.forEach {
      $0(FlutterError(code: "apns_unavailable", message: error.localizedDescription, details: nil))
    }
    super.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
  }

  override func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    // Only server pushes: a local notification's tap is reported by
    // flutter_local_notifications through the super call below.
    if response.notification.request.trigger is UNPushNotificationTrigger {
      let info = response.notification.request.content.userInfo
      var data: [String: String] = [:]
      // `d`: the encrypted data of a v2 push, decrypted by Dart.
      for key in ["type", "conversationId", "v", "d"] {
        if let value = info[key] as? String { data[key] = value }
      }
      deliverTap(data)
    }
    super.userNotificationCenter(center, didReceive: response, withCompletionHandler: completionHandler)
  }

  private func deliverTap(_ data: [String: String]) {
    pendingTap = data
    guard let channel = apnsChannel else { return }
    channel.invokeMethod("onNotificationTap", arguments: data) { [weak self] result in
      // Delivered only when Dart has a handler; otherwise keep it for
      // takeLaunchNotification so a cold-start tap is not lost.
      if result is FlutterError { return }
      if let object = result as? NSObject, object === FlutterMethodNotImplemented { return }
      self?.pendingTap = nil
    }
  }

  // MARK: - PushKit (call ringing spec, section 2, iOS)

  func pushRegistry(
    _ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType
  ) {
    // Lowercase hex like the APNs token; Dart sends it to
    // PUT /devices/{id}/voip-token on the plugin's token event.
    let token = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
    voipToken = token
    SwiftFlutterCallkitIncomingPlugin.sharedInstance?.setDevicePushTokenVoIP(token)
  }

  func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
    // Empty token: Dart sends DELETE /devices/{id}/voip-token.
    voipToken = ""
    SwiftFlutterCallkitIncomingPlugin.sharedInstance?.setDevicePushTokenVoIP("")
  }

  func pushRegistry(
    _ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload,
    for type: PKPushType, completion: @escaping () -> Void
  ) {
    guard type == .voIP else {
      completion()
      return
    }
    // Payload v1 (spec 1.3): {"aps":{}, "type", "callId", "conversationId", "v"};
    // v2 (private push): {"aps":{}, "v":"2", "k":"ring", "callId", "d"}.
    // No caller data (R4): CallKit shows "Jay". Every VoIP push MUST be
    // reported to CallKit, even a malformed one, inside this callback.
    // Everything below up to the report is synchronous: the keychain read
    // and AES-GCM of ~100 bytes, no dispatch, no network.
    let ring = AppDelegate.voipRing(
      from: payload.dictionaryPayload, pushKey: PushKeychain.load())
    let callId = ring.callId
    let uuid = AppDelegate.ringUUID(for: callId)

    if ring.cancel {
      // Never sent to a VoIP token (the server routes cancels to FCM only),
      // but if one arrives it must still be reported; end it at once.
      let update = CXCallUpdate()
      update.remoteHandle = CXHandle(type: .generic, value: "Jay")
      update.localizedCallerName = "Jay"
      fallbackProvider.reportNewIncomingCall(with: uuid, update: update) { [weak self] _ in
        self?.fallbackProvider.reportCall(with: uuid, endedAt: Date(), reason: .remoteEnded)
        completion()
      }
      return
    }

    if SwiftFlutterCallkitIncomingPlugin.sharedInstance == nil {
      // Launched by this push with no scene: bring the engine and the
      // plugins up now, synchronously, so the call is reported through
      // the plugin below and Dart can answer it.
      startEngineForCall()
    }

    guard let plugin = SwiftFlutterCallkitIncomingPlugin.sharedInstance else {
      // No engine could be started (the phone is locked, Jay was
      // terminated and its keychain items are not readable while locked
      // yet, see startEngineForCall). Report and end the call at
      // once so iOS does not terminate the app; the caller's hangup
      // reaches the app later as a missed call.
      let update = CXCallUpdate()
      update.remoteHandle = CXHandle(type: .generic, value: "Jay")
      update.localizedCallerName = "Jay"
      update.hasVideo = false
      fallbackProvider.reportNewIncomingCall(with: uuid, update: update) { [weak self] _ in
        self?.fallbackProvider.reportCall(with: uuid, endedAt: Date(), reason: .failed)
        // 1.9.0 (spec 2026-12-21, D12): CallKit cannot ring here, because
        // without an engine no Dart code could answer. Leave something the
        // user can act on: the pending offer waits on the server for the
        // ring time, so unlocking and opening Jay from this notification
        // still rings.
        AppDelegate.notifyCallWithoutEngine()
        completion()
      }
      return
    }

    let data = flutter_callkit_incoming.Data(
      id: uuid.uuidString.lowercased(), nameCaller: "Jay", handle: "Jay", type: 0)
    data.appName = "Jay"
    data.handleType = "generic"
    data.supportsVideo = false
    data.maximumCallGroups = 1
    data.maximumCallsPerCallGroup = 1
    data.supportsDTMF = false
    data.supportsHolding = false
    data.supportsGrouping = false
    data.supportsUngrouping = false
    // R9: keep Jay calls out of the Phone app's Recents (privacy).
    data.includesCallsInRecents = false
    data.audioSessionMode = "voiceChat"
    // The caller rings for 60 s (WebRTCManager.ringTimeout); so does CallKit.
    data.duration = 60000
    // The plugin's missed-call notification is not localized; the Dart side
    // shows a localized one instead.
    data.isShowMissedCallNotification = false
    var extra: [String: Any] = [
      "callId": callId,
      "ts": Int64(Date().timeIntervalSince1970 * 1000),
    ]
    if let conversationId = ring.conversationId {
      extra["conversationId"] = conversationId
    }
    data.extra = extra as NSDictionary
    plugin.showCallkitIncoming(data, fromPushKit: true) {
      completion()
    }
  }

  static let callWithoutEngineNotification = "jay-incoming-call"

  /// A plain local notification for a call that arrived while no Flutter
  /// engine exists (the app was terminated). No caller data, like every
  /// push (R4). Czech for a `cs` device, else English: the same rule the
  /// server uses for push texts; the ARB strings are not reachable here.
  static func notifyCallWithoutEngine() {
    let content = UNMutableNotificationContent()
    content.title = "Jay"
    let czech = Locale.preferredLanguages.first?.hasPrefix("cs") ?? false
    content.body =
      czech ? "Příchozí hovor. Klepnutím otevřete Jay." : "Incoming call. Tap to open Jay."
    content.sound = UNNotificationSound.default
    let request = UNNotificationRequest(
      identifier: callWithoutEngineNotification, content: content, trigger: nil)
    UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
  }

  /// What a VoIP push asks for. v2: the clear `callId` decides; `d` only adds
  /// the conversation, and only when it decrypts to the same call (a
  /// mismatching `d` is ignored). Pure, so RunnerTests covers it.
  static func voipRing(from info: [AnyHashable: Any], pushKey: Foundation.Data?) -> VoipRing {
    let clearCallId = (info["callId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    let callId = clearCallId ?? UUID().uuidString.lowercased()
    guard (info["v"] as? String) == "2" else {
      return VoipRing(
        callId: callId, conversationId: info["conversationId"] as? String, cancel: false)
    }
    let cancel = (info["k"] as? String) == "cancel"
    var conversationId: String?
    if !cancel, let key = pushKey, let d = info["d"] as? String,
      let inner = PushDataCrypto.decrypt(d, key: key),
      inner["type"] == "incoming_call", inner["callId"] == clearCallId
    {
      conversationId = inner["conversationId"]
    }
    return VoipRing(callId: callId, conversationId: conversationId, cancel: cancel)
  }

  /// The CallKit UUID of a call: the call id itself when it is a UUID (always
  /// true for calls the app starts), else a UUIDv5 (SHA-1, RFC 4122) of it in
  /// the URL namespace. Must match `ringIdFor` in lib/features/calls/call_ring.dart.
  static func ringUUID(for callId: String) -> UUID {
    if let uuid = UUID(uuidString: callId) {
      return uuid
    }
    // NAMESPACE_URL 6ba7b811-9dad-11d1-80b4-00c04fd430c8
    var input: [UInt8] = [
      0x6b, 0xa7, 0xb8, 0x11, 0x9d, 0xad, 0x11, 0xd1,
      0x80, 0xb4, 0x00, 0xc0, 0x4f, 0xd4, 0x30, 0xc8,
    ]
    input.append(contentsOf: Array(callId.utf8))
    var h: [UInt8] = Array(Array(Insecure.SHA1.hash(data: input)).prefix(16))
    h[6] = (h[6] & 0x0F) | 0x50
    h[8] = (h[8] & 0x3F) | 0x80
    return UUID(
      uuid: (
        h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7],
        h[8], h[9], h[10], h[11], h[12], h[13], h[14], h[15]
      ))
  }

  // MARK: - CallkitIncomingAppDelegate (flutter_callkit_incoming README)

  func onAccept(_ call: Call, _ action: CXAnswerCallAction) {
    // WebRTC must not start its own audio before CallKit activates the
    // session (README "Use if using WebRTC"); didActivateAudioSession turns
    // it on. Only for CallKit calls: in-app calls keep automatic audio.
    RTCAudioSession.sharedInstance().useManualAudio = true
    RTCAudioSession.sharedInstance().isAudioEnabled = false
    action.fulfill()
  }

  func onDecline(_ call: Call, _ action: CXEndCallAction) {
    action.fulfill()
  }

  func onEnd(_ call: Call, _ action: CXEndCallAction) {
    action.fulfill()
    restoreAutomaticAudio()
  }

  func onTimeOut(_ call: Call) {
  }

  func didActivateAudioSession(_ audioSession: AVAudioSession) {
    RTCAudioSession.sharedInstance().audioSessionDidActivate(audioSession)
    RTCAudioSession.sharedInstance().isAudioEnabled = true
  }

  func didDeactivateAudioSession(_ audioSession: AVAudioSession) {
    RTCAudioSession.sharedInstance().audioSessionDidDeactivate(audioSession)
    restoreAutomaticAudio()
  }

  func providerDidReset() {
    restoreAutomaticAudio()
  }

  /// Back to WebRTC's own audio handling for the next in-app call.
  private func restoreAutomaticAudio() {
    RTCAudioSession.sharedInstance().isAudioEnabled = true
    RTCAudioSession.sharedInstance().useManualAudio = false
  }
}

/// A VoIP push after decoding (see `AppDelegate.voipRing`).
struct VoipRing: Equatable {
  let callId: String
  /// Nil when `d` is missing, unreadable (no key before the first unlock,
  /// key lost) or about another call: CallKit then shows the generic text.
  let conversationId: String?
  let cancel: Bool
}

/// Push data `d` (arch-private-push.md 3.2): base64url(nonce(12) ||
/// AES-256-GCM(pushKey, JSON, aad "CallType-PushData-v1") || tag(16)).
/// Mirrors PushDataCipher.decrypt in calltype_protocol; checked against
/// `push_seal_v1.json` in RunnerTests.
enum PushDataCrypto {
  static let aad = Foundation.Data("CallType-PushData-v1".utf8)

  static func decrypt(_ d: String, key: Foundation.Data) -> [String: String]? {
    guard key.count == 32, d.count <= 1024, let bytes = base64UrlDecode(d), bytes.count >= 28
    else { return nil }
    let raw = [UInt8](bytes)
    do {
      let box = try AES.GCM.SealedBox(
        nonce: AES.GCM.Nonce(data: Foundation.Data(raw[0..<12])),
        ciphertext: Foundation.Data(raw[12..<(raw.count - 16)]),
        tag: Foundation.Data(raw[(raw.count - 16)...]))
      let plain = try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad)
      guard let json = try JSONSerialization.jsonObject(with: plain) as? [String: Any],
        (json["v"] as? NSNumber)?.intValue == 1,
        let type = json["type"] as? String, validType(type),
        let conversationId = json["conversationId"] as? String, validId(conversationId)
      else { return nil }
      var out = ["type": type, "conversationId": conversationId]
      if let callId = json["callId"] {
        guard let id = callId as? String, validId(id) else { return nil }
        out["callId"] = id
      }
      return out
    } catch {
      return nil
    }
  }

  static func base64UrlDecode(_ value: String) -> Foundation.Data? {
    var b64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    let pad = (4 - b64.count % 4) % 4
    if pad == 3 { return nil }
    b64 += String(repeating: "=", count: pad)
    return Foundation.Data(base64Encoded: b64)
  }

  private static func validType(_ type: String) -> Bool {
    !type.isEmpty && type.count <= 32 && type.unicodeScalars.allSatisfy {
      ($0 >= "a" && $0 <= "z") || $0 == "_"
    }
  }

  private static func validId(_ id: String) -> Bool { !id.isEmpty && id.count <= 64 }
}

/// The keychain copy of the push key: the app's own access group, readable
/// after the first unlock, never synced or restored to another device.
/// Dart keeps the source of truth (SecurePushKeyStore) and mirrors it here.
/// Whether Dart can read its identity on a LOCKED phone: the marker item
/// that IosKeychainClass (lib/core/storage/secure_storage.dart) writes
/// through flutter_secure_storage after it moved every item to the class
/// "after first unlock". Service = the plugin's default account name,
/// account = `IosKeychainClass.markerKey`; keep both in step with Dart.
/// The data is requested on purpose: before the first unlock since the
/// phone started the read fails, and so must the engine start.
enum IdentityKeychain {
  static func readableWhileLocked() -> Bool {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "flutter_secure_storage_service",
      kSecAttrAccount as String: "ct_keychain_class",
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
      let data = item as? Foundation.Data
    else { return false }
    return String(data: data, encoding: .utf8) == "1"
  }
}

enum PushKeychain {
  static let service = "cz.zcloud.jay.push"
  static let account = "pushKey"

  private static var query: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
  }

  static func store(_ key: Foundation.Data) -> Bool {
    SecItemDelete(query as CFDictionary)
    var add = query
    add[kSecValueData as String] = key
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
  }

  /// Nil when there is no key or it cannot be read now
  /// (errSecInteractionNotAllowed before the first unlock).
  static func load() -> Foundation.Data? {
    var read = query
    read[kSecReturnData as String] = true
    read[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    guard SecItemCopyMatching(read as CFDictionary, &item) == errSecSuccess,
      let data = item as? Foundation.Data, data.count == 32
    else { return nil }
    return data
  }
}
