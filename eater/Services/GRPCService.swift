import Foundation
import SwiftProtobuf
import UIKit

struct DayFoodScore {
  var hasScore: Bool
  var score: Int
  var dishTime: Int64
}

struct FoodScoreExplanation {
  var text: String
  var basisDishTime: Int64
}

enum StatisticsRangeFetchResult {
  case days([DailyStatistics])
  /// Token missing, bad, or expired. JSON body, not proto. Re-auth; do not fan out.
  case unauthorized
  /// Transport error or 5xx after one retry. Show sorry; do not fan out.
  case failed
}

class GRPCService {
  /// Transport retries only. Write POSTs pass `retriesLeft: 0` so a timeout cannot duplicate them.
  private let maxRetries = 2
  private let baseDelay: TimeInterval = 0.8

  internal func createRequest(endpoint: String, httpMethod: String, body: Data? = nil, timeout: TimeInterval? = nil) -> URLRequest?
  {
    var baseURL = AppEnvironment.baseURL
    if endpoint.hasPrefix("autocomplete/") {
      baseURL = AppEnvironment.autocompleteBaseURL
    }

    guard let url = URL(string: "\(baseURL)/\(endpoint)") else {
      return nil
    }

    var request = URLRequest(url: url)
    request.httpMethod = httpMethod
    request.httpBody = body
    
    // Set timeout if provided (for faster app startup on slow networks), otherwise default to 45 seconds
    request.timeoutInterval = timeout ?? 45

    if let token = KeychainHelper.shared.read("auth_token") {
      request.addValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    return request
  }

  internal func sendRequest(
    request: URLRequest, retriesLeft: Int,
    completion: @escaping (Data?, URLResponse?, Error?) -> Void
  ) {
    let task = URLSession.shared.dataTask(with: request) { data, response, error in
      if let error = error {
        if retriesLeft > 0 {
          let attempt = self.maxRetries - retriesLeft
          let delay = self.baseDelay * pow(2, Double(max(0, attempt))) + TimeInterval.random(in: 0...0.4)
          DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            self.sendRequest(request: request, retriesLeft: retriesLeft - 1, completion: completion)
          }
        } else {
          completion(nil, nil, error)
        }
      } else {
        if let httpResponse = response as? HTTPURLResponse {
          // Check for token update from backend
          if let newToken = httpResponse.value(forHTTPHeaderField: "Authorization") {
            let tokenString = newToken.replacingOccurrences(of: "Bearer ", with: "")
            KeychainHelper.shared.save(tokenString, for: "auth_token")
          } else if let newToken = httpResponse.value(forHTTPHeaderField: "x-new-token") {
            KeychainHelper.shared.save(newToken, for: "auth_token")
          }
          
          // Do not ForceLogout on 401. On DEV a single failed eater_get_today
          // was wiping nickname / name / photo from UserDefaults.
        }
        completion(data, response, error)
      }
    }
    task.resume()
  }

  /// products, eaten (`total_calories`), weight, success, saved limit (`calories_total`), left (`calories_left`).
  func fetchProducts(completion: @escaping ([Product], Int, Float, Bool, Int, Int) -> Void) {
    // Use 5-second timeout for initial load to speed up app startup
    guard let request = createRequest(endpoint: "eater_get_today", httpMethod: "GET", timeout: 5.0) else {
      completion([], 0, 0, false, 0, 0)
      return
    }

    sendRequest(request: request, retriesLeft: 0) { data, _, error in
      if error != nil {
        completion([], 0, 0, false, 0, 0)
        return
      }

      guard let data = data else {
        completion([], 0, 0, false, 0, 0)
        return
      }

      do {
        let todayFood = try TodayFood(serializedBytes: data)
        let products = todayFood.dishesToday.map { dish in
          Product(
            time: dish.time,
            name: dish.dishName,
            calories: Int(dish.estimatedAvgCalories),
            weight: Int(dish.totalAvgWeight),
            ingredients: dish.ingredients,
            healthRating: Int(dish.healthRating),
            imageId: dish.imageID,
            proteins: dish.contains.proteins,
            fats: dish.contains.fats,
            carbohydrates: dish.contains.carbohydrates,
            sugar: dish.contains.sugar,
            fiber: dish.contains.fiber,
            saturatedFat: dish.contains.saturatedFat,
            sodiumMg: dish.contains.sodiumMg,
            nutrientsEdited: dish.nutrientsEdited,
            alternativeNames: dish.alternativeNames
          )
        }
        let eaten = Int(todayFood.totalForDay.totalCalories)
        let caloriesTotal = Int(todayFood.totalForDay.caloriesTotal)
        let caloriesLeft = Int(todayFood.totalForDay.caloriesLeft)
        let persohWeight = Float(todayFood.personWeight)

        completion(products, eaten, persohWeight, true, caloriesTotal, caloriesLeft)
      } catch {
        completion([], 0, 0, false, 0, 0)
      }
    }
  }

  enum ScanSubmit {
    case accepted
    case finished
    case rejected(String)
    case network
  }

  struct ScanStatus {
    var state: String
    var errorCode: String
    var dishName: String
    var unknown: Bool
    var unauthorized: Bool
  }

  func fetchScanStatus(scanId: String, completion: @escaping (ScanStatus?) -> Void) {
    guard var request = createRequest(
      endpoint: "scan_status?scan_id=\(scanId)", httpMethod: "GET", timeout: 5)
    else {
      completion(nil)
      return
    }
    sendRequest(request: request, retriesLeft: 0) { data, response, error in
      if error != nil {
        completion(nil)
        return
      }
      guard let http = response as? HTTPURLResponse else {
        completion(nil)
        return
      }
      if http.statusCode == 401 {
        completion(ScanStatus(state: "", errorCode: "", dishName: "", unknown: false, unauthorized: true))
        return
      }
      if http.statusCode == 404 {
        completion(ScanStatus(state: "unknown", errorCode: "", dishName: "", unknown: true, unauthorized: false))
        return
      }
      guard http.statusCode == 200, let data = data,
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else {
        completion(nil)
        return
      }
      completion(
        ScanStatus(
          state: json["status"] as? String ?? "",
          errorCode: json["error_code"] as? String ?? "",
          dishName: json["dish_name"] as? String ?? "",
          unknown: false,
          unauthorized: false
        ))
    }
  }

  func sendPhoto(
    image: UIImage, photoType: String, timestampMillis: Int64? = nil,
    completion: @escaping (Bool) -> Void
  ) {
    sendPhoto(image: image, photoType: photoType, timestampMillis: timestampMillis, scanId: nil) { result in
      switch result {
      case .finished, .accepted:
        completion(true)
      case .rejected, .network:
        completion(false)
      }
    }
  }

