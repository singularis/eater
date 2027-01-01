import SwiftUI

/// Protein, fat, carbs, and the nutrients the server sent for one dish.
/// A zero row stays hidden. The block stays when it can be edited, including a meal with nothing filled in.
struct MealNutritionSection: View {
  let product: Product
  var onEdit: (() -> Void)? = nil

  var body: some View {
    let rows = Self.rows(for: product)
    let showBlock = onEdit != nil || product.nutrientsEdited || !rows.isEmpty
    if !showBlock {
      EmptyView()
    } else if let onEdit {
      Button {
        HapticsService.shared.select()
        onEdit()
      } label: {
        block(rows)
      }
      .buttonStyle(.plain)
      .frame(maxWidth: .infinity, alignment: .leading)
    } else {
      block(rows)
    }
  }

  private func block(_ rows: [NutrientRow]) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      if onEdit != nil || product.nutrientsEdited {
        HStack(alignment: .firstTextBaseline) {
          if product.nutrientsEdited {
            Text(loc("meal.nutrient.edited", "Edited by you"))
              .font(.subheadline)
              .foregroundColor(AppTheme.textSecondary)
          }
          Spacer(minLength: 8)
          if onEdit != nil {
            Text(
              rows.isEmpty
                ? loc("meal.nutrient.add", "Add nutrients")
                : loc("meal.nutrient.edit", "Edit")
            )
            .font(.body.weight(.semibold))
            .foregroundColor(AppTheme.accent)
          }
        }
      }
      ForEach(rows) { row in
        NutrientBar(row: row, indent: false)
        ForEach(row.children) { child in
          NutrientBar(row: child, indent: true)
        }
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(AppTheme.surfaceAlt)
    .clipShape(RoundedRectangle(cornerRadius: AppTheme.smallRadius, style: .continuous))
    .contentShape(Rectangle())
  }

  private static func rows(for product: Product) -> [NutrientRow] {
    let targets = DishNutrientTargets.current()
    let grams = loc("units.g", "g")
    let mg = loc("units.mg", "mg")
    return [
      NutrientRow(
        label: loc("meal.nutrient.protein", "Protein"),
        amount: product.proteins,
        target: targets.protein,
        unit: grams
      ),
      NutrientRow(
        label: loc("meal.nutrient.fat", "Fat"),
        amount: product.fats,
        target: targets.fat,
        unit: grams,
        children: [
          NutrientRow(
            label: loc("meal.nutrient.saturated", "Saturated fat"),
            amount: product.saturatedFat,
            target: targets.saturatedFat,
            unit: grams
          )
        ]
      ),
      NutrientRow(
        label: loc("meal.nutrient.carbs", "Carbs"),
        amount: product.carbohydrates,
        target: targets.carbs,
        unit: grams,
        children: [
          NutrientRow(
            label: loc("meal.nutrient.sugar", "Sugar"),
            amount: product.sugar,
            target: targets.sugarMax,
            unit: grams
          ),
          NutrientRow(
            label: loc("meal.nutrient.fiber", "Fiber"),
            amount: product.fiber,
            target: targets.fiber,
            unit: grams
          ),
        ]
      ),
      NutrientRow(
        label: loc("meal.nutrient.sodium", "Sodium"),
        amount: product.sodiumMg,
        target: targets.sodiumMg,
        unit: mg
      ),
    ].compactMap { $0.visibleOrNull() }
  }
}

private struct DishNutrientTargets {
  let protein: Double
  let fat: Double
  let carbs: Double
  let sugarMax: Double
  let fiber: Double
  let saturatedFat: Double
  let sodiumMg: Double

  /// Same daily split as Android: protein 20%, fat 30%, carbs 50%.
  /// Sugar stays at 40g, fiber at 30g, sodium at 2300mg. Saturated fat is 10% of calories.
  static func current() -> DishNutrientTargets {
    let stored = CalorieLimitsStorageService.shared.load()?.softLimit
      ?? UserDefaults.standard.integer(forKey: "softLimit")
    let kcal = stored > 0 ? stored : 1900
    let k = Double(kcal)
    return DishNutrientTargets(
      protein: (k * 0.20) / 4.0,
      fat: (k * 0.30) / 9.0,
      carbs: (k * 0.50) / 4.0,
      sugarMax: 40,
      fiber: 30,
      saturatedFat: (k * 0.10) / 9.0,
      sodiumMg: 2300
    )
  }
}

private struct NutrientRow: Identifiable {
  let label: String
  let amount: Double
  let target: Double
  let unit: String
  var children: [NutrientRow] = []

  var id: String { label }

  func visibleOrNull() -> NutrientRow? {
    let shown = children.filter { $0.amount > 0 }
    if amount <= 0, shown.isEmpty { return nil }
    var copy = self
    copy.children = shown
    return copy
  }
}

private struct NutrientBar: View {
  let row: NutrientRow
  let indent: Bool

  var body: some View {
    let fraction = row.target <= 0 ? 0 : min(1, row.amount / row.target)
    let percent = row.target <= 0 ? 0 : Int((row.amount / row.target * 100).rounded())
    VStack(alignment: .leading, spacing: 3) {
      HStack(alignment: .firstTextBaseline) {
        Text(row.label)
          .font(indent ? .subheadline : .body)
          .fontWeight(indent ? .regular : .semibold)
          .foregroundColor(indent ? AppTheme.textSecondary : AppTheme.textPrimary)
        Spacer(minLength: 8)
        Text("\(formatAmount(row.amount))\(row.unit) · \(percent)%")
          .font(.subheadline)
          .foregroundColor(AppTheme.textSecondary)
      }
      Color.clear
        .frame(height: 4)
        .frame(maxWidth: .infinity)
        .background(AppTheme.textSecondary.opacity(0.15))
        .overlay(alignment: .leading) {
          GeometryReader { proxy in
            AppTheme.accent.frame(width: proxy.size.width * CGFloat(fraction))
          }
        }
        .clipShape(Capsule())
    }
    .padding(.leading, indent ? 12 : 0)
    .padding(.top, 4)
  }

  private func formatAmount(_ value: Double) -> String {
    if value >= 10 {
      return String(Int(value.rounded()))
    }
    return String(format: "%.1f", value)
  }
}
