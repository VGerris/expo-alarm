import ExpoModulesCore
import UserNotifications
import AVFoundation
import Foundation
import os

private let alarmLog = Logger(subsystem: "com.vgerris.expo-alarm", category: "scheduling")
#if canImport(AlarmKit)
import AlarmKit
import ActivityKit
import SwiftUI
#endif

// Metadata payload for AlarmKit alarms (must conform to AlarmMetadata).
#if canImport(AlarmKit)
@available(iOS 26.1, *)
struct ExpoAlarmMetadata: AlarmMetadata, Sendable {
  let alarmId: String
}
#endif

public class ExpoAlarmModule: NSObject, AnyModule, UNUserNotificationCenterDelegate {
  public private(set) weak var appContext: AppContext?

  required public init(appContext: AppContext) {
    self.appContext = appContext
    super.init()
  }

  // MARK: - Private State
  private var audioPlayer: AVAudioPlayer?
  private var firingVolume: Float = 1
  private var isFiring = false
  private var userKeepScreenOn = false

  // The idle timer is disabled while ringing or while the user pinned the
  // screen awake from the app UI.
  private func applyIdleTimer(_ ringing: Bool) {
    #if canImport(UIKit)
    DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = self.userKeepScreenOn || ringing }
    #endif
  }
  private var currentFiringAlarmId: String?
  private var pendingAlarmFromNotification: (identifier: String, title: String, body: String?, sound: String?)?
  private var alarmKitWatchTask: Task<Void, Never>?
  // Maps AlarmKit UUID string -> app identifier for alarms we scheduled.
  private var alarmKitIdMap: [String: String] = [:]

  // MARK: - Sound Resolution
  // The alarm.mp3 is bundled in ExpoAlarmResources.bundle (not the main app bundle).
  // Critical alerts require the sound file to be accessible — we look in the resource bundle.
  private func resolveSoundFileURL() -> URL? {
    // Primary: look in the ExpoAlarmResources bundle (where podspec places it)
    if let resourceURL = Bundle.main.resourceURL,
       let bundle = Bundle(url: resourceURL.appendingPathComponent("ExpoAlarmResources.bundle")) {
      // Try the exact filename as bundled
      if let url = bundle.url(forResource: "alarm", withExtension: "mp3") {
        return url
      }
      if let url = bundle.url(forResource: "alarm", withExtension: "caf") {
        return url
      }
      // Try without extension
      if let url = bundle.url(forResource: "alarm", withExtension: nil) {
        return url
      }
    }
    // Fallback: main bundle (for development / manual copy)
    if let url = Bundle.main.url(forResource: "alarm", withExtension: "caf") {
      return url
    }
    if let url = Bundle.main.url(forResource: "alarm", withExtension: "mp3") {
      return url
    }
    if let url = Bundle.main.url(forResource: "alarm", withExtension: nil) {
      return url
    }
    return nil
  }

  // MARK: - AlarmKit (iOS 26+)
  // AlarmKit gives real alarm behavior: lock-screen presentation, screen wake,
  // sound that ignores the silent switch, system Stop button — no special
  // entitlement required (unlike critical alerts).

  #if canImport(AlarmKit)
  private func alarmKitUUID(for identifier: String) -> UUID {
    if let u = UUID(uuidString: identifier) {
      alarmKitIdMap[u.uuidString] = identifier
      persistAlarmKitMapping(uuid: u.uuidString, identifier: identifier)
      return u
    }
    let key = "alarmkit_uuid_\(identifier)"
    if let s = UserDefaults.standard.string(forKey: key), let u = UUID(uuidString: s) {
      alarmKitIdMap[u.uuidString] = identifier
      return u
    }
    let u = UUID()
    UserDefaults.standard.set(u.uuidString, forKey: key)
    alarmKitIdMap[u.uuidString] = identifier
    persistAlarmKitMapping(uuid: u.uuidString, identifier: identifier)
    return u
  }

  private func persistAlarmKitMapping(uuid: String, identifier: String) {
    UserDefaults.standard.set(identifier, forKey: "alarmkit_id_\(uuid)")
  }

  private func identifier(forAlarmKitUUID uuid: String) -> String? {
    if let id = alarmKitIdMap[uuid] { return id }
    if let id = UserDefaults.standard.string(forKey: "alarmkit_id_\(uuid)") {
      alarmKitIdMap[uuid] = id
      return id
    }
    return nil
  }

  @available(iOS 26.1, *)
  private func localeWeekday(fromCalendarWeekday weekday: Int) -> Locale.Weekday {
    switch weekday {
    case 1: return .sunday
    case 2: return .monday
    case 3: return .tuesday
    case 4: return .wednesday
    case 5: return .thursday
    case 6: return .friday
    default: return .saturday
    }
  }

  @available(iOS 26.1, *)
  private func scheduleWithAlarmKit(
    identifier: String,
    title: String,
    body: String?,
    date: Date,
    repeating: Bool,
    repeatInterval: TimeInterval?,
    sound: String?
  ) async throws {
    let state = try await AlarmManager.shared.requestAuthorization()
    alarmLog.info("AlarmKit authorization state = \(String(describing: state), privacy: .public)")
    guard state == .authorized else {
      throw NSError(domain: "ExpoAlarm", code: 403, userInfo: [NSLocalizedDescriptionKey: "Alarm access not granted (state: \(state)). Enable it in Settings > Apps > Calarm > Alarms."])
    }
    alarmLog.info("AlarmKit scheduling id=\(identifier, privacy: .public) repeating=\(repeating) date=\(date, privacy: .public) sound=\(sound ?? "default", privacy: .public)")

    let alert = AlarmPresentation.Alert(title: "\(title)")
    let presentation = AlarmPresentation(alert: alert)
    let attributes = AlarmAttributes<ExpoAlarmMetadata>(
      presentation: presentation,
      metadata: ExpoAlarmMetadata(alarmId: identifier),
      tintColor: .orange)

    let schedule: Alarm.Schedule
    if repeating {
      let comps = Calendar.current.dateComponents([.hour, .minute, .weekday], from: date)
      let weekday = localeWeekday(fromCalendarWeekday: comps.weekday ?? 1)
      schedule = .relative(Alarm.Schedule.Relative(
        time: Alarm.Schedule.Relative.Time(hour: comps.hour ?? 0, minute: comps.minute ?? 0),
        repeats: .weekly([weekday])))
    } else {
      schedule = .fixed(date)
    }

    // Play the app's own alarm sound (sea sound) if provided, else system default.
    let alertSound: AlertConfiguration.AlertSound
    if let sound = sound, !sound.isEmpty {
      alertSound = .named(sound)
    } else {
      alertSound = .default
    }

    let configuration = AlarmManager.AlarmConfiguration<ExpoAlarmMetadata>.alarm(
      schedule: schedule,
      attributes: attributes,
      sound: alertSound)

    let uuid = alarmKitUUID(for: identifier)

    do {
      _ = try await AlarmManager.shared.schedule(id: uuid, configuration: configuration)
    } catch {
      alarmLog.error("AlarmKit schedule failed: \(error.localizedDescription, privacy: .public)")
      throw NSError(domain: "ExpoAlarm", code: 500, userInfo: [NSLocalizedDescriptionKey: "Failed to schedule alarm: \(error.localizedDescription)"])
    }

    self.storeAlarmInfo(identifier: identifier, alarmData: [
      "identifier": identifier,
      "title": title,
      "body": body as Any,
      "date": (date.timeIntervalSince1970 * 1000).rounded(),
      "repeating": repeating,
      "repeatInterval": repeatInterval as Any,
      "sound": sound as Any,
      "enabled": true
    ])
  }

  @available(iOS 26.1, *)
  private func cancelAlarmKit(identifier: String) async {
    let uuid = alarmKitUUID(for: identifier)
    try? await AlarmManager.shared.cancel(id: uuid)
  }

  // Watch AlarmKit state changes to relay fired/stopped alarms to JS.
  @available(iOS 26.1, *)
  private func startAlarmKitWatcher() {
    alarmKitWatchTask?.cancel()
    alarmKitWatchTask = Task { [weak self] in
      var lastStates: [String: Alarm.State] = [:]
      do {
        for await alarms in AlarmManager.shared.alarmUpdates {
          guard let self = self else { return }
          var current: [String: Alarm.State] = [:]
          for alarm in alarms { current[alarm.id.uuidString] = alarm.state }

          for alarm in alarms {
            let uuid = alarm.id.uuidString
            let identifier = self.identifier(forAlarmKitUUID: uuid) ?? uuid
            if alarm.state == .alerting && lastStates[uuid] != .alerting {
              // System already rings + vibrates; just inform JS for its UI.
              let title = self.getStoredAlarmInfo(identifier: identifier)?["title"] as? String ?? "Alarm"
              #if canImport(UIKit)
              // Keep the screen lit while our in-app UI mirrors the ringing alarm.
              self.applyIdleTimer(true)
              #endif
              self.appContext?.eventEmitter?.sendEvent(withName: "alarmTriggered", body: [
                "alarmId": identifier,
                "title": title,
                "body": NSNull(),
                "sound": NSNull()
              ] as [String: Any])
            }
          }
          for (uuid, prev) in lastStates where current[uuid] == nil {
            if let identifier = self.identifier(forAlarmKitUUID: uuid) {
              // A system-side stop (Stop button, Dynamic Island) must also
              // kill our in-app takeover player, not just notify JS.
              if self.isFiring {
                self.stopSound()
                self.isFiring = false
                self.applyIdleTimer(false)
              }
              self.appContext?.eventEmitter?.sendEvent(withName: "alarmDismissed", body: [
                "alarmId": identifier
              ] as [String: Any])
              #if canImport(UIKit)
              self.applyIdleTimer(false)
              #endif
            }
          }
          lastStates = current
        }
      } catch {}
    }
  }
  #endif

  // MARK: - Alarm Scheduling
  private func scheduleWithNotifications(
    identifier: String,
    title: String,
    body: String?,
    date: Date,
    repeating: Bool,
    repeatInterval: TimeInterval?,
    sound: String?
  ) async throws {
    let center = UNUserNotificationCenter.current()

    // Wrap the Obj-C completion handler API in a continuation
    let granted = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, Error>) in
      center.requestAuthorization(options: [.alert, .sound]) { granted, error in
        if let error = error {
          continuation.resume(throwing: error)
        } else {
          continuation.resume(returning: granted)
        }
      }
    }

    guard granted else {
      throw NSError(domain: "ExpoAlarm", code: 403, userInfo: [NSLocalizedDescriptionKey: "Notification permission denied"])
    }

    // Resolve sound file — check main bundle first, then resource bundle
    var soundURL: URL? = nil
    if let customSound = sound, !customSound.isEmpty {
      // Try main bundle
      if let url = Bundle.main.url(forResource: customSound, withExtension: nil) {
        soundURL = url
      } else if let url = Bundle.main.url(forResource: customSound, withExtension: "caf") {
        soundURL = url
      } else if let url = Bundle.main.url(forResource: customSound, withExtension: "mp3") {
        soundURL = url
      }
      // Try resource bundle (where podspec places alarm.mp3)
      if soundURL == nil {
        if let resourceURL = Bundle.main.resourceURL,
           let bundle = Bundle(url: resourceURL.appendingPathComponent("ExpoAlarmResources.bundle")) {
          if let url = bundle.url(forResource: customSound, withExtension: nil) {
            soundURL = url
          } else if let url = bundle.url(forResource: customSound, withExtension: "caf") {
            soundURL = url
          } else if let url = bundle.url(forResource: customSound, withExtension: "mp3") {
            soundURL = url
          }
        }
      }
    }

    // An explicitly empty sound means "system default": resolve nothing and
    // skip the custom/critical sound setup below.
    let useCustomSound = (sound == nil) || !(sound!.isEmpty)
    if soundURL == nil && useCustomSound {
      soundURL = self.resolveSoundFileURL()
    }

    // Create notification content
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body ?? "Alarm"
    content.categoryIdentifier = "ALARM_CATEGORY"
    content.userInfo = ["alarmId": identifier, "from": "expo-alarm"]
    if let customSound = sound, !customSound.isEmpty {
      content.userInfo["sound"] = customSound
    }
    content.interruptionLevel = .critical

    // Set sound - use critical sound for lock screen
    // For critical alerts, the sound name must be available in the main bundle or resource bundle
    if let soundURL = soundURL {
      let soundName = soundURL.lastPathComponent
      content.sound = UNNotificationSound(named: UNNotificationSoundName(soundName))
    } else if let customSound = sound, !customSound.isEmpty {
      content.sound = UNNotificationSound(named: UNNotificationSoundName(customSound))
    } else if useCustomSound {
      // Use critical sound with category for lock screen wake behavior
      content.sound = UNNotificationSound.criticalSoundNamed(UNNotificationSoundName("alarm.mp3"))
    } else {
      content.sound = UNNotificationSound.default
    }

    // Create trigger
    let trigger: UNCalendarNotificationTrigger
    if repeating {
      // For repeating alarms (days of week), match hour/minute/dayOfWeek and repeat daily
      let components = Calendar.current.dateComponents([.hour, .minute, .weekday], from: date)
      trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: true)
    } else {
      trigger = UNCalendarNotificationTrigger(dateMatching: Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date), repeats: false)
    }

    let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)

    do {
      try await center.add(request)
    } catch {
      throw NSError(domain: "ExpoAlarm", code: 500, userInfo: [NSLocalizedDescriptionKey: "Failed to schedule alarm: \(error.localizedDescription)"])
    }

    // Store alarm info
    self.storeAlarmInfo(identifier: identifier, alarmData: [
      "identifier": identifier,
      "title": title,
      "body": body as Any,
      "date": (date.timeIntervalSince1970 * 1000).rounded(),
      "repeating": repeating,
      "repeatInterval": repeatInterval as Any,
      "sound": sound as Any,
      "enabled": true
    ])
  }

  // Unified schedule: AlarmKit on iOS 26+, notifications below that.
  private func scheduleAlarm(
    identifier: String,
    title: String,
    body: String?,
    date: Date,
    repeating: Bool,
    repeatInterval: TimeInterval?,
    sound: String?
  ) async throws -> String? {
    var alarmKitDiag: String? = nil
    #if canImport(AlarmKit)
    if #available(iOS 26.1, *) {
      do {
        try await scheduleWithAlarmKit(
          identifier: identifier,
          title: title,
          body: body,
          date: date,
          repeating: repeating,
          repeatInterval: repeatInterval,
          sound: sound)
        alarmLog.info("scheduled via AlarmKit OK id=\(identifier, privacy: .public)")
        return nil
      } catch {
        // requestAuthorization throws when access is denied; any AlarmKit
        // failure degrades to the notification path rather than failing hard.
        alarmKitDiag = String(describing: error)
        alarmLog.warning("AlarmKit attempt failed, falling back to notifications: \(String(describing: error), privacy: .public)")
      }
    }
    #endif
    try await scheduleWithNotifications(
      identifier: identifier,
      title: title,
      body: body,
      date: date,
      repeating: repeating,
      repeatInterval: repeatInterval,
      sound: sound)

    // Make the fallback reason visible on-device (device logs are filtered).
    if let diag = alarmKitDiag {
      let content = UNMutableNotificationContent()
      content.title = "ALARMKIT FALLBACK"
      content.body = String(diag.prefix(300))
      let request = UNNotificationRequest(identifier: "akdiag-\(UUID().uuidString)", content: content, trigger: nil)
      try? await UNUserNotificationCenter.current().add(request)
    }
    return alarmKitDiag
  }

  // MARK: - Alarm Management
  private func storeAlarmInfo(identifier: String, alarmData: [String: Any]) {
    let defaults = UserDefaults.standard
    let key = "alarm_\(identifier)"
    do {
      let data = try JSONSerialization.data(withJSONObject: alarmData)
      defaults.set(data, forKey: key)
    } catch {
      print("ExpoAlarm: Failed to store alarm info: \(error)")
    }
  }

  private func getStoredAlarmInfo(identifier: String) -> [String: Any]? {
    let defaults = UserDefaults.standard
    let key = "alarm_\(identifier)"
    guard let data = defaults.data(forKey: key) else { return nil }
    do {
      let alarmData = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
      return alarmData
    } catch {
      print("ExpoAlarm: Failed to read alarm info: \(error)")
      return nil
    }
  }

  private func removeStoredAlarmInfo(identifier: String) {
    let defaults = UserDefaults.standard
    defaults.removeObject(forKey: "alarm_\(identifier)")
  }

  private func getAllStoredAlarms() -> [[String: Any]] {
    var alarms: [[String: Any]] = []
    let defaults = UserDefaults.standard
    let allKeys = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("alarm_") && !$0.hasPrefix("alarmkit_") }

    for key in allKeys {
      guard let data = defaults.data(forKey: key) else { continue }
      do {
        if let alarmData = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] {
          alarms.append(alarmData)
        }
      } catch {
        print("ExpoAlarm: Failed to read alarm info: \(error)")
      }
    }

    return alarms
  }

  private func cancelNotification(identifier: String) {
    UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [identifier])
    #if canImport(AlarmKit)
    if #available(iOS 26.1, *) {
      Task { [weak self] in await self?.cancelAlarmKit(identifier: identifier) }
    }
    #endif
    removeStoredAlarmInfo(identifier: identifier)
  }

  // MARK: - Alarm Firing
  private func startFiringAlarm(identifier: String, title: String, body: String?, sound: String?) {
    guard !isFiring else { return }
    isFiring = true
    currentFiringAlarmId = identifier

    // Keep the screen on while the alarm is ringing (unlocked case).
    #if canImport(UIKit)
    DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = true }
    #endif

    // Stop any existing sound
    stopSound()

    // Play sound
    playAlarmSound(sound: sound)

    // Send alarm triggered event
    appContext?.eventEmitter?.sendEvent(withName: "alarmTriggered", body: [
      "alarmId": identifier,
      "title": title,
      "body": body as Any,
      "sound": sound as Any
    ])
  }

  private func stopFiringAlarm(identifier: String) {
    guard isFiring else { return }
    isFiring = false
    currentFiringAlarmId = nil

    #if canImport(UIKit)
    DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = false }
    #endif

    // Stop sound
    stopSound()

    // Send alarm dismissed event
    appContext?.eventEmitter?.sendEvent(withName: "alarmDismissed", body: [
      "alarmId": identifier
    ])
  }

  private func playAlarmSound(sound: String?) {
    // Ensure audio session allows sound playback even in silent mode
    let audioSession = AVAudioSession.sharedInstance()
    try? audioSession.setCategory(.playback, mode: .default, options: [.defaultToSpeaker, .mixWithOthers])
    try? audioSession.setActive(true)

    // Try to load and play the custom sound
    var url: URL?

    if let customSound = sound, !customSound.isEmpty {
      // Try with various extensions in main bundle
      if let found = Bundle.main.url(forResource: customSound, withExtension: nil) {
        url = found
      } else if let found = Bundle.main.url(forResource: customSound, withExtension: "caf") {
        url = found
      } else if let found = Bundle.main.url(forResource: customSound, withExtension: "mp3") {
        url = found
      }
      // Also try in the resource bundle
      if url == nil {
        if let resourceURL = Bundle.main.resourceURL,
           let bundle = Bundle(url: resourceURL.appendingPathComponent("ExpoAlarmResources.bundle")) {
          if let found = bundle.url(forResource: customSound, withExtension: nil) {
            url = found
          } else if let found = bundle.url(forResource: customSound, withExtension: "caf") {
            url = found
          } else if let found = bundle.url(forResource: customSound, withExtension: "mp3") {
            url = found
          }
        }
      }
    }

    // Fall back to module alarm sound
    if url == nil {
      url = resolveSoundFileURL()
    }

    // Fall back to default critical sound
    if url == nil {
      return
    }

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      do {
        let player = try AVAudioPlayer(contentsOf: url!)
        player.volume = self?.firingVolume ?? 1
        self?.audioPlayer = player
        player.play()
      } catch {
        print("ExpoAlarm: Failed to play alarm sound: \(error)")
      }
    }
  }

  private func stopSound() {
    audioPlayer?.stop()
    audioPlayer = nil
  }

  // MARK: - UNUserNotificationCenterDelegate
  public func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    let userInfo = notification.request.content.userInfo
    if userInfo["from"] as? String == "expo-alarm" {
      let identifier = userInfo["alarmId"] as? String ?? ""
      let title = notification.request.content.title
      let body = notification.request.content.body
      // Extract sound name from userInfo (we store it there explicitly)
      let soundName = userInfo["sound"] as? String

      // Start firing the alarm (plays sound via AVAudioPlayer + sends event)
      startFiringAlarm(identifier: identifier, title: title, body: body, sound: soundName)
    }
    // Critical alerts with interruptionLevel.critical bypass Do Not Disturb.
    // Do NOT include .sound here — the native module plays the alarm sound
    // via AVAudioPlayer in startFiringAlarm(). Including .sound would cause
    // the notification sound AND the alarm sound to play simultaneously.
    completionHandler([.banner, .list])
  }

  public func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
    let userInfo = response.notification.request.content.userInfo
    if userInfo["from"] as? String == "expo-alarm" {
      let identifier = userInfo["alarmId"] as? String ?? ""
      let title = response.notification.request.content.title
      let body = response.notification.request.content.body
      let soundName = userInfo["sound"] as? String

      // Store pending alarm so it can be handled when the app comes to foreground
      pendingAlarmFromNotification = (identifier: identifier, title: title, body: body, sound: soundName)

      // If the app is already active, fire immediately
      if isAppActive() {
        startFiringAlarm(identifier: identifier, title: title, body: body, sound: soundName)
      }
    }
    completionHandler()
  }

  private func isAppActive() -> Bool {
    #if canImport(UIKit)
    return UIApplication.shared.applicationState == .active
    #else
    return false
    #endif
  }

  // MARK: - Module Definition
  public func definition() -> ModuleDefinition {
    Name("ExpoAlarm")

    Events("alarmTriggered", "alarmDismissed")

    // Lifecycle
    OnCreate {
      // Request notification permission on startup
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }

      // Set this module as the delegate to receive notification events
      UNUserNotificationCenter.current().delegate = self

      #if canImport(AlarmKit)
      if #available(iOS 26.1, *) {
        // Relay AlarmKit fired/stopped transitions to JS while the app is alive.
        self.startAlarmKitWatcher()
        // Ask for alarm access at startup: scheduling-time prompts get missed,
        // and once denied AlarmKit never prompts again (docs: all schedules fail).
        Task {
          let state = try? await AlarmManager.shared.requestAuthorization()
          alarmLog.info("Startup AlarmKit authorization = \(String(describing: state), privacy: .public)")
        }
      }
      #endif
    }

    OnDestroy {
      self.alarmKitWatchTask?.cancel()
    }

    // isSupported
    Function("isSupported") { [weak self] in
      return true
    }

    // requestPermissionsAsync
    AsyncFunction("requestPermissionsAsync") {
      let center = UNUserNotificationCenter.current()
      let settings = await center.notificationSettings()

      let isCriticalAllowed = settings.criticalAlertSetting == .enabled
      let isAlertAllowed = settings.alertSetting == .enabled
      let soundAllowed = settings.soundSetting == .enabled

      return [
        "granted": isCriticalAllowed && isAlertAllowed && soundAllowed,
        "canAskAgain": !isCriticalAllowed
      ] as [String: Any]
    }

    // getPermissionsAsync (alias for requestPermissionsAsync)
    AsyncFunction("getPermissionsAsync") {
      let center = UNUserNotificationCenter.current()
      let settings = await center.notificationSettings()

      let isCriticalAllowed = settings.criticalAlertSetting == .enabled
      let isAlertAllowed = settings.alertSetting == .enabled
      let soundAllowed = settings.soundSetting == .enabled

      return [
        "granted": isCriticalAllowed && isAlertAllowed && soundAllowed,
        "canAskAgain": !isCriticalAllowed
      ] as [String: Any]
    }

    // scheduleAlarmAsync
    AsyncFunction("scheduleAlarmAsync") { (alarmData: [String: Any]) -> [String: Any] in
      let identifier = alarmData["identifier"] as! String
      let title = alarmData["title"] as! String
      let body = alarmData["body"] as? String
      let dateSeconds = (alarmData["date"] as! Double) / 1000.0
      let date = Date(timeIntervalSince1970: dateSeconds)
      let repeating = alarmData["repeating"] as? Bool ?? false
      let repeatInterval = alarmData["repeatInterval"] as? TimeInterval
      let sound = alarmData["sound"] as? String

      // If the scheduled time is in the past and not repeating, advance to next day
      var targetDate = date
      if !repeating && targetDate < Date() {
        targetDate = targetDate.addingTimeInterval(24 * 60 * 60)
      }

      // Cancel existing alarm with same identifier
      cancelNotification(identifier: identifier)

      // Schedule (AlarmKit on iOS 26+, notifications below)
      let alarmKitError = try await scheduleAlarm(
        identifier: identifier,
        title: title,
        body: body,
        date: targetDate,
        repeating: repeating,
        repeatInterval: repeatInterval,
        sound: sound
      )
      return ["scheduled": true, "alarmKitError": alarmKitError as Any]
    }

    // stopAlarmAsync — silence a ringing alarm but keep its schedule
    // (a repeating alarm must still fire next week; cancel removes it).
    AsyncFunction("stopAlarmAsync") { (identifier: String) in
      #if canImport(AlarmKit)
      if #available(iOS 26.1, *) {
        let uuid = self.alarmKitUUID(for: identifier)
        try? await AlarmManager.shared.stop(id: uuid)
      }
      #endif
      UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [identifier])
      if self.isFiring {
        self.stopFiringAlarm(identifier: identifier)
      } else {
        self.appContext?.eventEmitter?.sendEvent(withName: "alarmDismissed", body: [
          "alarmId": identifier
        ] as [String: Any])
      }
      #if canImport(UIKit)
      self.applyIdleTimer(false)
      #endif
    }

    // silenceSystemAlarmAsync — stop the system (AlarmKit) alarm presentation
    // without emitting dismissed events or touching our own player. Used for
    // the sunrise takeover: JS re-plays the sound with a volume ramp.
    AsyncFunction("silenceSystemAlarmAsync") { (identifier: String) in
      #if canImport(AlarmKit)
      if #available(iOS 26.1, *) {
        let uuid = self.alarmKitUUID(for: identifier)
        try? await AlarmManager.shared.stop(id: uuid)
      }
      #endif
    }

    // startAlarmSoundAsync — start our in-app AVAudioPlayer (volume 0...1
    // controlled live via setAlarmVolumeAsync).
    AsyncFunction("startAlarmSoundAsync") { (identifier: String) in
      let info = self.getStoredAlarmInfo(identifier: identifier) ?? [:]
      let title = info["title"] as? String ?? "Alarm"
      let body = info["body"] as? String
      let sound = info["sound"] as? String
      self.startFiringAlarm(identifier: identifier, title: title, body: body, sound: sound)
    }

    // setKeepScreenOnAsync — pin the screen awake while the app runs
    // (the alarm ringing case keeps it on regardless).
    AsyncFunction("setKeepScreenOnAsync") { (enabled: Bool) in
      self.userKeepScreenOn = enabled
      self.applyIdleTimer(self.isFiring)
    }

    // setAlarmVolumeAsync — live volume of the firing alarm player, 0...1.
    AsyncFunction("setAlarmVolumeAsync") { (volume: Double) in
      let v = Float(max(0, min(1, volume)))
      self.firingVolume = v
      self.audioPlayer?.volume = v
    }

    // getAlarmKitAuthorizationAsync — current AlarmKit permission state,
    // read-only (does not trigger a prompt).
    AsyncFunction("getAlarmKitAuthorizationAsync") { () -> String in
      #if canImport(AlarmKit)
      if #available(iOS 26.1, *) {
        let state = AlarmManager.shared.authorizationState
        alarmLog.info("AlarmKit authorizationState = \(String(describing: state), privacy: .public)")
        return String(describing: state)
      }
      return "unavailable-needs-iOS-26.1"
      #else
      return "unavailable-no-AlarmKit"
      #endif
    }

    // cancelAlarmAsync
    AsyncFunction("cancelAlarmAsync") { (identifier: String) in
      cancelNotification(identifier: identifier)
      // Also stop any currently playing alarm sound (e.g., when user dismisses)
      stopFiringAlarm(identifier: identifier)
    }

    // cancelAllAlarmsAsync
    AsyncFunction("cancelAllAlarmsAsync") {
      let alarms = getAllStoredAlarms()
      for alarm in alarms {
        let id = alarm["identifier"] as? String
        if let id = id {
          cancelNotification(identifier: id)
        }
      }
    }

    // getAllAlarmsAsync
    AsyncFunction("getAllAlarmsAsync") {
      return getAllStoredAlarms()
    }

    // getAlarmAsync
    AsyncFunction("getAlarmAsync") { (identifier: String) in
      return getStoredAlarmInfo(identifier: identifier) ?? [:] as [String: Any]
    }

    // hasAlarmAsync
    AsyncFunction("hasAlarmAsync") { (identifier: String) in
      return getStoredAlarmInfo(identifier: identifier) != nil
    }

    // setAlarmEnabledAsync
    AsyncFunction("setAlarmEnabledAsync") { (input: [String: Any]) in
      let identifier = input["identifier"] as? String
      let enabled = input["enabled"] as? Bool ?? true

      guard let identifier = identifier else {
        throw NSError(domain: "ExpoAlarm", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing identifier"])
      }

      guard let alarmInfo = getStoredAlarmInfo(identifier: identifier) else {
        throw NSError(domain: "ExpoAlarm", code: 2, userInfo: [NSLocalizedDescriptionKey: "Alarm with identifier '\(identifier)' not found"])
      }

      if enabled {
        // Re-enable: cancel existing and reschedule
        cancelNotification(identifier: identifier)

        let title = alarmInfo["title"] as? String ?? ""
        let body = alarmInfo["body"] as? String
        let dateSeconds = (alarmInfo["date"] as? Double ?? 0) / 1000.0
        let date = Date(timeIntervalSince1970: dateSeconds)
        let repeating = alarmInfo["repeating"] as? Bool ?? false
        let repeatInterval = alarmInfo["repeatInterval"] as? TimeInterval
        let sound = alarmInfo["sound"] as? String

        try await scheduleAlarm(
          identifier: identifier,
          title: title,
          body: body,
          date: date,
          repeating: repeating,
          repeatInterval: repeatInterval,
          sound: sound
        )
      } else {
        // Disable: cancel the pending notification but keep stored alarm
        cancelNotification(identifier: identifier)
      }
    }

    // checkPendingAlarmFromNotificationAsync
    AsyncFunction("checkPendingAlarmFromNotificationAsync") { () -> [String: Any]? in
      if let pending = self.pendingAlarmFromNotification {
        // Clear the pending state
        self.pendingAlarmFromNotification = nil

        // Start firing the alarm
        self.startFiringAlarm(
          identifier: pending.identifier,
          title: pending.title,
          body: pending.body,
          sound: pending.sound
        )

        return [
          "alarmId": pending.identifier,
          "title": pending.title,
          "body": pending.body as Any,
          "sound": pending.sound as Any
        ] as [String: Any]
      }
      return nil
    }
  }
}
