import SwiftUI
import MolanziCore

/// The single, double and long press cells of one pressable control; a click selects that control and gesture.
struct GestureAssignmentStrip: View {
    @ObservedObject var model: AppModel
    let index: Int
    var body: some View {
        HStack(spacing: 4) {
            ForEach(AssignmentGesture.allCases) { gesture in
                let selected = model.selected == index && model.gesture == gesture
                let unset = model.action(index, gesture: gesture) == nil
                let title = unset ? model.l("Not set") : model.assignmentTitle(index, gesture: gesture)
                Button {
                    model.selected = index
                    model.gesture = gesture
                } label: {
                    VStack(spacing: 2) {
                        HStack(spacing: 4) {
                            Text(model.gestureTitle(gesture)).font(.system(size: 12, weight: .medium))
                            if model.hooks(index: index, gesture: gesture) != nil {
                                Image(systemName: "arrow.left.and.right").font(.system(size: 9, weight: .semibold))
                                    .accessibilityLabel(model.l("Has before or after actions"))
                            }
                        }.foregroundStyle(selected ? Palette.accent : Color.secondary)
                        Group {
                            if model.isInherited(index, gesture: gesture) {
                                Image(systemName: "arrowtriangle.down")
                                    .font(.system(size: 12, weight: .medium))
                            } else if model.isEmptyAction(index, gesture: gesture) {
                                Image(systemName: "xmark.square").font(.system(size: 14, weight: .medium))
                            } else { Text(title) }
                        }
                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Palette.accent : unset ? Color.secondary : Palette.text)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, 4).padding(.horizontal, 3)
                    .background(selected ? Palette.raised : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(!model.canEdit || (gesture == .doublePress && model.isLayerSwitch(index)))
                .help(model.gestureAssignmentHelp(index, gesture: gesture, title: model.label(index, gesture: gesture)))
                .accessibilityLabel(model.controlName(index) + " · " + model.gestureTitle(gesture))
                .accessibilityValue((model.isInherited(index, gesture: gesture) ? model.l("Inherited") : model.label(index, gesture: gesture)) + (selected ? model.l(", selected") : ""))
            }
        }
        .padding(4).frame(height: 54)
        .background(Palette.surface.opacity(0.65), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9)
            .stroke(model.selected == index ? Palette.accent.opacity(0.5) : .clear, lineWidth: 1))
        .overlay(alignment: .topTrailing) {
            if model.isDirty(index) {
                Circle().fill(Palette.accent).frame(width: 5, height: 5).padding(4)
            }
        }
    }
}

extension AppModel {
    /// A short title for a gesture cell: a library action shows its slot, everything else its label.
    func assignmentTitle(_ index: Int, gesture: AssignmentGesture = .press) -> String {
        if case .library(let id) = assignedAction(index, gesture: gesture),
           let item = libraryItems.first(where: { $0.id == id }), item.kind != "application" {
            return LibraryActionKind.prefix(for: item) + "\(item.slot)"
        }
        return label(index, gesture: gesture)
    }

    func gestureAssignmentHelp(_ index: Int, gesture: AssignmentGesture, title: String) -> String {
        if isInherited(index, gesture: gesture) { return l("Inherit the action from lower active layers.") }
        var help = lf("%@ · %@: %@", controlName(index), gestureTitle(gesture), title)
        if entries(index, gesture: gesture) != nil {
            help += " · " + actionBehaviorLabel(index: index, gesture: gesture)
        }
        return help
    }
}
