import Foundation
import UIKit

class ProductStorageService {
  static let shared = ProductStorageService()
  private init() {}

  private let userDefaults = UserDefaults.standard
  private let productsKey = "cached_products"
  private let caloriesKey = "cached_calories"
  private let weightKey = "cached_weight"
  private let lastUpdateKey = "last_update_timestamp"
  private let caloriesTotalKey = "cached_calories_total"
  private let caloriesLeftServerKey = "cached_calories_left_server"
  private let caloriesEatenServerKey = "cached_calories_eaten_server"

  // MARK: - Health Level Cache Structure

  private let healthLevelKey = "cached_health_levels"

  private struct CachedHealthLevel: Codable {
    let title: String
    let description: String
    let healthSummary: String
  }

  // MARK: - Save/Load Products

  func saveProducts(_ products: [Product], calories: Int, weight: Float) {
    do {
      let encoder = JSONEncoder()
      let productsData = try encoder.encode(products.map { ProductData(from: $0) })
      userDefaults.set(productsData, forKey: productsKey)
      userDefaults.set(calories, forKey: caloriesKey)
      userDefaults.set(weight, forKey: weightKey)
      userDefaults.set(Date().timeIntervalSince1970, forKey: lastUpdateKey)

      // Cleanup orphan health levels
      cleanupOrphanHealthLevels(validProductTimes: Set(products.map { $0.time }))
    } catch {
      // Failed to save products
    }
  }

  func saveCalorieBudget(eaten: Int, total: Int, left: Int) {
    userDefaults.set(eaten, forKey: caloriesEatenServerKey)
    userDefaults.set(total, forKey: caloriesTotalKey)
    userDefaults.set(left, forKey: caloriesLeftServerKey)
  }

  /// Server fields from the last today fetch. Zeros mean the budget was never stored.
  func loadCalorieBudget() -> (eaten: Int, total: Int, left: Int) {
    (
      userDefaults.integer(forKey: caloriesEatenServerKey),
      userDefaults.integer(forKey: caloriesTotalKey),
      userDefaults.integer(forKey: caloriesLeftServerKey)
    )
  }

  func loadProducts() -> ([Product], Int, Float) {
    guard let productsData = userDefaults.data(forKey: productsKey) else {
      return ([], 0, 0)
    }

    do {
      let decoder = JSONDecoder()
      let productDataArray = try decoder.decode([ProductData].self, from: productsData)
      let products = productDataArray.map { $0.toProduct() }
      let calories = userDefaults.integer(forKey: caloriesKey)
      let weight = userDefaults.float(forKey: weightKey)

      return (products, calories, weight)
    } catch {
      return ([], 0, 0)
    }
  }

  // MARK: - Fetch and Process with Image Mapping

  func fetchAndProcessProducts(
    tempImageTime: Int64? = nil, forceRefresh: Bool = false,
    completion: @escaping ([Product], Int, Float, Bool, Int, Int) -> Void
  ) {
    let shouldForceRefresh = forceRefresh || (tempImageTime != nil)

    // Check cache first ONLY if looking for today and no temp image (standard refresh)
    if !shouldForceRefresh, !isDataStale() {
      let (cachedProducts, cachedCalories, cachedWeight) = loadProducts()
      if !cachedProducts.isEmpty || cachedCalories > 0 || cachedWeight > 0 {
        let budget = loadCalorieBudget()
        completion(cachedProducts, cachedCalories, cachedWeight, true, budget.total, budget.left)
        return
      }
    }
    
    // Determine target date. If tempImageTime is provided, that dictates the date.
    if let tempTime = tempImageTime {
       let date = Date(timeIntervalSince1970: TimeInterval(tempTime) / 1000)
       let formatter = DateFormatter()
       formatter.dateFormat = "dd-MM-yyyy"
       // Ensure we use the same timezone/calendar logic as photo backdating (essentially UTC date)
       formatter.timeZone = TimeZone(abbreviation: "UTC") 
       let dateStr = formatter.string(from: date)
       
       let isToday = Calendar.current.isDateInToday(date)

       // Always fetch using the specific date from the timestamp to ensure we get the list where this food belongs
       GRPCService().fetchCustomDateFood(date: dateStr) { [weak self] products, calories, weight, success, caloriesTotal, caloriesLeft in
         DispatchQueue.main.async {
           if success {
             self?.mapTemporaryImage(products: products, tempTime: tempTime)
             if isToday {
               self?.saveProducts(products, calories: calories, weight: weight)
               self?.saveCalorieBudget(eaten: calories, total: caloriesTotal, left: caloriesLeft)
             }
           }
           completion(products, calories, weight, success, caloriesTotal, caloriesLeft)
         }
       }
       return
    }

    // Default: Fetch today's data (no temp time provided)
    GRPCService().fetchProducts { [weak self] products, calories, weight, success, caloriesTotal, caloriesLeft in
      DispatchQueue.main.async {
        if success {
          self?.saveProducts(products, calories: calories, weight: weight)
          self?.saveCalorieBudget(eaten: calories, total: caloriesTotal, left: caloriesLeft)
        }
        completion(products, calories, weight, success, caloriesTotal, caloriesLeft)
      }
    }
  }
  
