import AppState
import LibraryUI
import StudioUI
import SwiftUI

extension StudioSlots {
    static func app(_ model: AppModel, _ session: LibrarySession?) -> StudioSlots {
        StudioSlots(
            addPanel: { AnyView(AddPanel()) }, recorder: { AnyView(RecorderView()) }, ideaDetail: { AnyView(IdeaDetailView(detail: $0)) },
            researchHome: { AnyView(ResearchHomeView()) }, settings: { AnyView(SettingsView()) },
            firstRun: {
                let needsFolder = session.map { !$0.isOpen } ?? false
                return AnyView(FirstRunView(folderStep: needsFolder ? AnyView(FolderStep().environment(session)) : nil) { model.showsFirstRun = false })
            }
        )
    }
}