  func sendPhoto(
    image: UIImage, photoType: String, timestampMillis: Int64? = nil, scanId: String?,
    submit: @escaping (ScanSubmit) -> Void
  ) {
    let uploadImage = image.downscaledForUpload()
    guard let imageData = uploadImage.jpegData(compressionQuality: 0.8) else {
      submit(.network)
      return
    }

    let timestamp: String
    if let timestampMillis = timestampMillis {
      // Convert millis to Date and then to ISO8601 string to ensure backend parses it correctly
      // as it handles ISO8601 natively for 'now' cases.
      let date = Date(timeIntervalSince1970: TimeInterval(timestampMillis) / 1000)
      timestamp = ISO8601DateFormatter().string(from: date)
    } else {
      timestamp = ISO8601DateFormatter().string(from: Date())
    }

    var photoMessage = Eater_PhotoMessage()
    photoMessage.time = timestamp
    photoMessage.photoData = imageData
    photoMessage.photoType = photoType

    do {
      let serializedData = try photoMessage.serializedData()
      guard
        var request = createRequest(
          endpoint: "eater_receive_photo", httpMethod: "POST", body: serializedData, timeout: 30.0)
      else {
        submit(.network)
        return
      }
      request.addValue("application/protobuf", forHTTPHeaderField: "Content-Type")
      if let scanId = scanId {
        request.addValue(scanId, forHTTPHeaderField: "X-Scan-Id")
      }

      sendRequest(request: request, retriesLeft: 0) { data, response, error in
        if error != nil {
          if scanId == nil {
            DispatchQueue.main.async {
              if photoType == "weight_prompt" {
                AlertHelper.showAlert(
                  title: loc("error.network.title", "Connection Error"),
                  message: loc("error.network.generic", "We are sorry. Network connection. Please try later.")
                )
              } else {
                AlertHelper.showAlert(
                  title: loc("error.network.title", "Connection Error"),
                  message: loc("error.network.food_timeout", "We are sorry. Network connection. Please try later. And eat healthy food!")
                )
              }
            }
          }
          submit(.network)
          return
        }

        if let response = response as? HTTPURLResponse {
          if response.statusCode == 202 {
            submit(.accepted)
            return
          }

          if response.statusCode >= 200, response.statusCode < 300 {
            // Success case - but still check for error messages in response body
            if let data = data, let confirmationText = String(data: data, encoding: .utf8) {
              let lowerText = confirmationText.lowercased()
              if lowerText.contains("error") || lowerText.contains("not a")
                || lowerText.contains("invalid")
              {
                if scanId == nil {
                  DispatchQueue.main.async {
                    if photoType == "weight_prompt" {
                      AlertHelper.showAlert(
                        title: loc("error.scale.title", "Scale Not Recognized"),
                        message: loc(
                          "error.scale.msg",
                          "We couldn't read your weight scale. Please make sure:\n• The scale display shows a clear number\n• The lighting is good\n• The scale is on a flat surface\n• Take the photo straight on"
                        ))
                    } else {
                      AlertHelper.showAlert(
                        title: loc("error.food.title", "Food Not Recognized"),
                        message: loc(
                          "error.food.msg",
                          "We couldn't identify the food in your photo. Please try taking another photo with better lighting and make sure the food is clearly visible."
                        ))
                    }
                  }
                }
                submit(.rejected("not_food"))
              } else {
                submit(.finished)
              }
            } else {
              submit(.finished)
            }
          } else {
            if Self.presentDailyLimitIfNeeded(data: data, statusCode: response.statusCode) {
              submit(.rejected("daily_limit"))
              return
            }
            if scanId == nil {
              DispatchQueue.main.async {
                if photoType == "weight_prompt" {
                  AlertHelper.showAlert(
                    title: loc("error.scale.title", "Scale Not Recognized"),
                    message: loc(
                      "error.scale.msg",
                      "We couldn't read your weight scale. Please make sure:\n• The scale display shows a clear number\n• The lighting is good\n• The scale is on a flat surface\n• Take the photo straight on"
                    ))
                } else {
                  AlertHelper.showAlert(
                    title: loc("error.food.title", "Food Not Recognized"),
                    message: loc(
                      "error.food.msg",
                      "We couldn't identify the food in your photo. Please try taking another photo with better lighting and make sure the food is clearly visible."
                    ))
                }
              }
            }
            submit(.rejected("not_food"))
          }
        }
      }

    } catch {
      submit(.network)
    }
  }

  /// Completes with success and the dish name the server saved ("" when the server does not send it).
  func sendFoodText(
    text: String, timestampMillis: Int64? = nil, completion finish: @escaping (Bool, String) -> Void
  ) {
    sendFoodText(text: text, timestampMillis: timestampMillis, scanId: nil) { result, dishName in
      switch result {
      case .finished, .accepted:
        finish(true, dishName)
      case .rejected, .network:
        finish(false, "")
      }
    }
  }

  func sendFoodText(
    text: String, timestampMillis: Int64? = nil, scanId: String?,
    submit finish: @escaping (ScanSubmit, String) -> Void
  ) {
    let timestamp: String
    if let timestampMillis = timestampMillis {
      let date = Date(timeIntervalSince1970: TimeInterval(timestampMillis) / 1000)
      timestamp = ISO8601DateFormatter().string(from: date)
    } else {
      timestamp = ISO8601DateFormatter().string(from: Date())
    }

    var foodText = Eater_FoodTextMessage()
    foodText.time = timestamp
    foodText.text = text

    do {
      let serializedData = try foodText.serializedData()
      guard
        var request = createRequest(
          endpoint: "eater_receive_text", httpMethod: "POST", body: serializedData, timeout: 70.0)
      else {
        finish(.network, "")
        return
      }
      request.addValue("application/protobuf", forHTTPHeaderField: "Content-Type")
      if let scanId = scanId {
        request.addValue(scanId, forHTTPHeaderField: "X-Scan-Id")
      }

      sendRequest(request: request, retriesLeft: 0) { data, response, error in
        if error != nil {
          if scanId == nil {
            DispatchQueue.main.async {
              AlertHelper.showAlert(
                title: loc("error.network.title", "Connection Error"),
                message: loc(
                  "error.network.food_timeout",
                  "We are sorry. Network connection. Please try later. And eat healthy food!")
              )
            }
          }
          finish(.network, "")
          return
        }

        guard let http = response as? HTTPURLResponse else {
          finish(.network, "")
          return
        }

        if http.statusCode == 202 {
          finish(.accepted, "")
          return
        }

        if !(200..<300).contains(http.statusCode),
          Self.presentDailyLimitIfNeeded(data: data, statusCode: http.statusCode)
        {
          finish(.rejected("daily_limit"), "")
          return
        }

        // A 200 body is a FoodTextResponse, including failures. Never treat 200 alone as done.
        if let data = data, let parsed = try? Eater_FoodTextResponse(serializedBytes: data) {
          if parsed.success {
            finish(.finished, parsed.dishName)
            return
          }
          if scanId == nil {
            DispatchQueue.main.async {
              Self.presentFoodTextError(parsed)
            }
          }
          finish(.rejected(parsed.errorCode), "")
          return
        }

        if scanId == nil {
          DispatchQueue.main.async {
            AlertHelper.showAlert(
              title: loc("error.network.title", "Connection Error"),
              message: loc(
                "error.network.food_timeout",
                "We are sorry. Network connection. Please try later. And eat healthy food!")
            )
          }
        }
        finish(.network, "")
      }
    } catch {
      finish(.network, "")
    }
  }

  func deleteFood(time: Int64, completion: @escaping (Bool) -> Void) {
    var deleteFoodRequest = Eater_DeleteFoodRequest()
    deleteFoodRequest.time = time

    do {
      let requestBody = try deleteFoodRequest.serializedData()

      guard
        var request = createRequest(endpoint: "delete_food", httpMethod: "POST", body: requestBody)
      else {
        completion(false)
        return
      }
      request.addValue("application/protobuf", forHTTPHeaderField: "Content-Type")

      sendRequest(request: request, retriesLeft: 0) { data, response, error in
        if error != nil {
          completion(false)
          return
        }

        if let response = response as? HTTPURLResponse {
          if response.statusCode == 200, let data = data {
            do {
              let deleteFoodResponse = try Eater_DeleteFoodResponse(serializedBytes: data)
              completion(deleteFoodResponse.success)
            } catch {
              completion(false)
            }
          } else {
            completion(false)
          }
        }
      }
    } catch {
      completion(false)
    }
  }

  func getRecommendation(days: Int32, languageCode: String, completion: @escaping (String) -> Void) {
    var recommendationRequest = Eater_RecommendationRequest()
    recommendationRequest.days = days
    recommendationRequest.languageCode = languageCode

    do {
      let requestBody = try recommendationRequest.serializedData()

      guard
        var request = createRequest(
          endpoint: "get_recommendation", httpMethod: "POST", body: requestBody)
      else {
        DispatchQueue.main.async { completion("") }
        return
      }
      request.addValue("application/protobuf", forHTTPHeaderField: "Content-Type")

      sendRequest(request: request, retriesLeft: maxRetries) { data, response, error in
        let finish: (String) -> Void = { text in
          DispatchQueue.main.async { completion(text) }
        }
        if error != nil {
          finish("")
          return
        }
        guard let http = response as? HTTPURLResponse else {
          finish("")
          return
        }
        if Self.presentDailyLimitIfNeeded(data: data, statusCode: http.statusCode) {
          finish("")
          return
        }
        guard http.statusCode == 200, let data = data else {
          finish("")
          return
        }
        do {
          let recommendationResponse = try Eater_RecommendationResponse(serializedBytes: data)
          finish(recommendationResponse.recommendation)
        } catch {
          finish("")
        }
      }
    } catch {
      DispatchQueue.main.async { completion("") }
    }
  }

