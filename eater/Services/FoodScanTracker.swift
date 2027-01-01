import Foundation
import UIKit

/// Keeps a food scan alive after the upload returns, including when the app is hidden.
final class FoodScanTracker {
  static let shared = FoodScanTracker()

  enum Kind: String, Codable {
    case food, weight, text, tryManual
  }

  struct Pending: Codable {
    var scanId: String
    var kind: Kind
    var mealTime: Int64
    var text: String
    var imageId: String
    var email: String
    var accepted: Bool
    var startedAt: Date
    var waitingExpired: Bool
  }

  private let defaultsKey = "pending_food_scans"
  private let lock = NSLock()
  private var polling = Set<String>()
  private var backgroundTask = UIBackgroundTaskIdentifier.invalid

  private init() {}

  static func presentFailure(code: String, weight: Bool) {
    if code == "daily_limit" || code == "busy" { return }
    if weight {
      AlertHelper.showAlert(
        title: loc("error.scale.title", "Scale Not Recognized"),
        message: loc(
          "error.scale.msg",
          "We couldn't read your weight scale. Please make sure:\n• The scale display shows a clear number\n• The lighting is good\n• The scale is on a flat surface\n• Take the photo straight on"
        ))
      return
    }
    if code == "timeout" || code == "network" {
      AlertHelper.showAlert(
        title: loc("error.network.title", "Connection Error"),
        message: loc(
          "error.network.food_timeout",
          "We are sorry. Network connection. Please try later. And eat healthy food!"))
      return
    }
    AlertHelper.showAlert(
      title: loc("error.food.title", "Food Not Recognized"),
      message: loc(
        "error.food.msg",
        "We couldn't identify the food in your photo. Please try taking another photo with better lighting and make sure the food is clearly visible."
      ))
  }

  var hasFoodScan: Bool {
    load().contains { $0.kind == .food || $0.kind == .text }
  }

  var hasWeightScan: Bool {
    load().contains { $0.kind == .weight }
  }

  var updatingMealTime: Int64? {
    load().first { $0.kind == .tryManual }?.mealTime
  }

  func resume() {
    dropExpired()
    for scan in load() {
      poll(scan.scanId, checkLimitFirst: true)
    }
  }

  func submitPhoto(
    image: UIImage,
    photoType: String,
    mealTime: Int64,
    onAccepted: @escaping () -> Void,
    onDone: @escaping () -> Void,
    onFailed: @escaping (String) -> Void
  ) {
    let kind: Kind = photoType == "weight_prompt" ? .weight : .food
    if kind == .food && hasFoodScan {
      onFailed("busy")
      return
    }
    if kind == .weight && hasWeightScan {
      onFailed("busy")
      return
    }
    let scan = Pending(
      scanId: UUID().uuidString.lowercased(),
      kind: kind,
      mealTime: mealTime,
      text: "",
      imageId: "",
      email: currentEmail(),
      accepted: false,
      startedAt: Date(),
      waitingExpired: false
    )
    save(scan)
    beginBackground()
    sendPhoto(scan, image: image, photoType: photoType, attempt: 0, onAccepted: onAccepted, onDone: onDone, onFailed: onFailed)
  }

  func submitText(
    text: String,
    mealTime: Int64,
    onAccepted: @escaping () -> Void,
    onDone: @escaping (String) -> Void,
    onFailed: @escaping (String) -> Void
  ) {
    if hasFoodScan {
      onFailed("busy")
      return
    }
    let scan = Pending(
      scanId: UUID().uuidString.lowercased(),
      kind: .text,
      mealTime: mealTime,
      text: text,
      imageId: "",
      email: currentEmail(),
      accepted: false,
      startedAt: Date(),
      waitingExpired: false
    )
    save(scan)
    beginBackground()
    sendText(scan, attempt: 0, onAccepted: onAccepted, onDone: onDone, onFailed: onFailed)
  }

  func submitTryManual(
    time: Int64,
    imageId: String,
    name: String,
    onDone: @escaping () -> Void,
    onFailed: @escaping () -> Void
  ) {
    if updatingMealTime != nil {
      onFailed()
      return
    }
    let scan = Pending(
      scanId: UUID().uuidString.lowercased(),
      kind: .tryManual,
      mealTime: time,
      text: name,
      imageId: imageId,
      email: currentEmail(),
      accepted: false,
      startedAt: Date(),
      waitingExpired: false
    )
    save(scan)
    sendTryManual(scan, attempt: 0, onDone: onDone, onFailed: onFailed)
  }

