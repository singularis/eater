import SwiftUI

/// Manual nutrient edit. Calories follow the macros. Save stays off until the server rules pass.
struct EditNutrientsSheet: View {
  let product: Product
  /// One attempt per tap. `true` means the server stored the numbers.
  let onSave: (NutrientValues, @escaping (Bool) -> Void) -> Void

  @Environment(\.dismiss) private var dismiss
  @FocusState private var focused: NutrientField?
  @State private var text: [NutrientField: String]
  @State private var saving = false
  @State private var confirmDiscard = false

  init(product: Product, onSave: @escaping (NutrientValues, @escaping (Bool) -> Void) -> Void) {
    self.product = product
    self.onSave = onSave
    let current = product.nutrientValues
    _text = State(initialValue: Dictionary(uniqueKeysWithValues: NutrientField.allCases.map { field in
      (field, formatNutrientInput(current.value(of: field)))
    }))
  }

  private var current: NutrientValues { product.nutrientValues }

  private var parsed: [NutrientField: NutrientFieldInput] {
    Dictionary(uniqueKeysWithValues: NutrientField.allCases.map { field in
      (field, parseNutrientText(text[field] ?? ""))
    })
  }

  private var check: NutrientCheck {
    validateNutrients(fields: parsed, weightG: product.weight, current: current)
  }

  private var caloriePreview: String {
    guard let calories = check.calories else { return "" }
    return loc("meal.nutrient.calories_preview", "Calories {old} -> {new}")
      .replacingOccurrences(of: "{old}", with: String(product.calories))
      .replacingOccurrences(of: "{new}", with: String(calories))
  }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          Text(loc("meal.nutrient.title", "Edit nutrients"))
            .font(.title3.weight(.semibold))
            .foregroundColor(AppTheme.textPrimary)

          Text(caloriePreview)
            .font(.subheadline)
            .foregroundColor(AppTheme.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minHeight: 20)

          if let form = check.formIssue, form == .weight || form == .calories || form == .unchanged {
            Text(issueText(form))
              .font(.caption)
              .foregroundColor(form == .unchanged ? AppTheme.textSecondary : AppTheme.danger)
              .fixedSize(horizontal: false, vertical: true)
          }

          ForEach(NutrientField.allCases, id: \.self) { field in
            fieldRow(field)
          }
        }
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .padding(.bottom, 8)
      }
      .scrollIndicators(.hidden)
      .safeAreaInset(edge: .bottom) {
        Button(action: save) {
          HStack(spacing: 8) {
            if saving {
              ProgressView()
                .progressViewStyle(CircularProgressViewStyle(tint: .white))
            }
            Text(loc("common.save", "Save"))
              .font(.body.weight(.semibold))
          }
        }
        .buttonStyle(PrimaryButtonStyle())
        .disabled(!check.canSave || saving)
        .opacity(check.canSave && !saving ? 1 : 0.55)
        .padding(.horizontal, 24)
        .padding(.bottom, 8)
      }
      .appSheetBackground()
      .presentationDetents([.medium, .large])
      .presentationDragIndicator(.visible)
      .interactiveDismissDisabled(dirty)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(loc("common.cancel", "Cancel")) {
            if dirty { confirmDiscard = true } else { dismiss() }
          }
        }
        ToolbarItemGroup(placement: .keyboard) {
          Spacer()
          Button(loc("common.done", "Done")) { focused = nil }
        }
      }
      .alert(
        loc("meal.nutrient.discard.title", "Discard changes?"),
        isPresented: $confirmDiscard
      ) {
        Button(loc("common.discard", "Discard"), role: .destructive) { dismiss() }
        Button(loc("common.cancel", "Cancel"), role: .cancel) {}
      } message: {
        Text(loc("meal.nutrient.discard.message", "The nutrients you typed will not be saved."))
      }
      .onChange(of: dirty) { _, isDirty in
        if !isDirty { confirmDiscard = false }
      }
    }
  }

  private var dirty: Bool {
    NutrientField.allCases.contains { field in
      (text[field] ?? "") != formatNutrientInput(current.value(of: field))
    }
  }

  private func fieldRow(_ field: NutrientField) -> some View {
    let issue = check.fieldIssues[field]
    let unit = field == .sodium ? loc("units.mg", "mg") : loc("units.g", "g")
    return VStack(alignment: .leading, spacing: 4) {
      Text(fieldLabel(field))
        .font(.subheadline.weight(.semibold))
        .foregroundColor(AppTheme.textPrimary)
      HStack(spacing: 8) {
        TextField("0", text: textBinding(field))
          .keyboardType(.decimalPad)
          .focused($focused, equals: field)
          .multilineTextAlignment(.trailing)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .appFormField()
          .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
              .stroke(issue == nil ? Color.clear : AppTheme.danger, lineWidth: 1)
          )
        Text(unit)
          .font(.subheadline.weight(.medium))
          .foregroundColor(AppTheme.textPrimary)
          .frame(minWidth: 36, alignment: .leading)
      }
      if let issue {
        Text(issueText(issue))
          .font(.caption)
          .foregroundColor(AppTheme.danger)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func textBinding(_ field: NutrientField) -> Binding<String> {
    Binding(
      get: { text[field] ?? "" },
      set: { text[field] = Self.filtered($0) }
    )
  }

  /// Digits, a dot, or a comma. Eight characters, same as Android.
  private static func filtered(_ raw: String) -> String {
    var out = ""
    for scalar in raw.unicodeScalars {
      if out.count >= 8 { break }
      let character = Character(scalar)
      if character == "." || character == "," || ("0"..."9").contains(character) {
        out.append(character)
      }
    }
    return out
  }

  private func save() {
    guard !saving, check.canSave, let values = nutrientValues(from: parsed) else { return }
    saving = true
    HapticsService.shared.select()
    onSave(values) { success in
      saving = false
      if success { dismiss() }
    }
  }

  private func fieldLabel(_ field: NutrientField) -> String {
    switch field {
    case .protein: return loc("meal.nutrient.protein", "Protein")
    case .fat: return loc("meal.nutrient.fat", "Fat")
    case .carbs: return loc("meal.nutrient.carbs", "Carbs")
    case .sugar: return loc("meal.nutrient.sugar", "Sugar")
    case .fiber: return loc("meal.nutrient.fiber", "Fiber")
    case .saturated: return loc("meal.nutrient.saturated", "Saturated fat")
    case .sodium: return loc("meal.nutrient.sodium", "Sodium")
    }
  }

  private func issueText(_ issue: NutrientIssue) -> String {
    switch issue {
    case .number:
      return loc("meal.nutrient.error.number", "Enter a number, 0 or more")
    case .range:
      return loc("meal.nutrient.error.range", "That is too high for one meal")
    case .precision:
      return loc("meal.nutrient.error.precision", "One decimal under 10, whole numbers from 10")
    case .sugar:
      return loc("meal.nutrient.error.sugar", "Sugar can't be more than carbs")
    case .fiber:
      return loc("meal.nutrient.error.fiber", "Fiber can't be more than carbs")
    case .saturated:
      return loc("meal.nutrient.error.saturated", "Saturated fat can't be more than fat")
    case .weight:
      return loc("meal.nutrient.error.weight", "Protein, fat and carbs weigh more than this dish")
    case .calories:
      return loc("meal.nutrient.error.calories", "Calories must be from 1 to 5000")
    case .unchanged:
      return loc("meal.nutrient.unchanged", "Nothing changed")
    }
  }
}