  func getFoodScore(userName: String, day: String, completion: @escaping (DayFoodScore?) -> Void) {
    var scoreRequest = Eater_FoodScoreRequest()
    scoreRequest.userName = userName
    scoreRequest.day = day

    let finish: (DayFoodScore?) -> Void = { result in
      DispatchQueue.main.async { completion(result) }
    }

    do {
      let requestBody = try scoreRequest.serializedData()
      guard
        var request = createRequest(
          endpoint: "get_food_score", httpMethod: "POST", body: requestBody)
      else {
        finish(nil)
        return
      }
      request.addValue("application/protobuf", forHTTPHeaderField: "Content-Type")

      sendRequest(request: request, retriesLeft: maxRetries) { data, response, error in
        if error != nil {
          finish(nil)
          return
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, let data = data else {
          finish(nil)
          return
        }
        do {
          let decoded = try Eater_FoodScoreResponse(serializedBytes: data)
          finish(
            DayFoodScore(
              hasScore: decoded.hasScore_p,
              score: Int(decoded.score),
              dishTime: decoded.dishTime
            )
          )
        } catch {
          finish(nil)
        }
      }
    } catch {
      finish(nil)
    }
  }

  func explainFoodScore(
    userName: String,
    day: String,
    languageCode: String,
    dishTime: Int64,
    completion: @escaping (FoodScoreExplanation?) -> Void
  ) {
    var explainRequest = Eater_ExplainFoodScoreRequest()
    explainRequest.userName = userName
    explainRequest.day = day
    explainRequest.languageCode = languageCode
    explainRequest.dishTime = dishTime

    let finish: (FoodScoreExplanation?) -> Void = { result in
      DispatchQueue.main.async { completion(result) }
    }

    do {
      let requestBody = try explainRequest.serializedData()
      guard
        var request = createRequest(
          endpoint: "explain_food_score", httpMethod: "POST", body: requestBody)
      else {
        finish(nil)
        return
      }
      request.addValue("application/protobuf", forHTTPHeaderField: "Content-Type")

      sendRequest(request: request, retriesLeft: 0) { data, response, error in
        if error != nil {
          finish(nil)
          return
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, let data = data else {
          finish(nil)
          return
        }
        do {
          let decoded = try Eater_ExplainFoodScoreResponse(serializedBytes: data)
          let text = decoded.explanation.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !text.isEmpty else {
            finish(nil)
            return
          }
          finish(FoodScoreExplanation(text: text, basisDishTime: decoded.basisDishTime))
        } catch {
          finish(nil)
        }
      }
    } catch {
      finish(nil)
    }
  }

  func deleteUser(email: String, completion: @escaping (Bool) -> Void) {
    var deleteUserRequest = Eater_DeleteUserRequest()
    deleteUserRequest.email = email

    do {
      let requestBody = try deleteUserRequest.serializedData()

      guard
        var request = createRequest(endpoint: "delete_user", httpMethod: "POST", body: requestBody)
      else {
        completion(false)
        return
      }
      request.addValue("application/protobuf", forHTTPHeaderField: "Content-Type")

      sendRequest(request: request, retriesLeft: 0) { data, response, error in
        if error != nil {
          completion(false)
          return
        }

        if let response = response as? HTTPURLResponse {
          if response.statusCode == 200, let data = data {
            do {
              let deleteUserResponse = try Eater_DeleteUserResponse(serializedBytes: data)
              completion(deleteUserResponse.success)
            } catch {
              completion(false)
            }
          } else {
            completion(false)
          }
        }
      }
    } catch {
      completion(false)
    }
  }

  func modifyFoodRecord(
    time: Int64,
    userEmail: String,
    percentage: Int32,
    isTryManually: Bool = false,
    imageId: String = "",
    addedSugarTsp: Float = 0,
    manualFoodName: String = "",
    completion: @escaping (Bool) -> Void
  ) {
    modifyFoodRecord(
      time: time, userEmail: userEmail, percentage: percentage, isTryManually: isTryManually,
      imageId: imageId, addedSugarTsp: addedSugarTsp, manualFoodName: manualFoodName, scanId: nil
    ) { result in
      switch result {
      case .finished, .accepted:
        completion(true)
      case .rejected, .network:
        completion(false)
      }
    }
  }

  func modifyFoodRecord(
    time: Int64,
    userEmail: String,
    percentage: Int32,
    isTryManually: Bool = false,
    imageId: String = "",
    addedSugarTsp: Float = 0,
    manualFoodName: String = "",
    scanId: String?,
    scanCompletion completion: @escaping (ScanSubmit) -> Void
  ) {
    var modifyFoodRequest = Eater_ModifyFoodRecordRequest()
    modifyFoodRequest.time = time
    modifyFoodRequest.userEmail = userEmail
    modifyFoodRequest.percentage = percentage
    modifyFoodRequest.isTryManually = isTryManually
    modifyFoodRequest.imageID = imageId
    modifyFoodRequest.addedSugarTsp = addedSugarTsp
    modifyFoodRequest.manualFoodName = manualFoodName

    do {
      let requestBody = try modifyFoodRequest.serializedData()

      guard
        var request = createRequest(
          endpoint: "modify_food_record", httpMethod: "POST", body: requestBody)
      else {
        completion(.network)
        return
      }
      request.addValue("application/protobuf", forHTTPHeaderField: "Content-Type")
      if let scanId = scanId {
        request.addValue(scanId, forHTTPHeaderField: "X-Scan-Id")
      }

      sendRequest(request: request, retriesLeft: 0) { data, response, error in
        if error != nil {
          completion(.network)
          return
        }

        if let response = response as? HTTPURLResponse {
          if response.statusCode == 202 {
            completion(.accepted)
            return
          }
          if response.statusCode == 200, let data = data {
            do {
              let modifyFoodResponse = try Eater_ModifyFoodRecordResponse(serializedBytes: data)
              completion(modifyFoodResponse.success ? .finished : .rejected("model_error"))
            } catch {
              completion(.network)
            }
          } else {
            completion(.rejected("model_error"))
          }
        }
      }
    } catch {
      completion(.network)
    }
  }

  /// Save a manual nutrient correction. Percentage stays 100 and no other edit is sent.
  /// One attempt only: HTTP 400 or `success = false` is a failed save.
  func modifyNutrients(
    time: Int64,
    userEmail: String,
    values: NutrientValues,
    completion: @escaping (Bool) -> Void
  ) {
    var modifyFoodRequest = Eater_ModifyFoodRecordRequest()
    modifyFoodRequest.time = time
    modifyFoodRequest.userEmail = userEmail
    modifyFoodRequest.percentage = 100
    var override = Eater_NutrientOverride()
    override.proteins = values.proteins
    override.fats = values.fats
    override.carbohydrates = values.carbohydrates
    override.sugar = values.sugar
    override.fiber = values.fiber
    override.saturatedFat = values.saturatedFat
    override.sodiumMg = values.sodiumMg
    modifyFoodRequest.nutrientOverride = override

    do {
      let requestBody = try modifyFoodRequest.serializedData()

      guard
        var request = createRequest(
          endpoint: "modify_food_record", httpMethod: "POST", body: requestBody)
      else {
        completion(false)
        return
      }
      request.addValue("application/protobuf", forHTTPHeaderField: "Content-Type")

      sendRequest(request: request, retriesLeft: 0) { data, response, error in
        if error != nil {
          completion(false)
          return
        }

        if let response = response as? HTTPURLResponse {
          if response.statusCode == 200, let data = data {
            do {
              let modifyFoodResponse = try Eater_ModifyFoodRecordResponse(serializedBytes: data)
              completion(modifyFoodResponse.success)
            } catch {
              completion(false)
            }
          } else {
            completion(false)
          }
        } else {
          completion(false)
        }
      }
    } catch {
      completion(false)
    }
  }

  /// Asks the backend to re-analyze the already-uploaded photo and suggest a
  /// short list of alternate dish names (for when the LLM misidentified the food).
  func suggestDishNames(
    imageId: String,
    currentName: String,
    languageCode: String,
    completion: @escaping ([String]) -> Void
  ) {
    guard !imageId.isEmpty else {
      completion([])
      return
    }

    let payload: [String: Any] = [
      "image_id": imageId,
      "current_name": currentName,
      "language_code": languageCode,
    ]

    guard let body = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
      completion([])
      return
    }

    guard var request = createRequest(
      endpoint: "suggest_dish_names", httpMethod: "POST", body: body, timeout: 20)
    else {
      completion([])
      return
    }
    request.addValue("application/json", forHTTPHeaderField: "Content-Type")

    sendRequest(request: request, retriesLeft: 0) { data, response, error in
      guard error == nil,
        let response = response as? HTTPURLResponse,
        response.statusCode >= 200, response.statusCode < 300,
        let data = data,
        let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
        let suggestions = json["suggestions"] as? [String]
      else {
        completion([])
        return
      }
      completion(suggestions)
    }
  }

  /// JSON endpoint to rename a food item manually, without re-triggering AI analysis.
  func renameFood(
    time: Int64,
    userEmail: String,
    newName: String,
    completion: @escaping (Bool) -> Void
  ) {
    renameFood(time: time, userEmail: userEmail, newName: newName, scanId: nil) { result in
      switch result {
      case .finished, .accepted:
        completion(true)
      case .rejected, .network:
        completion(false)
      }
    }
  }

  func renameFood(
    time: Int64,
    userEmail: String,
    newName: String,
    scanId: String?,
    completion: @escaping (ScanSubmit) -> Void
  ) {
    let payload: [String: Any] = [
      "time": time,
      "user_email": userEmail,
      "manual_food_name": newName,
    ]

    guard let body = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
      completion(.network)
      return
    }

    guard var request = createRequest(
      endpoint: "modify_food_manual", httpMethod: "POST", body: body)
    else {
      completion(.network)
      return
    }
    request.addValue("application/json", forHTTPHeaderField: "Content-Type")
    if let scanId = scanId {
      request.addValue(scanId, forHTTPHeaderField: "X-Scan-Id")
    }

    // A scan ID makes a retry safe. Without one, keep the old retry behaviour.
    sendRequest(request: request, retriesLeft: scanId == nil ? maxRetries : 0) { data, response, error in
      if error != nil {
        completion(.network)
        return
      }

      if let response = response as? HTTPURLResponse {
        if response.statusCode == 202 {
          completion(.accepted)
          return
        }
        if response.statusCode >= 200 && response.statusCode < 300 {
          if let data = data,
            let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [
              String: Any
            ],
            let success = json["success"] as? Bool
          {
            completion(success ? .finished : .rejected("model_error"))
          } else {
            completion(.finished)
          }
        } else {
          completion(.rejected("model_error"))
        }
      } else {
        completion(.network)
      }
    }
  }

