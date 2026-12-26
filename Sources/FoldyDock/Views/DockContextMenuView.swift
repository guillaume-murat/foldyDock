import SwiftUI
import AppKit

/// Shared SwiftUI renderer for context menu descriptors produced by `DockViewModel`.
public struct DockContextMenuView: View {
    @ObservedObject var viewModel: DockViewModel
    public let target: DockContextMenuTarget

    private static let dockAnimation = Animation.spring(response: 0.32, dampingFraction: 0.78)

    public init(viewModel: DockViewModel, target: DockContextMenuTarget) {
        self.viewModel = viewModel
        self.target = target
    }

    public var body: some View {
        let sections = viewModel.contextMenuSections(for: target).filter { !$0.items.isEmpty }
        ForEach(Array(sections.enumerated()), id: \.offset) { sectionIndex, section in
            if sectionIndex > 0 {
                Divider()
            }
            ForEach(Array(section.items.enumerated()), id: \.offset) { _, menuItem in
                render(menuItem)
            }
        }
    }

    @ViewBuilder
    private func render(_ item: DockContextMenuItem) -> some View {
        switch item {
        case .button(let button):
            renderButton(button)
        case let .submenu(title, systemImage, children):
            Menu {
                ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                    renderButton(child)
                }
            } label: {
                Label(title, systemImage: systemImage)
            }
        }
    }

    private func renderButton(_ button: DockContextMenuButton) -> some View {
        Button(role: button.role == .destructive ? .destructive : nil) {
            handle(button.action)
        } label: {
            Label(button.title, systemImage: button.isChecked ? "checkmark" : button.systemImage)
        }
        .disabled(button.isDisabled)
    }

    private func handle(_ action: DockContextMenuAction) {
        switch action {
        case .renameFolder(let folder):
            Self.showRenameFolderAlert(for: folder, viewModel: viewModel)
        case .deleteFolder(let folder, requiresConfirmation: true):
            Self.confirmDeleteFolder(folder, viewModel: viewModel)
        case .quitFoldyDock:
            NSApp.terminate(nil)
        case .insertSeparator, .createEmptyFolder, .hideNowPlayingWidget, .hideAppLauncher, .hideTrash:
            withAnimation(Self.dockAnimation) {
                viewModel.performContextMenuAction(action)
            }
        default:
            viewModel.performContextMenuAction(action)
        }
    }

    private static func showRenameFolderAlert(for folder: DockItem, viewModel: DockViewModel) {
        let alert = NSAlert()
        alert.messageText = "Renommer le dossier"
        alert.informativeText = "Entrez le nouveau nom pour le dossier « \(folder.title) » :"
        alert.addButton(withTitle: "Enregistrer")
        alert.addButton(withTitle: "Annuler")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        input.stringValue = folder.title
        alert.accessoryView = input
        if alert.runModal() == .alertFirstButtonReturn {
            viewModel.renameFolder(folderId: folder.id, newTitle: input.stringValue)
        }
    }

    private static func confirmDeleteFolder(_ folder: DockItem, viewModel: DockViewModel) {
        let count = folder.subItems?.count ?? 0
        let appLabel = count > 1 ? "\(count) applications" : "1 application"
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Supprimer le dossier « \(folder.title) » du dock ?"
        alert.informativeText = "Ce dossier contient \(appLabel). Les applications resteront installées sur votre Mac, mais le dossier sera retiré du dock."
        let deleteButton = alert.addButton(withTitle: "Supprimer le dossier")
        deleteButton.hasDestructiveAction = true
        alert.addButton(withTitle: "Annuler")
        if alert.runModal() == .alertFirstButtonReturn {
            viewModel.removeItem(itemId: folder.id)
        }
    }
}