  private func sendPhoto(
    _ scan: Pending,
    image: UIImage,
    photoType: String,
    attempt: Int,
    onAccepted: @escaping () -> Void,
    onDone: @escaping () -> Void,
    onFailed: @escaping (String) -> Void
  ) {
    GRPCService().sendPhoto(image: image, photoType: photoType, timestampMillis: scan.mealTime, scanId: scan.scanId) {
      [weak self] result in
      guard let self else { return }
      switch result {
      case .accepted:
        self.markAccepted(scan.scanId)
        DispatchQueue.main.async { onAccepted() }
        self.poll(scan.scanId, checkLimitFirst: false, onDone: { _ in onDone() }, onFailed: onFailed)
      case .finished:
        self.remove(scan.scanId)
        DispatchQueue.main.async { onDone() }
      case .rejected(let code):
        self.remove(scan.scanId)
        DispatchQueue.main.async { onFailed(code) }
      case .network:
        self.recoverSubmit(scan, attempt: attempt, onAccepted: onAccepted) {
          self.sendPhoto(scan, image: image, photoType: photoType, attempt: attempt + 1, onAccepted: onAccepted, onDone: onDone, onFailed: onFailed)
        } onFailed: {
          onFailed("timeout")
        }
      }
    }
  }

  private func sendText(
    _ scan: Pending,
    attempt: Int,
    onAccepted: @escaping () -> Void,
    onDone: @escaping (String) -> Void,
    onFailed: @escaping (String) -> Void
  ) {
    GRPCService().sendFoodText(text: scan.text, timestampMillis: scan.mealTime, scanId: scan.scanId) {
      [weak self] result, dishName in
      guard let self else { return }
      switch result {
      case .accepted:
        self.markAccepted(scan.scanId)
        DispatchQueue.main.async { onAccepted() }
        self.poll(scan.scanId, checkLimitFirst: false, onDone: onDone, onFailed: onFailed)
      case .finished:
        self.remove(scan.scanId)
        DispatchQueue.main.async { onDone(dishName) }
      case .rejected(let code):
        self.remove(scan.scanId)
        DispatchQueue.main.async { onFailed(code) }
      case .network:
        self.recoverSubmit(scan, attempt: attempt, onAccepted: onAccepted) {
          self.sendText(scan, attempt: attempt + 1, onAccepted: onAccepted, onDone: onDone, onFailed: onFailed)
        } onFailed: {
          onFailed("timeout")
        }
      }
    }
  }

  private func sendTryManual(
    _ scan: Pending,
    attempt: Int,
    onDone: @escaping () -> Void,
    onFailed: @escaping () -> Void
  ) {
    let email = scan.email
    let finish: (GRPCService.ScanSubmit) -> Void = { [weak self] result in
      guard let self else { return }
      switch result {
      case .accepted:
        self.markAccepted(scan.scanId)
        self.poll(scan.scanId, checkLimitFirst: false, onDone: { _ in onDone() }, onFailed: { _ in onFailed() })
      case .finished:
        self.remove(scan.scanId)
        DispatchQueue.main.async { onDone() }
      case .rejected:
        self.remove(scan.scanId)
        DispatchQueue.main.async { onFailed() }
      case .network:
        self.recoverSubmit(scan, attempt: attempt, onAccepted: {}) {
          self.sendTryManual(scan, attempt: attempt + 1, onDone: onDone, onFailed: onFailed)
        } onFailed: {
          onFailed()
        }
      }
    }
    if scan.imageId.isEmpty {
      GRPCService().renameFood(time: scan.mealTime, userEmail: email, newName: scan.text, scanId: scan.scanId, completion: finish)
    } else {
      GRPCService().modifyFoodRecord(
        time: scan.mealTime,
        userEmail: email,
        percentage: 100,
        isTryManually: true,
        imageId: scan.imageId,
        manualFoodName: scan.text,
        scanId: scan.scanId,
        scanCompletion: finish
      )
    }
  }

  private func recoverSubmit(
    _ scan: Pending,
    attempt: Int,
    onAccepted: @escaping () -> Void,
    resend: @escaping () -> Void,
    onFailed: @escaping () -> Void
  ) {
    GRPCService().fetchScanStatus(scanId: scan.scanId) { [weak self] status in
      guard let self else { return }
      if status == nil {
        if attempt < 2 {
          resend()
        } else {
          self.remove(scan.scanId)
          DispatchQueue.main.async { onFailed() }
        }
        return
      }
      self.markAccepted(scan.scanId)
      DispatchQueue.main.async { onAccepted() }
      self.poll(scan.scanId, checkLimitFirst: false)
    }
  }