  /// Same calorie fields as `fetchProducts`: eaten, then `calories_total`, then `calories_left`.
  func fetchCustomDateFood(date: String, completion: @escaping ([Product], Int, Float, Bool, Int, Int) -> Void) {
    var customDateRequest = Eater_CustomDateFoodRequest()
    customDateRequest.date = date

    do {
      let requestBody = try customDateRequest.serializedData()

      guard
        var request = createRequest(
          endpoint: "get_food_custom_date", httpMethod: "POST", body: requestBody)
      else {
        completion([], 0, 0, false, 0, 0)
        return
      }
      request.addValue("application/protobuf", forHTTPHeaderField: "Content-Type")

      sendRequest(request: request, retriesLeft: maxRetries) { data, _, error in
        if error != nil {
          completion([], 0, 0, false, 0, 0)
          return
        }

        guard let data = data else {
          completion([], 0, 0, false, 0, 0)
          return
        }

        do {
          let customDateFood = try Eater_CustomDateFoodResponse(serializedBytes: data)
          let products = customDateFood.dishesForDate.map { dish in
            Product(
              time: dish.time,
              name: dish.dishName,
              calories: Int(dish.estimatedAvgCalories),
              weight: Int(dish.totalAvgWeight),
              ingredients: dish.ingredients,
              healthRating: Int(dish.healthRating),
              imageId: dish.imageID,
              proteins: dish.contains.proteins,
              fats: dish.contains.fats,
              carbohydrates: dish.contains.carbohydrates,
              sugar: dish.contains.sugar,
              fiber: dish.contains.fiber,
              saturatedFat: dish.contains.saturatedFat,
              sodiumMg: dish.contains.sodiumMg,
              nutrientsEdited: dish.nutrientsEdited,
              alternativeNames: dish.alternativeNames
            )
          }
          let eaten = Int(customDateFood.totalForDay.totalCalories)
          let caloriesTotal = Int(customDateFood.totalForDay.caloriesTotal)
          let caloriesLeft = Int(customDateFood.totalForDay.caloriesLeft)
          let personWeight = Float(customDateFood.personWeight)

          completion(products, eaten, personWeight, true, caloriesTotal, caloriesLeft)
        } catch {
          completion([], 0, 0, false, 0, 0)
        }
      }
    } catch {
      completion([], 0, 0, false, 0, 0)
    }
  }

  func fetchStatisticsData(date: String, completion: @escaping (DailyStatistics?) -> Void) {
    var customDateRequest = Eater_CustomDateFoodRequest()
    customDateRequest.date = date

    do {
      let requestBody = try customDateRequest.serializedData()

      guard
        var request = createRequest(
          endpoint: "get_food_custom_date", httpMethod: "POST", body: requestBody)
      else {
        completion(nil)
        return
      }
      request.addValue("application/protobuf", forHTTPHeaderField: "Content-Type")

      sendRequest(request: request, retriesLeft: maxRetries) { data, _, error in
        if error != nil {
          completion(nil)
          return
        }

        guard let data = data else {
          completion(nil)
          return
        }

        do {
          let customDateFood = try Eater_CustomDateFoodResponse(serializedBytes: data)

          let dateFormatter = DateFormatter()
          dateFormatter.dateFormat = "dd-MM-yyyy"
          let parsedDate = dateFormatter.date(from: date) ?? Date()

          let totalCalories = Int(customDateFood.totalForDay.totalCalories)
          let totalWeight = Int(customDateFood.totalForDay.totalAvgWeight)
          let numberOfMeals = customDateFood.dishesForDate.count
          let personWeight = customDateFood.personWeight
          let proteins = customDateFood.totalForDay.contains.proteins
          let fats = customDateFood.totalForDay.contains.fats
          let carbs = customDateFood.totalForDay.contains.carbohydrates

          let hasActualData =
            numberOfMeals > 0 || (totalCalories > 0 && (proteins > 0 || fats > 0 || carbs > 0))

          let dailyStats = DailyStatistics(
            date: parsedDate,
            dateString: date,
            totalCalories: totalCalories,
            totalFoodWeight: totalWeight,
            personWeight: personWeight,
            proteins: proteins,
            fats: fats,
            carbohydrates: carbs,
            sugar: customDateFood.totalForDay.contains.sugar,
            numberOfMeals: numberOfMeals,
            hasData: hasActualData,
            averageHealthScore: DailyStatistics.averageHealthScore(
              from: customDateFood.dishesForDate.map { Int($0.healthRating) })
          )

          completion(dailyStats)
        } catch {
          completion(nil)
        }
      }
    } catch {
      completion(nil)
    }
  }

  func sendManualWeight(weight: Float, userEmail: String, completion: @escaping (Bool) -> Void) {
    var manualWeightRequest = Eater_ManualWeightRequest()
    manualWeightRequest.weight = weight
    manualWeightRequest.userEmail = userEmail

    do {
      let requestBody = try manualWeightRequest.serializedData()

      guard
        var request = createRequest(
          endpoint: "manual_weight", httpMethod: "POST", body: requestBody)
      else {
        completion(false)
        return
      }
      request.addValue("application/protobuf", forHTTPHeaderField: "Content-Type")

      sendRequest(request: request, retriesLeft: 0) { data, response, error in
        if error != nil {
          completion(false)
          return
        }

        if let response = response as? HTTPURLResponse {
          if response.statusCode == 200, let data = data {
            do {
              let manualWeightResponse = try Eater_ManualWeightResponse(serializedBytes: data)
              completion(manualWeightResponse.success)
            } catch {
              completion(false)
            }
          } else {
            completion(false)
          }
        }
      }
    } catch {
      completion(false)
    }
  }

  func fetchTodayStatistics(completion: @escaping (DailyStatistics?) -> Void) {
    guard let request = createRequest(endpoint: "eater_get_today", httpMethod: "GET") else {
      completion(nil)
      return
    }

    sendRequest(request: request, retriesLeft: maxRetries) { data, _, error in
      if error != nil {
        completion(nil)
        return
      }

      guard let data = data else {
        completion(nil)
        return
      }

      do {
        let todayFood = try TodayFood(serializedBytes: data)

        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "dd-MM-yyyy"
        let todayString = dateFormatter.string(from: Date())

        let totalCalories = Int(todayFood.totalForDay.totalCalories)
        let totalWeight = Int(todayFood.totalForDay.totalAvgWeight)
        let numberOfMeals = todayFood.dishesToday.count
        let personWeight = todayFood.personWeight
        let proteins = todayFood.totalForDay.contains.proteins
        let fats = todayFood.totalForDay.contains.fats
        let carbs = todayFood.totalForDay.contains.carbohydrates
        let sugar = todayFood.totalForDay.contains.sugar

        let hasActualData =
          numberOfMeals > 0 || (totalCalories > 0 && (proteins > 0 || fats > 0 || carbs > 0))

        let dailyStats = DailyStatistics(
          date: Date(),
          dateString: todayString,
          totalCalories: totalCalories,
          totalFoodWeight: totalWeight,
          personWeight: personWeight,
          proteins: proteins,
          fats: fats,
          carbohydrates: carbs,
          sugar: sugar,
          numberOfMeals: numberOfMeals,
          hasData: hasActualData,
          averageHealthScore: DailyStatistics.averageHealthScore(
            from: todayFood.dishesToday.map { Int($0.healthRating) })
        )

        completion(dailyStats)
      } catch {
        completion(nil)
      }
    }
  }

