import AppIntents
import SwiftUI
import WidgetKit

@main
struct TratisControls: WidgetBundle {
    var body: some Widget { UnlockDoorControl() }
}

/// A Control Center / Lock Screen / Action Button control that unlocks one chosen favorite.
struct UnlockDoorControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        AppIntentControlConfiguration(kind: "com.tristankreindler.Tratis.Controls.unlock", intent: ChooseDoorIntent.self) { config in
            ControlWidgetButton(action: UnlockDoorIntent(door: config.door)) {
                Label(config.door?.title ?? "Choose Door", systemImage: config.door?.symbol ?? "lock")
            }
        }
        .displayName("Unlock Door")
        .description("Opens one of your favorite doors.")
        .promptsForUserConfiguration()
    }
}

struct ChooseDoorIntent: ControlConfigurationIntent {
    static let title: LocalizedStringResource = "Choose Door"
    @Parameter(title: "Door") var door: FavoriteDoorEntity?
}