  private func poll(
    _ scanId: String,
    checkLimitFirst: Bool,
    onDone: ((String) -> Void)? = nil,
    onFailed: ((String) -> Void)? = nil
  ) {
    lock.lock()
    if polling.contains(scanId) {
      lock.unlock()
      return
    }
    polling.insert(scanId)
    lock.unlock()

    func step() {
      guard var scan = self.load().first(where: { $0.scanId == scanId }) else {
        self.finishPoll(scanId)
        return
      }
      if scan.email != self.currentEmail() && !scan.email.isEmpty && !self.currentEmail().isEmpty {
        self.finishPoll(scanId)
        return
      }
      GRPCService().fetchScanStatus(scanId: scanId) { status in
        guard let status else {
          DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { step() }
          return
        }
        if status.unknown {
          if scan.accepted {
            self.remove(scanId)
            self.finishPoll(scanId)
            DispatchQueue.main.async { onDone?(scan.text) }
          } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { step() }
          }
          return
        }
        if status.unauthorized {
          self.finishPoll(scanId)
          return
        }
        if status.state == "done" {
          DispatchQueue.main.async {
            // The camera sheet is already closed, so its coordinator may be gone.
            // Finish from the saved scan, not from that callback.
            if scan.kind == .food || scan.kind == .weight {
              self.finishOnScreen(scan, dishName: status.dishName, failed: nil)
            } else {
              onDone?(status.dishName)
            }
          }
          self.remove(scanId)
          self.finishPoll(scanId)
          return
        }
        if status.state == "failed" {
          self.remove(scanId)
          self.finishPoll(scanId)
          DispatchQueue.main.async {
            if scan.kind == .food || scan.kind == .weight {
              self.finishOnScreen(scan, dishName: "", failed: status.errorCode)
            } else {
              onFailed?(status.errorCode)
            }
          }
          return
        }
        let limit: TimeInterval = scan.kind == .text ? 70 : (scan.kind == .tryManual ? 45 : 30)
        if !checkLimitFirst || scan.accepted {
          if Date().timeIntervalSince(scan.startedAt) > limit && !scan.waitingExpired {
            scan.waitingExpired = true
            self.save(scan)
            if scan.kind != .tryManual {
              self.remove(scanId)
            }
            self.finishPoll(scanId)
            DispatchQueue.main.async {
              if scan.kind == .food || scan.kind == .weight {
                self.finishOnScreen(scan, dishName: "", failed: "timeout")
              } else {
                onFailed?("timeout")
              }
            }
            return
          }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { step() }
      }
    }
    step()
  }

  private func finishOnScreen(_ scan: Pending, dishName: String, failed: String?) {
    if let failed {
      if scan.kind == .food {
        _ = ImageStorageService.shared.deleteTemporaryImage(forTime: scan.mealTime)
      }
      Self.presentFailure(code: failed, weight: scan.kind == .weight)
      NotificationCenter.default.post(name: NSNotification.Name("FoodScanFailed"), object: nil)
      return
    }
    if scan.kind == .food {
      ProductStorageService.shared.fetchAndProcessProducts(tempImageTime: scan.mealTime) { _, _, _, _, _, _ in
        DispatchQueue.main.async {
          NotificationCenter.default.post(
            name: NSNotification.Name("FoodScanFinished"),
            object: nil,
            userInfo: ["kind": scan.kind.rawValue, "mealTime": scan.mealTime, "dishName": dishName]
          )
        }
      }
      return
    }
    NotificationCenter.default.post(
      name: NSNotification.Name("FoodScanFinished"),
      object: nil,
      userInfo: ["kind": scan.kind.rawValue, "mealTime": scan.mealTime, "dishName": dishName]
    )
  }

  private func finishPoll(_ scanId: String) {
    lock.lock()
    polling.remove(scanId)
    lock.unlock()
    endBackgroundIfIdle()
  }

  private func markAccepted(_ scanId: String) {
    guard var scan = load().first(where: { $0.scanId == scanId }) else { return }
    scan.accepted = true
    scan.startedAt = Date()
    save(scan)
  }

  private func dropExpired() {
    let email = currentEmail()
    let kept = load().filter { scan in
      let fresh = Date().timeIntervalSince(scan.startedAt) < 24 * 60 * 60
      let sameAccount = email.isEmpty || scan.email.isEmpty || scan.email == email
      if !fresh || !sameAccount {
        if scan.kind == .food {
          _ = ImageStorageService.shared.deleteTemporaryImage(forTime: scan.mealTime)
        }
        return false
      }
      return true
    }
    store(kept)
  }

  private func currentEmail() -> String {
    UserDefaults.standard.string(forKey: "user_email") ?? ""
  }

  private func load() -> [Pending] {
    guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return [] }
    return (try? JSONDecoder().decode([Pending].self, from: data)) ?? []
  }

  private func save(_ scan: Pending) {
    var all = load().filter { $0.scanId != scan.scanId }
    all.append(scan)
    store(all)
  }

  private func remove(_ scanId: String) {
    store(load().filter { $0.scanId != scanId })
  }

  private func store(_ scans: [Pending]) {
    if let data = try? JSONEncoder().encode(scans) {
      UserDefaults.standard.set(data, forKey: defaultsKey)
    }
  }

  private func beginBackground() {
    DispatchQueue.main.async {
      guard self.backgroundTask == .invalid else { return }
      self.backgroundTask = UIApplication.shared.beginBackgroundTask {
        self.endBackgroundIfIdle(force: true)
      }
    }
  }

  private func endBackgroundIfIdle(force: Bool = false) {
    DispatchQueue.main.async {
      if !force && !self.load().isEmpty { return }
      guard self.backgroundTask != .invalid else { return }
      UIApplication.shared.endBackgroundTask(self.backgroundTask)
      self.backgroundTask = .invalid
    }
  }
}