  func submitFeedback(
    time: String, userEmail: String, feedback: String, completion: @escaping (Bool) -> Void
  ) {
    var feedbackRequest = Eater_FeedbackRequest()
    feedbackRequest.time = time
    feedbackRequest.userEmail = userEmail
    feedbackRequest.feedback = feedback

    do {
      let requestBody = try feedbackRequest.serializedData()

      guard var request = createRequest(endpoint: "feedback", httpMethod: "POST", body: requestBody)
      else {
        completion(false)
        return
      }
      request.addValue("application/protobuf", forHTTPHeaderField: "Content-Type")

      sendRequest(request: request, retriesLeft: 0) { data, response, error in
        if error != nil {
          completion(false)
          return
        }

        if let response = response as? HTTPURLResponse {
          if response.statusCode == 200, let data = data {
            do {
              let feedbackResponse = try Eater_FeedbackResponse(serializedBytes: data)
              completion(feedbackResponse.success)
            } catch {
              completion(false)
            }
          } else {
            completion(false)
          }
        }
      }
    } catch {
      completion(false)
    }
  }

  func addFriend(email: String, completion: @escaping (Bool) -> Void) {
    // Guest accounts have no nickname and must never be added as friends.
    if AnonymousUserIdentity.isAnonymousEmail(email) {
      completion(false)
      return
    }

    var addFriendRequest = Eater_AddFriendRequest()
    addFriendRequest.email = email

    do {
      let requestBody = try addFriendRequest.serializedData()

      guard
        var request = createRequest(
          endpoint: "autocomplete/addfriend", httpMethod: "POST", body: requestBody)
      else {
        completion(false)
        return
      }
      request.addValue("application/protobuf", forHTTPHeaderField: "Content-Type")

      // Tapping a friend blocks the sheet behind a spinner, so long exponential
      // retries would look like a freeze. Fail fast instead.
      sendRequest(request: request, retriesLeft: 1) { data, response, error in
        if let error = error {
          #if DEBUG
          print("addFriend transport error: \(error.localizedDescription)")
          #endif
          completion(false)
          return
        }

        guard let response = response as? HTTPURLResponse else {
          completion(false)
          return
        }

        guard response.statusCode == 200, let data = data else {
          #if DEBUG
          let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
          print("addFriend HTTP \(response.statusCode): \(body)")
          #endif
          completion(false)
          return
        }

        do {
          let addFriendResponse = try Eater_AddFriendResponse(serializedBytes: data)
          completion(addFriendResponse.success)
        } catch {
          #if DEBUG
          let body = String(data: data, encoding: .utf8) ?? ""
          print("addFriend decode failed, body: \(body)")
          #endif
          completion(false)
        }
      }
    } catch {
      completion(false)
    }
  }

  func getFriends(offset: Int = 0, limit: Int = 5, completion: @escaping ([(email: String, nickname: String)], Int) -> Void) {
    // Backend returns full list via GET; we will slice client-side using offset/limit
    guard let request = createRequest(endpoint: "autocomplete/getfriend", httpMethod: "GET") else {
      completion([], 0)
      return
    }
    sendRequest(request: request, retriesLeft: maxRetries) { data, response, error in
      if error != nil {
        completion([], 0)
        return
      }
      if let response = response as? HTTPURLResponse, response.statusCode == 200, let data = data {
        do {
          let resp = try Eater_GetFriendsResponse(serializedBytes: data)
          let allFriends = AnonymousUserIdentity.addFriendVisible(
            resp.friends.map { (email: $0.email, nickname: $0.nickname) }
          )
          let total = allFriends.count
          let start = max(0, min(offset, allFriends.count))
          let end = max(start, min(start + max(0, limit), allFriends.count))
          let slice = Array(allFriends[start..<end])
          completion(slice, total)
        } catch {
          completion([], 0)
        }
      } else {
        completion([], 0)
      }
    }
  }

  func shareFood(
    time: Int64, fromEmail: String, toEmail: String, percentage: Int32,
    completion: @escaping (Bool, String?) -> Void
  ) {
    if AnonymousUserIdentity.isAnonymousEmail(toEmail) {
      completion(false, nil)
      return
    }

    var req = Eater_ShareFoodRequest()
    req.time = time
    req.fromEmail = fromEmail
    req.toEmail = toEmail
    req.percentage = percentage
    do {
      let body = try req.serializedData()
      guard
        var request = createRequest(
          endpoint: "autocomplete/sharefood", httpMethod: "POST", body: body)
      else {
        completion(false, nil)
        return
      }
      request.addValue("application/protobuf", forHTTPHeaderField: "Content-Type")
      sendRequest(request: request, retriesLeft: 0) { data, response, error in
        if error != nil {
          completion(false, nil)
          return
        }
        if let response = response as? HTTPURLResponse, response.statusCode == 200, let data = data
        {
          do {
            let resp = try Eater_ShareFoodResponse(serializedBytes: data)
            completion(resp.success, resp.nicknameUsed)
          } catch {
            completion(false, nil)
          }
        } else {
          completion(false, nil)
        }
      }
    } catch {
      completion(false, nil)
    }
  }

  // MARK: - Alcohol

  func fetchAlcoholLatest(completion: @escaping (Eater_GetAlcoholLatestResponse?) -> Void) {
    guard var request = createRequest(endpoint: "alcohol_latest", httpMethod: "GET") else {
      completion(nil)
      return
    }
    request.addValue("application/grpc+proto", forHTTPHeaderField: "Accept")

    sendRequest(request: request, retriesLeft: maxRetries) { data, _, error in
      if error != nil {
        completion(nil)
        return
      }
      guard let data = data else {
        completion(nil)
        return
      }
      do {
        let resp = try Eater_GetAlcoholLatestResponse(serializedBytes: data)
        completion(resp)
      } catch {
        completion(nil)
      }
    }
  }

  func fetchAlcoholRange(
    startDateDDMMYYYY: String, endDateDDMMYYYY: String,
    completion: @escaping (Eater_GetAlcoholRangeResponse?) -> Void
  ) {
    var req = Eater_GetAlcoholRangeRequest()
    req.startDate = startDateDDMMYYYY
    req.endDate = endDateDDMMYYYY
    do {
      let body = try req.serializedData()
      guard var request = createRequest(endpoint: "alcohol_range", httpMethod: "POST", body: body)
      else {
        completion(nil)
        return
      }
      request.addValue("application/grpc+proto", forHTTPHeaderField: "Content-Type")
      request.addValue("application/grpc+proto", forHTTPHeaderField: "Accept")

      sendRequest(request: request, retriesLeft: maxRetries) { data, _, error in
        if error != nil {
          completion(nil)
          return
        }
        guard let data = data else {
          completion(nil)
          return
        }
        do {
          let resp = try Eater_GetAlcoholRangeResponse(serializedBytes: data)
          completion(resp)
        } catch {
          completion(nil)
        }
      }
    } catch {
      completion(nil)
    }
  }

  /// One Kafka-backed range for week / month / 3-month charts. Never loop `get_food_custom_date`.
  func fetchStatisticsRange(
    startDate: String, endDate: String,
    completion: @escaping (StatisticsRangeFetchResult) -> Void
  ) {
    sendStatisticsRange(startDate: startDate, endDate: endDate, retriesLeft: 1, completion: completion)
  }

