@testable import eater
import Testing

struct NutrientValidationTests {
  private let current = NutrientValues(
    proteins: 20,
    fats: 10,
    carbohydrates: 40,
    sugar: 5,
    fiber: 6,
    saturatedFat: 3,
    sodiumMg: 400
  )

  private func fields(_ changes: [NutrientField: String] = [:]) -> [NutrientField: NutrientFieldInput] {
    let defaults: [NutrientField: String] = [
      .protein: "20",
      .fat: "10",
      .carbs: "40",
      .sugar: "5",
      .fiber: "6",
      .saturated: "3",
      .sodium: "400",
    ]
    return Dictionary(uniqueKeysWithValues: NutrientField.allCases.map { field in
      (field, parseNutrientText(changes[field] ?? defaults[field] ?? ""))
    })
  }

  @Test func unchangedPlateCannotBeSaved() {
    let check = validateNutrients(fields: fields(), weightG: 250, current: current)
    #expect(check.formIssue == .unchanged)
    #expect(!check.canSave)
    #expect(check.calories == caloriesFromMacros(proteins: 20, fats: 10, carbohydrates: 40))
  }

  @Test func moreProteinRecalculatesCaloriesAndCanSave() {
    let check = validateNutrients(fields: fields([.protein: "30"]), weightG: 250, current: current)
    #expect(check.canSave)
    #expect(check.calories == 370)
    #expect(check.formIssue == nil)
  }

  @Test func sugarFiberAndSaturatedStayInsideTheirParents() {
    let check = validateNutrients(
      fields: fields([.sugar: "50", .fiber: "41", .saturated: "11"]),
      weightG: 250,
      current: current
    )
    #expect(check.fieldIssues[.sugar] == .sugar)
    #expect(check.fieldIssues[.fiber] == .fiber)
    #expect(check.fieldIssues[.saturated] == .saturated)
    #expect(!check.canSave)
  }

  @Test func precisionRangeWeightAndCalories() {
    #expect(
      validateNutrients(fields: fields([.protein: "9.25"]), weightG: 250, current: current)
        .fieldIssues[.protein] == .precision)
    #expect(
      validateNutrients(fields: fields([.protein: "501"]), weightG: 250, current: current)
        .fieldIssues[.protein] == .range)
    #expect(
      validateNutrients(fields: fields([.sodium: "10001"]), weightG: 250, current: current)
        .fieldIssues[.sodium] == .range)
    #expect(
      validateNutrients(fields: fields([.fat: "no"]), weightG: 250, current: current)
        .fieldIssues[.fat] == .number)

    let heavy = validateNutrients(
      fields: fields([
        .protein: "200", .fat: "200", .carbs: "200", .sugar: "0", .fiber: "0", .saturated: "0",
      ]),
      weightG: 250,
      current: current
    )
    #expect(heavy.formIssue == .weight)

    let huge = validateNutrients(
      fields: fields([
        .protein: "500", .fat: "500", .carbs: "500", .sugar: "0", .fiber: "0", .saturated: "0",
        .sodium: "0",
      ]),
      weightG: 0,
      current: current
    )
    #expect(huge.formIssue == .calories)
    #expect(huge.calories == 8500)
  }

  @Test func trailingDotIsPendingNotAnError() {
    let check = validateNutrients(fields: fields([.protein: "30."]), weightG: 250, current: current)
    #expect(check.pending)
    #expect(!check.canSave)
    #expect(check.fieldIssues[.protein] == nil)
  }

  @Test func oneDecimalUnderTenIsAllowed() {
    let check = validateNutrients(fields: fields([.fiber: "6.5"]), weightG: 250, current: current)
    #expect(check.canSave)
  }

  @Test func caloriesRoundHalfToEven() {
    #expect(caloriesFromMacros(proteins: 0.125, fats: 0, carbohydrates: 0) == 0)
    #expect(caloriesFromMacros(proteins: 0.375, fats: 0, carbohydrates: 0) == 2)
    #expect(caloriesFromMacros(proteins: 0.625, fats: 0, carbohydrates: 0) == 2)
    #expect(caloriesFromMacros(proteins: 0.875, fats: 0, carbohydrates: 0) == 4)
  }

  @Test func calorieBounds() {
    let one = validateNutrients(
      fields: fields([
        .protein: "0.2", .fat: "0", .carbs: "0", .sugar: "0", .fiber: "0", .saturated: "0",
        .sodium: "0",
      ]),
      weightG: 250,
      current: current
    )
    #expect(one.calories == 1)
    #expect(one.canSave)

    let over = validateNutrients(
      fields: fields([
        .protein: "125", .fat: "500", .carbs: "0.2", .sugar: "0", .fiber: "0", .saturated: "0",
        .sodium: "0",
      ]),
      weightG: 0,
      current: current
    )
    #expect(over.calories == 5001)
    #expect(over.formIssue == .calories)
  }

  @Test func formatPrefill() {
    #expect(formatNutrientInput(9.5) == "9.5")
    #expect(formatNutrientInput(9) == "9")
    #expect(formatNutrientInput(10) == "10")
    #expect(formatNutrientInput(10.0) == "10")
  }

  @Test func oldCachedMealDefaultsNutrientsEditedToFalse() throws {
    let json = """
    {"time":1,"name":"soup","calories":120,"weight":200,"ingredients":["soup"],"proteins":4,"fats":3,"carbohydrates":10,"sugar":1}
    """
    let product = try JSONDecoder().decode(Product.self, from: Data(json.utf8))
    #expect(product.nutrientsEdited == false)

    let stored = try ProductStorageService.product(fromCachedJSON: Data(json.utf8))
    #expect(stored.nutrientsEdited == false)

    let edited = """
    {"time":2,"name":"rice","calories":200,"weight":180,"ingredients":[],"nutrientsEdited":true,"proteins":8}
    """
    let flagged = try ProductStorageService.product(fromCachedJSON: Data(edited.utf8))
    #expect(flagged.nutrientsEdited)
  }

  @Test func nutrientOverrideUsesFieldTwelveAlone() throws {
    var request = Eater_ModifyFoodRecordRequest()
    request.time = 5
    request.userEmail = "a@b.c"
    request.percentage = 100
    var override = Eater_NutrientOverride()
    override.proteins = 30
    override.fats = 10
    override.carbohydrates = 40
    request.nutrientOverride = override

    let bytes = [UInt8](try request.serializedData())
    #expect(bytes.contains(0x62))
    #expect(!bytes.contains(0x50))
    #expect(!bytes.contains(0x5a))
    #expect(!bytes.contains(0x4d))

    let roundTrip = try Eater_ModifyFoodRecordRequest(serializedBytes: request.serializedData())
    #expect(roundTrip.hasNutrientOverride)
    #expect(roundTrip.nutrientOverride.proteins == 30)
    #expect(roundTrip.percentage == 100)
    #expect(!roundTrip.isTryManually)
    #expect(roundTrip.addedSugarTsp == 0)

    var dish = Dish()
    dish.nutrientsEdited = true
    #expect([UInt8](try dish.serializedData()) == [0x60, 0x01])

    let withGap = try Dish(serializedBytes: Data([0x50, 0x01, 0x60, 0x01]))
    #expect(withGap.nutrientsEdited)
  }
}