  private func mapTemporaryImage(products: [Product], tempTime: Int64) {
      guard !products.isEmpty else { return }
      
      // Find the product closest to the tempTime
      let matchingProduct = products.min(by: { 
          abs($0.time - tempTime) < abs($1.time - tempTime) 
      })
      
      if let product = matchingProduct {
          // Safety Check: Only map if the time difference is reasonable (e.g. within 2 hours)
          // Since we are forcing timestamps to Noon UTC for backdating, and the backend might use creation time or similar,
          // we allow a slightly larger window, but 24h+ (difference between Today and Yesterday) should be rejected.
          // 4 hours = 4 * 60 * 60 * 1000 = 14,400,000 ms
          let diff = abs(product.time - tempTime)
          if diff < 14400000 { 
              _ = ImageStorageService.shared.moveTemporaryImage(
                fromTime: tempTime,
                toTime: product.time
              )
          }
      }
  }

  func fetchAndProcessCustomDateProducts(
    date: String, completion: @escaping ([Product], Int, Float, Bool, Int, Int) -> Void
  ) {
    GRPCService().fetchCustomDateFood(date: date) { products, calories, weight, success, caloriesTotal, caloriesLeft in
      DispatchQueue.main.async {
        completion(products, calories, weight, success, caloriesTotal, caloriesLeft)
      }
    }
  }

  // MARK: - Cache Management

  func clearCache() {
    userDefaults.removeObject(forKey: productsKey)
    userDefaults.removeObject(forKey: caloriesKey)
    userDefaults.removeObject(forKey: weightKey)
    userDefaults.removeObject(forKey: lastUpdateKey)
    userDefaults.removeObject(forKey: caloriesTotalKey)
    userDefaults.removeObject(forKey: caloriesLeftServerKey)
    userDefaults.removeObject(forKey: caloriesEatenServerKey)
  }

  func isDataStale(maxAgeMinutes: Double = 60) -> Bool {
    let lastUpdate = userDefaults.double(forKey: lastUpdateKey)
    if lastUpdate == 0 { return true }
    let ageMinutes = (Date().timeIntervalSince1970 - lastUpdate) / 60
    return ageMinutes > maxAgeMinutes
  }

  // MARK: - Health Level Cache implementation

  func saveHealthLevel(time: Int64, title: String, description: String, healthSummary: String) {
    var cache = loadHealthLevels()
    let cached = CachedHealthLevel(
      title: title, description: description, healthSummary: healthSummary)
    cache[String(time)] = cached
    saveHealthLevels(cache)
  }

  func getHealthLevel(time: Int64) -> (title: String, description: String, healthSummary: String)? {
    let cache = loadHealthLevels()
    guard let cached = cache[String(time)] else { return nil }
    return (cached.title, cached.description, cached.healthSummary)
  }

  func removeHealthLevel(time: Int64) {
    var cache = loadHealthLevels()
    cache.removeValue(forKey: String(time))
    saveHealthLevels(cache)
  }

  private func saveHealthLevels(_ cache: [String: CachedHealthLevel]) {
    if let data = try? JSONEncoder().encode(cache) {
      userDefaults.set(data, forKey: healthLevelKey)
    }
  }

  private func loadHealthLevels() -> [String: CachedHealthLevel] {
    guard let data = userDefaults.data(forKey: healthLevelKey),
      let cache = try? JSONDecoder().decode([String: CachedHealthLevel].self, from: data)
    else {
      return [:]
    }
    return cache
  }