  private func sendStatisticsRange(
    startDate: String, endDate: String, retriesLeft: Int,
    completion: @escaping (StatisticsRangeFetchResult) -> Void
  ) {
    guard let token = KeychainHelper.shared.read("auth_token"), !token.isEmpty else {
      completion(.unauthorized)
      return
    }

    var req = Eater_GetStatisticsRangeRequest()
    req.startDate = startDate
    req.endDate = endDate
    do {
      let body = try req.serializedData()
      guard var request = createRequest(
        endpoint: "get_statistics_range", httpMethod: "POST", body: body, timeout: 30)
      else {
        completion(.failed)
        return
      }
      request.addValue("application/grpc+proto", forHTTPHeaderField: "Content-Type")
      request.addValue("application/grpc+proto", forHTTPHeaderField: "Accept")

      sendRequest(request: request, retriesLeft: 0) { data, response, error in
        let retryable: Bool = {
          if error != nil { return true }
          if let http = response as? HTTPURLResponse, http.statusCode >= 500 { return true }
          return false
        }()
        if retryable, retriesLeft > 0 {
          DispatchQueue.main.asyncAfter(deadline: .now() + self.baseDelay) {
            self.sendStatisticsRange(
              startDate: startDate, endDate: endDate, retriesLeft: retriesLeft - 1,
              completion: completion)
          }
          return
        }

        if error != nil {
          completion(.failed)
          return
        }
        guard let http = response as? HTTPURLResponse else {
          completion(.failed)
          return
        }
        if http.statusCode == 401 {
          completion(.unauthorized)
          return
        }
        guard http.statusCode >= 200, http.statusCode < 300, let data = data else {
          completion(.failed)
          return
        }
        do {
          let resp = try Eater_GetStatisticsRangeResponse(serializedBytes: data)
          let formatter = Self.statisticsDateFormatter()
          completion(.days(resp.days.compactMap { Self.dailyStatistics(from: $0, formatter: formatter) }))
        } catch {
          completion(.failed)
        }
      }
    } catch {
      completion(.failed)
    }
  }

