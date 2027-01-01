import Foundation

/// Same rules as the server. Save stays off until every rule passes and a value changed.
/// Calories are 4 kcal per gram of protein or carbs and 9 per gram of fat.
enum NutrientField: CaseIterable, Hashable {
  case protein
  case fat
  case carbs
  case sugar
  case fiber
  case saturated
  case sodium
}

enum NutrientIssue {
  case number
  case range
  case precision
  case sugar
  case fiber
  case saturated
  case weight
  case calories
  case unchanged
}

struct NutrientValues: Equatable {
  var proteins: Double
  var fats: Double
  var carbohydrates: Double
  var sugar: Double
  var fiber: Double
  var saturatedFat: Double
  var sodiumMg: Double

  func value(of field: NutrientField) -> Double {
    switch field {
    case .protein: return proteins
    case .fat: return fats
    case .carbs: return carbohydrates
    case .sugar: return sugar
    case .fiber: return fiber
    case .saturated: return saturatedFat
    case .sodium: return sodiumMg
    }
  }
}

struct NutrientFieldInput {
  var value: Double?
  var incomplete: Bool = false
}

struct NutrientCheck {
  var fieldIssues: [NutrientField: NutrientIssue]
  var formIssue: NutrientIssue?
  var calories: Int?
  var pending: Bool

  var canSave: Bool {
    !pending && fieldIssues.isEmpty && formIssue == nil
  }
}

private let macroMax = 500.0
private let sodiumMax = 10000.0
private let calorieMin = 1
private let calorieMax = 5000

/// Half to even, matching the server's `round`.
func caloriesFromMacros(proteins: Double, fats: Double, carbohydrates: Double) -> Int {
  let raw = 4.0 * proteins + 9.0 * fats + 4.0 * carbohydrates
  guard raw.isFinite else { return 0 }
  return Int(raw.rounded(.toNearestOrEven))
}

func parseNutrientText(_ raw: String) -> NutrientFieldInput {
  let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
  if text.isEmpty { return NutrientFieldInput(value: nil) }
  if text.hasSuffix(".") {
    let head = String(text.dropLast())
    if head.isEmpty || Double(head) != nil {
      return NutrientFieldInput(value: nil, incomplete: true)
    }
  }
  return NutrientFieldInput(value: Double(text))
}

func formatNutrientInput(_ value: Double) -> String {
  let nearest = value.rounded(.toNearestOrEven)
  let whole = abs(value - nearest) <= 1e-6
  if value >= 10.0 || whole {
    return String(Int(nearest))
  }
  return String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), value)
}

func validateNutrients(
  fields: [NutrientField: NutrientFieldInput],
  weightG: Int,
  current: NutrientValues
) -> NutrientCheck {
  var issues: [NutrientField: NutrientIssue] = [:]
  var pending = false
  var numbers: [NutrientField: Double] = [:]
  for field in NutrientField.allCases {
    let input = fields[field] ?? NutrientFieldInput(value: nil)
    if input.incomplete {
      pending = true
      continue
    }
    guard let value = input.value, value.isFinite else {
      issues[field] = .number
      continue
    }
    let max = field == .sodium ? sodiumMax : macroMax
    if value < 0.0 || value > max {
      issues[field] = .range
      continue
    }
    if !precisionOk(value) {
      issues[field] = .precision
      continue
    }
    numbers[field] = value
  }

  let calories = macrosOrNil(numbers).map { protein, fat, carbs in
    caloriesFromMacros(proteins: protein, fats: fat, carbohydrates: carbs)
  }

  if pending || numbers.count < NutrientField.allCases.count {
    return NutrientCheck(fieldIssues: issues, formIssue: nil, calories: calories, pending: pending)
  }

  let protein = numbers[.protein] ?? 0
  let fat = numbers[.fat] ?? 0
  let carbs = numbers[.carbs] ?? 0
  let sugar = numbers[.sugar] ?? 0
  let fiber = numbers[.fiber] ?? 0
  let saturated = numbers[.saturated] ?? 0
  let sodium = numbers[.sodium] ?? 0

  if sugar > carbs + 1e-6 { issues[.sugar] = .sugar }
  if fiber > carbs + 1e-6 { issues[.fiber] = .fiber }
  if saturated > fat + 1e-6 { issues[.saturated] = .saturated }

  var form: NutrientIssue?
  if weightG > 0 && protein + fat + carbs > Double(weightG) + 1e-6 {
    form = .weight
  }
  let kcal = calories ?? 0
  if form == nil && (kcal < calorieMin || kcal > calorieMax) {
    form = .calories
  }
  if form == nil && issues.isEmpty
    && sameAsCurrent(
      protein: protein, fat: fat, carbs: carbs, sugar: sugar, fiber: fiber,
      saturated: saturated, sodium: sodium, current: current)
  {
    form = .unchanged
  }
  return NutrientCheck(fieldIssues: issues, formIssue: form, calories: calories, pending: false)
}

func nutrientValues(from fields: [NutrientField: NutrientFieldInput]) -> NutrientValues? {
  if fields.count < NutrientField.allCases.count { return nil }
  if fields.values.contains(where: { $0.value == nil || $0.incomplete }) { return nil }
  guard
    let proteins = fields[.protein]?.value,
    let fats = fields[.fat]?.value,
    let carbohydrates = fields[.carbs]?.value,
    let sugar = fields[.sugar]?.value,
    let fiber = fields[.fiber]?.value,
    let saturatedFat = fields[.saturated]?.value,
    let sodiumMg = fields[.sodium]?.value
  else { return nil }
  return NutrientValues(
    proteins: proteins,
    fats: fats,
    carbohydrates: carbohydrates,
    sugar: sugar,
    fiber: fiber,
    saturatedFat: saturatedFat,
    sodiumMg: sodiumMg
  )
}

extension Product {
  var nutrientValues: NutrientValues {
    NutrientValues(
      proteins: proteins,
      fats: fats,
      carbohydrates: carbohydrates,
      sugar: sugar,
      fiber: fiber,
      saturatedFat: saturatedFat,
      sodiumMg: sodiumMg
    )
  }
}

private func precisionOk(_ value: Double) -> Bool {
  let scaled = value >= 10.0 ? value : value * 10.0
  return abs(scaled - scaled.rounded(.toNearestOrEven)) <= 1e-6
}

private func macrosOrNil(_ numbers: [NutrientField: Double]) -> (Double, Double, Double)? {
  guard
    let protein = numbers[.protein],
    let fat = numbers[.fat],
    let carbs = numbers[.carbs]
  else { return nil }
  return (protein, fat, carbs)
}

private func sameAsCurrent(
  protein: Double,
  fat: Double,
  carbs: Double,
  sugar: Double,
  fiber: Double,
  saturated: Double,
  sodium: Double,
  current: NutrientValues
) -> Bool {
  abs(protein - current.proteins) <= 0.05
    && abs(fat - current.fats) <= 0.05
    && abs(carbs - current.carbohydrates) <= 0.05
    && abs(sugar - current.sugar) <= 0.05
    && abs(fiber - current.fiber) <= 0.05
    && abs(saturated - current.saturatedFat) <= 0.05
    && abs(sodium - current.sodiumMg) <= 0.05
}