  private func cleanupOrphanHealthLevels(validProductTimes: Set<Int64>) {
    var healthCache = loadHealthLevels()
    let validTimesStrings = Set(validProductTimes.map { String($0) })
    let keysToRemove = healthCache.keys.filter { !validTimesStrings.contains($0) }

    if !keysToRemove.isEmpty {
      for key in keysToRemove {
        healthCache.removeValue(forKey: key)
      }
      saveHealthLevels(healthCache)
    }
  }
}

// MARK: - Codable Product Data

private struct ProductData: Codable {
  let time: Int64
  let name: String
  let calories: Int
  let weight: Int
  let ingredients: [String]
  let healthRating: Int
  let imageId: String
  let addedSugarTsp: Float
  let extras: [String: Int]
  let proteins: Double
  let fats: Double
  let carbohydrates: Double
  let sugar: Double
  let fiber: Double
  let saturatedFat: Double
  let sodiumMg: Double
  let nutrientsEdited: Bool
  let alternativeNames: [String]

  enum CodingKeys: String, CodingKey {
    case time, name, calories, weight, ingredients, healthRating, imageId, addedSugarTsp, extras
    case proteins, fats, carbohydrates, sugar, alternativeNames
    case fiber, saturatedFat, sodiumMg, nutrientsEdited
  }

  init(from product: Product) {
    time = product.time
    name = product.name
    calories = product.calories
    weight = product.weight
    ingredients = product.ingredients
    healthRating = product.healthRating
    imageId = product.imageId
    addedSugarTsp = product.addedSugarTsp
    extras = product.extras
    proteins = product.proteins
    fats = product.fats
    carbohydrates = product.carbohydrates
    sugar = product.sugar
    fiber = product.fiber
    saturatedFat = product.saturatedFat
    sodiumMg = product.sodiumMg
    nutrientsEdited = product.nutrientsEdited
    alternativeNames = product.alternativeNames
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    time = try c.decode(Int64.self, forKey: .time)
    name = try c.decode(String.self, forKey: .name)
    calories = try c.decode(Int.self, forKey: .calories)
    weight = try c.decode(Int.self, forKey: .weight)
    ingredients = try c.decode([String].self, forKey: .ingredients)
    healthRating = try c.decodeIfPresent(Int.self, forKey: .healthRating) ?? -1
    imageId = try c.decodeIfPresent(String.self, forKey: .imageId) ?? ""
    addedSugarTsp = try c.decodeIfPresent(Float.self, forKey: .addedSugarTsp) ?? 0
    extras = try c.decodeIfPresent([String: Int].self, forKey: .extras) ?? [:]
    proteins = try c.decodeIfPresent(Double.self, forKey: .proteins) ?? 0
    fats = try c.decodeIfPresent(Double.self, forKey: .fats) ?? 0
    carbohydrates = try c.decodeIfPresent(Double.self, forKey: .carbohydrates) ?? 0
    sugar = try c.decodeIfPresent(Double.self, forKey: .sugar) ?? 0
    fiber = try c.decodeIfPresent(Double.self, forKey: .fiber) ?? 0
    saturatedFat = try c.decodeIfPresent(Double.self, forKey: .saturatedFat) ?? 0
    sodiumMg = try c.decodeIfPresent(Double.self, forKey: .sodiumMg) ?? 0
    nutrientsEdited = try c.decodeIfPresent(Bool.self, forKey: .nutrientsEdited) ?? false
    alternativeNames = try c.decodeIfPresent([String].self, forKey: .alternativeNames) ?? []
  }

  func toProduct() -> Product {
    return Product(
      time: time,
      name: name,
      calories: calories,
      weight: weight,
      ingredients: ingredients,
      healthRating: healthRating,
      imageId: imageId,
      addedSugarTsp: addedSugarTsp,
      extras: extras,
      proteins: proteins,
      fats: fats,
      carbohydrates: carbohydrates,
      sugar: sugar,
      fiber: fiber,
      saturatedFat: saturatedFat,
      sodiumMg: sodiumMg,
      nutrientsEdited: nutrientsEdited,
      alternativeNames: alternativeNames
    )
  }
}

extension ProductStorageService {
  /// Decode one cached meal, including older rows that have no nutrient-edit flag.
  static func product(fromCachedJSON data: Data) throws -> Product {
    try JSONDecoder().decode(Product.self, from: data)
  }
}