  private static func statisticsDateFormatter() -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone.current
    formatter.dateFormat = "dd-MM-yyyy"
    return formatter
  }

  private static func dailyStatistics(
    from day: Eater_DayStatistics, formatter: DateFormatter
  ) -> DailyStatistics? {
    guard let parsedDate = formatter.date(from: day.date) else { return nil }
    let health: Int? = day.avgHealthScore == 0 ? nil : Int(day.avgHealthScore)
    return DailyStatistics(
      date: parsedDate,
      dateString: day.date,
      totalCalories: Int(day.totalCalories),
      totalFoodWeight: Int(day.totalAvgWeight),
      personWeight: day.personWeight,
      proteins: day.proteins,
      fats: day.fats,
      carbohydrates: day.carbohydrates,
      sugar: day.sugar,
      numberOfMeals: Int(day.numberOfMeals),
      hasData: true,
      averageHealthScore: health
    )
  }

  private static func presentFoodTextError(_ response: Eater_FoodTextResponse) {
    let blockedFallback = loc(
      "type_food.blocked",
      "This doesn't look like food. Please type a meal, like rice and vegetables 200g. Tip: fill half your plate with vegetables."
    )
    let foodFallback = loc(
      "error.food.msg",
      "We couldn't identify the food in your photo. Please try taking another photo with better lighting and make sure the food is clearly visible."
    )
    let title: String
    let message: String
    switch response.errorCode {
    case "not_food":
      title = loc("error.food.title", "Food Not Recognized")
      let server = response.message.trimmingCharacters(in: .whitespacesAndNewlines)
      message = server.isEmpty ? foodFallback : response.message
    case "blocked":
      title = loc("type_food.title", "Type food")
      message = blockedFallback
    case "empty":
      title = loc("type_food.title", "Type food")
      message = loc("type_food.empty", "Type a meal first.")
    case "too_long":
      title = loc("type_food.title", "Type food")
      message = loc("type_food.too_long", "That's too long. Keep it under 200 characters.")
    case "timeout":
      title = loc("type_food.title", "Type food")
      message = loc("type_food.timeout", "That took too long. Please try again.")
    default:
      title = loc("type_food.title", "Type food")
      let server = response.message.trimmingCharacters(in: .whitespacesAndNewlines)
      message = server.isEmpty
        ? loc(
          "error.network.food_timeout",
          "We are sorry. Network connection. Please try later. And eat healthy food!")
        : response.message
    }
    AlertHelper.showAlert(title: title, message: message, haptic: .error)
  }

  /// Returns true if a daily-quota alert was shown (caller should skip other error UI).
  fileprivate static func presentDailyLimitIfNeeded(data: Data?, statusCode: Int) -> Bool {
    guard let data = data,
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else {
      return false
    }
    let code = (obj["error_code"] as? String) ?? ""
    let prose = ((obj["error"] as? String) ?? "").lowercased()
    let isLimit =
      code == "daily_limit_reached"
      || (statusCode == 400 && prose.contains("daily limit"))
    guard isLimit else { return false }
    let isGuest: Bool
    if let b = obj["is_guest"] as? Bool {
      isGuest = b
    } else if let n = obj["is_guest"] as? NSNumber {
      isGuest = n.boolValue
    } else {
      isGuest = UserDefaults.standard.bool(forKey: "is_anonymous")
    }
    let parsedLimit: Int?
    if let n = obj["limit"] as? Int {
      parsedLimit = n
    } else if let n = obj["limit"] as? NSNumber {
      parsedLimit = n.intValue
    } else {
      parsedLimit = nil
    }
    let limit = parsedLimit ?? (isGuest ? 5 : 30)
    DispatchQueue.main.async {
      AlertHelper.showDailyLimitReached(isGuest: isGuest, limit: limit)
    }
    return true
  }

  // MARK: - Language

  func setLanguage(userEmail: String, languageCode: String, completion: @escaping (Bool) -> Void) {
    var req = Eater_SetLanguageRequest()
    req.userEmail = userEmail
    req.languageCode = languageCode
    do {
      let body = try req.serializedData()
      guard var request = createRequest(endpoint: "set_language", httpMethod: "POST", body: body)
      else {
        completion(false)
        return
      }
      request.addValue("application/protobuf", forHTTPHeaderField: "Content-Type")
      sendRequest(request: request, retriesLeft: 0) { data, response, error in
        if error != nil {
          completion(false)
          return
        }
        if let response = response as? HTTPURLResponse, response.statusCode == 200, let data = data
        {
          do {
            let resp = try Eater_SetLanguageResponse(serializedBytes: data)
            completion(resp.success)
          } catch {
            completion(false)
          }
        } else {
          completion(false)
        }
      }
    } catch {
      completion(false)
    }
  }

  func getFoodHealthLevel(time: Int64, foodName: String, completion: @escaping (Eater_FoodHealthLevelResponse?) -> Void) {
    var healthLevelRequest = Eater_FoodHealthLevelRequest()
    healthLevelRequest.time = time
    healthLevelRequest.foodName = foodName

    do {
      let requestBody = try healthLevelRequest.serializedData()

      guard
        var request = createRequest(
          endpoint: "food_health_level", httpMethod: "POST", body: requestBody)
      else {
        completion(nil)
        return
      }
      request.addValue("application/protobuf", forHTTPHeaderField: "Content-Type")

      sendRequest(request: request, retriesLeft: maxRetries) { data, response, error in
        if error != nil {
          completion(nil)
          return
        }

        if let response = response as? HTTPURLResponse {
          if response.statusCode == 200, let data = data {
            do {
              let healthLevelResponse = try Eater_FoodHealthLevelResponse(serializedBytes: data)
              completion(healthLevelResponse)
            } catch {
              completion(nil)
            }
          } else {
            completion(nil)
          }
        }
      }
    } catch {
     completion(nil)
    }
  }

  // MARK: - Nickname Update
  
  func updateNickname(nickname: String, completion: @escaping (Bool, String?) -> Void) {
    guard let url = URL(string: "\(AppEnvironment.baseURL)/nickname_update") else {
      completion(false, "Invalid URL")
      return
    }
    
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.addValue("application/json", forHTTPHeaderField: "Content-Type")
    
    if let token = KeychainHelper.shared.read("auth_token") {
      request.addValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
    
    let body: [String: Any] = ["nickname": nickname]
    
    do {
      request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
    } catch {
      completion(false, "Failed to encode request")
      return
    }
    
    sendRequest(request: request, retriesLeft: maxRetries) { data, response, error in
      if let error = error {
        completion(false, error.localizedDescription)
        return
      }

      guard let httpResponse = response as? HTTPURLResponse else {
        completion(false, "Invalid response")
        return
      }
      if httpResponse.statusCode == 200 {
        completion(true, nil)
        return
      }
      // Parse error body (detail or error) for 400/409
      var errorMsg: String?
      if let data = data, !data.isEmpty,
         let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        errorMsg = (json["detail"] as? String) ?? (json["error"] as? String)
      }
      completion(false, errorMsg ?? "Server returned status code \(httpResponse.statusCode)")
    }
  }

  // MARK: - Profile (name + photo)

  struct UserProfilePayload {
    let nickname: String?
    let firstName: String?
    let lastName: String?
    let profilePictureId: String?
  }

  func fetchProfile(completion: @escaping (UserProfilePayload?) -> Void) {
    guard let url = URL(string: "\(AppEnvironment.baseURL)/profile_get") else {
      completion(nil)
      return
    }

    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    if let token = KeychainHelper.shared.read("auth_token") {
      request.addValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    sendRequest(request: request, retriesLeft: maxRetries) { data, response, error in
      guard error == nil,
        let httpResponse = response as? HTTPURLResponse,
        httpResponse.statusCode == 200,
        let data = data,
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else {
        completion(nil)
        return
      }
      completion(
        UserProfilePayload(
          nickname: json["nickname"] as? String,
          firstName: json["first_name"] as? String,
          lastName: json["last_name"] as? String,
          profilePictureId: json["profile_picture_id"] as? String
        )
      )
    }
  }

  func updateProfile(
    firstName: String,
    lastName: String,
    profilePictureId: String? = nil,
    completion: @escaping (Bool, String?) -> Void
  ) {
    guard let url = URL(string: "\(AppEnvironment.baseURL)/profile_update") else {
      completion(false, "Invalid URL")
      return
    }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.addValue("application/json", forHTTPHeaderField: "Content-Type")
    if let token = KeychainHelper.shared.read("auth_token") {
      request.addValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    var body: [String: Any] = [
      "first_name": firstName,
      "last_name": lastName,
    ]
    if let profilePictureId, !profilePictureId.isEmpty {
      body["profile_picture_id"] = profilePictureId
    }
    do {
      request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
    } catch {
      completion(false, "Failed to encode request")
      return
    }

    sendRequest(request: request, retriesLeft: maxRetries) { data, response, error in
      if let error = error {
        completion(false, error.localizedDescription)
        return
      }
      guard let httpResponse = response as? HTTPURLResponse else {
        completion(false, "Invalid response")
        return
      }
      if httpResponse.statusCode == 200 {
        completion(true, nil)
        return
      }
      var errorMsg: String?
      if let data = data, !data.isEmpty,
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      {
        errorMsg = (json["detail"] as? String) ?? (json["error"] as? String)
      }
      completion(false, errorMsg ?? "Server returned status code \(httpResponse.statusCode)")
    }
  }

  func uploadProfilePhoto(
    image: UIImage,
    completion: @escaping (Bool, String?, String?) -> Void
  ) {
    guard let url = URL(string: "\(AppEnvironment.baseURL)/profile_photo") else {
      completion(false, nil, "Invalid URL")
      return
    }
    // Bake EXIF/camera orientation into pixels. iPhone portrait shots are
    // stored sideways; jpegData() alone can leave them rotated after server resize.
    guard let jpeg = image.normalizedUp().jpegData(compressionQuality: 0.85) else {
      completion(false, nil, "Could not encode photo")
      return
    }

    let boundary = "Boundary-\(UUID().uuidString)"
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue(
      "multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
    if let token = KeychainHelper.shared.read("auth_token") {
      request.addValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    var body = Data()
    body.append("--\(boundary)\r\n".data(using: .utf8)!)
    body.append(
      "Content-Disposition: form-data; name=\"photo\"; filename=\"profile.jpg\"\r\n"
        .data(using: .utf8)!)
    body.append("Content-Type: image/jpeg\r\n\r\n".data(using: .utf8)!)
    body.append(jpeg)
    body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
    request.httpBody = body

    sendRequest(request: request, retriesLeft: maxRetries) { data, response, error in
      if let error = error {
        completion(false, nil, error.localizedDescription)
        return
      }
      guard let httpResponse = response as? HTTPURLResponse else {
        completion(false, nil, "Invalid response")
        return
      }
      var json: [String: Any]?
      if let data = data, !data.isEmpty {
        json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      }
      let pictureId = json?["profile_picture_id"] as? String
      if httpResponse.statusCode == 200 || (pictureId != nil && !(pictureId ?? "").isEmpty) {
        completion(true, pictureId, nil)
        return
      }
      let errorMsg =
        (json?["detail"] as? String)
        ?? (json?["error"] as? String)
        ?? (json?["message"] as? String)
      completion(
        false, nil, errorMsg ?? "Server returned status code \(httpResponse.statusCode)")
    }
  }

  // MARK: - Goal (target weight) Update

  func updateGoal(
    targetWeight: Double,
    goalMode: String,
    goalMonths: Int,
    recommendedCalories: Int,
    completion: @escaping (Bool) -> Void
  ) {
    guard let url = URL(string: "\(AppEnvironment.baseURL)/goal_update") else {
      completion(false)
      return
    }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.addValue("application/json", forHTTPHeaderField: "Content-Type")

    if let token = KeychainHelper.shared.read("auth_token") {
      request.addValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    let body: [String: Any] = [
      "target_weight": targetWeight,
      "goal_mode": goalMode,
      "goal_months": goalMonths,
      "recommended_calories": recommendedCalories,
    ]

    do {
      request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
    } catch {
      completion(false)
      return
    }

    sendRequest(request: request, retriesLeft: 0) { _, response, error in
      if error != nil {
        completion(false)
        return
      }
      guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200
      else {
        completion(false)
        return
      }
      completion(true)
    }
  }

  /// Writes only the daily calorie limit. Weight and macro goals stay as they are.
  func setCalorieLimit(_ calorieLimit: Int, completion: @escaping (Bool) -> Void) {
    guard (1...20000).contains(calorieLimit) else {
      completion(false)
      return
    }
    guard let url = URL(string: "\(AppEnvironment.baseURL)/user_set_calorie_limit") else {
      completion(false)
      return
    }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.addValue("application/json", forHTTPHeaderField: "Content-Type")

    if let token = KeychainHelper.shared.read("auth_token") {
      request.addValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    let body: [String: Any] = ["calorie_limit": calorieLimit]

    do {
      request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
    } catch {
      completion(false)
      return
    }

    sendRequest(request: request, retriesLeft: 0) { _, response, error in
      if error != nil {
        completion(false)
        return
      }
      guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200
      else {
        completion(false)
        return
      }
      completion(true)
    }
  }

  func updateMacroGoals(
    proteinTargetGrams: Double,
    fatTargetGrams: Double,
    carbsTargetGrams: Double,
    completion: @escaping (Bool) -> Void
  ) {
    guard let url = URL(string: "\(AppEnvironment.baseURL)/goal_update") else {
      completion(false)
      return
    }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.addValue("application/json", forHTTPHeaderField: "Content-Type")

    if let token = KeychainHelper.shared.read("auth_token") {
      request.addValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    let body: [String: Any] = [
      "protein_target_g": proteinTargetGrams,
      "fat_target_g": fatTargetGrams,
      "carbs_target_g": carbsTargetGrams,
    ]

    do {
      request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
    } catch {
      completion(false)
      return
    }

    sendRequest(request: request, retriesLeft: 0) { _, response, error in
      if error != nil {
        completion(false)
        return
      }
      guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200
      else {
        completion(false)
        return
      }
      completion(true)
    }
  }

  // MARK: - Activity Log

  func logActivity(
    activityType: String,
    value: Int,
    calories: Int,
    dateISO: String,
    completion: @escaping (Bool) -> Void
  ) {
    guard let url = URL(string: "\(AppEnvironment.baseURL)/activity_log") else {
      completion(false)
      return
    }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.addValue("application/json", forHTTPHeaderField: "Content-Type")
    if let token = KeychainHelper.shared.read("auth_token") {
      request.addValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    let body: [String: Any] = [
      "activity_type": activityType,
      "value": value,
      "calories": calories,
      "time": nowMs,
      "date": dateISO,
    ]

    do {
      request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
    } catch {
      completion(false)
      return
    }

    sendRequest(request: request, retriesLeft: 0) { _, response, error in
      if error != nil {
        completion(false)
        return
      }
      guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
        completion(false)
        return
      }
      completion(true)
    }
  }

  func getActivitySummary(
    dateISO: String,
    completion: @escaping (_ totalCalories: Int, _ types: [String]) -> Void
  ) {
    guard var components = URLComponents(string: "\(AppEnvironment.baseURL)/activity_summary") else {
      completion(0, [])
      return
    }
    components.queryItems = [URLQueryItem(name: "date", value: dateISO)]
    guard let url = components.url else {
      completion(0, [])
      return
    }

    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    if let token = KeychainHelper.shared.read("auth_token") {
      request.addValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    sendRequest(request: request, retriesLeft: maxRetries) { data, response, error in
      if error != nil {
        completion(0, [])
        return
      }
      guard let http = response as? HTTPURLResponse, http.statusCode == 200,
            let data = data,
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else {
        completion(0, [])
        return
      }

      let total = json["total_calories"] as? Int ?? 0
      let types = json["activity_types"] as? [String] ?? []
      completion(total, types)
    }
  }

  // MARK: - Chess

  /// Record a chess game and synchronize with opponent
  func recordChessGame(
    playerEmail: String,
    opponentEmail: String,
    result: String,
    color: String,
    opponentColor: String? = nil,
    completion: @escaping (Bool, String?, String?) -> Void
  ) {
    var requestDict: [String: Any] = [
      "player_email": playerEmail,
      "opponent_email": opponentEmail,
      "result": result,
      "timestamp": Int64(Date().timeIntervalSince1970 * 1000),
      "color": color
    ]
    if let opponentColor {
      requestDict["opponent_color"] = opponentColor
    }
    
    guard let body = try? JSONSerialization.data(withJSONObject: requestDict) else {
      completion(false, nil, nil)
      return
    }
    
    guard var urlRequest = createRequest(endpoint: "record_chess_game", httpMethod: "POST", body: body) else {
      completion(false, nil, nil)
      return
    }
    
    urlRequest.addValue("application/json", forHTTPHeaderField: "Content-Type")
    
    sendRequest(request: urlRequest, retriesLeft: 3) { data, response, error in
      if error != nil {
        completion(false, nil, nil)
        return
      }
      
      guard let data = data else {
        completion(false, nil, nil)
        return
      }
      
      do {
        guard let responseDict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
          completion(false, nil, nil)
          return
        }
        
        if let success = responseDict["success"] as? Bool, success {
          let playerWins = responseDict["player_wins"] as? Int ?? 0
          let playerLosses = responseDict["player_losses"] as? Int ?? 0
          let opponentWins = responseDict["opponent_wins"] as? Int ?? 0
          let opponentLosses = responseDict["opponent_losses"] as? Int ?? 0
          
          completion(true, "\(playerWins):\(playerLosses)", "\(opponentWins):\(opponentLosses)")
        } else {
          completion(false, nil, nil)
        }
      } catch {
        completion(false, nil, nil)
      }
    }
  }

  /// Get chess history (list of past games)
  /// - Parameters:
  ///   - limit: Number of games to fetch (default 50)
  ///   - offset: Offset for pagination (default 0)
  ///   - completion: Callback with success flag, total count, and list of games
  func getChessHistory(
    limit: Int = 50,
    offset: Int = 0,
    completion: @escaping (Bool, Int, [[String: Any]], [String: Int], [String: Int]) -> Void
  ) {
    let endpoint = "autocomplete/get_chess_history?limit=\(limit)&offset=\(offset)"
    guard let urlRequest = createRequest(endpoint: endpoint, httpMethod: "GET") else {
      completion(false, 0, [], [:], [:])
      return
    }
    
    sendRequest(request: urlRequest, retriesLeft: 3) { data, response, error in
      if error != nil {
        completion(false, 0, [], [:], [:])
        return
      }
      
      guard let data = data else {
        completion(false, 0, [], [:], [:])
        return
      }
      
      do {
        guard let responseDict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
          completion(false, 0, [], [:], [:])
          return
        }
        
        let total = responseDict["total"] as? Int ?? 0
        let games = responseDict["games"] as? [[String: Any]] ?? []
        let pieceCounts = Self.countMap(responseDict["piece_counts"])
        let gameKinds = Self.countMap(responseDict["game_kinds"])
        
        completion(true, total, games, pieceCounts, gameKinds)
      } catch {
        completion(false, 0, [], [:], [:])
      }
    }
  }

  /// Whole numbers from `piece_counts` / `game_kinds`. JSON numbers arrive as NSNumber.
  private static func countMap(_ value: Any?) -> [String: Int] {
    guard let raw = value as? [String: Any] else { return [:] }
    var counts: [String: Int] = [:]
    for (key, item) in raw {
      if let number = item as? NSNumber {
        counts[key] = number.intValue
      }
    }
    return counts
  }

  /// Get all chess data (total wins + all opponent scores)
  func getAllChessData(
    completion: @escaping (Bool, Int, [String: String], [String: Int], [String: Int]) -> Void
  ) {
    guard let urlRequest = createRequest(endpoint: "autocomplete/get_all_chess_data", httpMethod: "GET") else {
      completion(false, 0, [:], [:], [:])
      return
    }
    
    sendRequest(request: urlRequest, retriesLeft: 3) { data, response, error in
      if error != nil {
        completion(false, 0, [:], [:], [:])
        return
      }
      
      guard let data = data else {
        completion(false, 0, [:], [:], [:])
        return
      }
      
      do {
        guard let responseDict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
          completion(false, 0, [:], [:], [:])
          return
        }
        
        let totalWins = responseDict["total_wins"] as? Int ?? 0
        
        // Handle both old (String) and new (Object) formats for opponents
        var simpleOpponents: [String: String] = [:]
        
        if let rawOpponents = responseDict["opponents"] as? [String: Any] {
          for (email, value) in rawOpponents {
            if let scoreStr = value as? String {
              simpleOpponents[email] = scoreStr
            } else if let detailedObj = value as? [String: Any],
                      let scoreStr = detailedObj["score"] as? String {
              simpleOpponents[email] = scoreStr
            }
          }
        }
        
        completion(true, totalWins, simpleOpponents, Self.countMap(responseDict["piece_counts"]), Self.countMap(responseDict["game_kinds"]))
      } catch {
        completion(false, 0, [:], [:], [:])
      }
    }
  }

  func getMealSuggest(
    languageCode: String,
    variant: Int,
    mealsToday: Int,
    remaining: MealPlannerRemaining,
    completion: @escaping (MealPlanResult?) -> Void
  ) {
    var mealRequest = Eater_MealSuggestRequest()
    mealRequest.days = 7
    mealRequest.languageCode = languageCode
    mealRequest.variant = Int32(variant)
    mealRequest.remainingKcal = Int32(remaining.kcal)
    mealRequest.remainingProtein = remaining.protein
    mealRequest.remainingCarbs = remaining.carbs
    mealRequest.remainingFats = remaining.fats
    mealRequest.remainingSugar = remaining.sugar
    mealRequest.mealsToday = Int32(mealsToday)

    do {
      let requestBody = try mealRequest.serializedData()
      guard
        var request = createRequest(
          endpoint: "meal_suggest", httpMethod: "POST", body: requestBody, timeout: 90)
      else {
        DispatchQueue.main.async { completion(nil) }
        return
      }
      request.addValue("application/protobuf", forHTTPHeaderField: "Content-Type")
      sendRequest(request: request, retriesLeft: 0) { data, response, error in
        DispatchQueue.main.async {
          guard error == nil, let http = response as? HTTPURLResponse else {
            completion(nil)
            return
          }
          if Self.presentDailyLimitIfNeeded(data: data, statusCode: http.statusCode) {
            completion(nil)
            return
          }
          guard (200..<300).contains(http.statusCode), let data = data else {
            completion(nil)
            return
          }
          do {
            let mealResponse = try Eater_MealSuggestResponse(serializedBytes: data)
            let dish = mealResponse.dish
            let name = dish.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let text = mealResponse.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty || !text.isEmpty else {
              completion(nil)
              return
            }
            completion(
              MealPlanResult(
                text: text,
                name: name,
                why: dish.why.trimmingCharacters(in: .whitespacesAndNewlines),
                howTo: dish.howTo.trimmingCharacters(in: .whitespacesAndNewlines),
                basedOn: dish.basedOn.trimmingCharacters(in: .whitespacesAndNewlines),
                variant: variant,
                variantCount: 3
              ))
          } catch {
            completion(nil)
          }
        }
      }
    } catch {
      DispatchQueue.main.async { completion(nil) }
    }
  }
}
