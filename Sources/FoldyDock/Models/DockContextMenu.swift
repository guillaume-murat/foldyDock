import Foundation

public enum DockContextMenuTarget: Equatable, Sendable {
    case folder(DockItem)
    case separator(DockItem)
    case rootApp(DockItem)
    case folderCapsuleSubApp(DockItem, folder: DockItem)
    case folderPopoverSubApp(DockItem, folder: DockItem)
    case installedApp(InstalledApp)
    case emptyDockArea(insertionIndex: Int)
    case calendarWidget
    case nowPlayingWidget
    case appLauncher
    case trash
}

public enum DockContextMenuRole: Equatable, Sendable {
    case standard
    case destructive
}

public enum DockContextMenuAction: Equatable, Sendable {
    case openFolder(DockItem)
    case renameFolder(DockItem)
    case dissolveFolder(UUID)
    case toggleFolderAppsVisibility(DockItem)
    case terminateFolderApps(DockItem)
    case deleteFolder(DockItem, requiresConfirmation: Bool)
    case deleteSeparator(UUID)
    case openNewFinderWindow(closeFolderPopover: Bool)
    case openApp(DockItem, closeFolderPopover: Bool)
    case toggleAppVisibility(DockItem, closeFolderPopover: Bool)
    case selectWindow(AppWindowInfo, app: DockItem, closeFolderPopover: Bool)
    case terminateApp(DockItem)
    case forceTerminateApp(DockItem)
    case revealInFinder(DockItem, closeFolderPopover: Bool)
    case togglePin(UUID)
    case removeFromFolder(subItemId: UUID, folderId: UUID)
    case launchInstalledApp(InstalledApp)
    case revealInstalledAppInFinder(URL)
    case pinInstalledApp(InstalledApp)
    case toggleAutohide
    case setAppearanceMode(AppearanceMode)
    case insertSeparator(at: Int)
    case createEmptyFolder(at: Int)
    case openSettings
    case quitFoldyDock
    case openCalendarApp
    case refreshCalendarWidget
    case hideCalendarWidget
    case activateNowPlayingSource
    case togglePlayPause
    case previousTrack
    case nextTrack
    case hideNowPlayingWidget
    case openApplicationsFolder
    case hideAppLauncher
    case openTrash
    case emptyTrash
    case hideTrash
}

public struct DockContextMenuButton: Equatable, Sendable {
    public let title: String
    public let systemImage: String
    public let role: DockContextMenuRole
    public let isDisabled: Bool
    public let isChecked: Bool
    public let action: DockContextMenuAction

    public init(
        title: String,
        systemImage: String,
        role: DockContextMenuRole = .standard,
        isDisabled: Bool = false,
        isChecked: Bool = false,
        action: DockContextMenuAction
    ) {
        self.title = title
        self.systemImage = systemImage
        self.role = role
        self.isDisabled = isDisabled
        self.isChecked = isChecked
        self.action = action
    }
}

public enum DockContextMenuItem: Equatable, Sendable {
    case button(DockContextMenuButton)
    case submenu(title: String, systemImage: String, items: [DockContextMenuButton])

    public static func button(
        title: String,
        systemImage: String,
        role: DockContextMenuRole = .standard,
        isDisabled: Bool = false,
        isChecked: Bool = false,
        action: DockContextMenuAction
    ) -> DockContextMenuItem {
        .button(DockContextMenuButton(
            title: title,
            systemImage: systemImage,
            role: role,
            isDisabled: isDisabled,
            isChecked: isChecked,
            action: action
        ))
    }
}

public struct DockContextMenuSection: Equatable, Sendable {
    public let items: [DockContextMenuItem]

    public init(items: [DockContextMenuItem]) {
        self.items = items
    }
}

/// Pure descriptor builder for all FoldyDock right-click context menus.
@MainActor
enum DockContextMenuBuilder {
    static func sections(for target: DockContextMenuTarget, in viewModel: DockViewModel) -> [DockContextMenuSection] {
        switch target {
        case .separator(let item):
            return [
                DockContextMenuSection(items: [
                    .button(
                        title: "Supprimer le séparateur du dock",
                        systemImage: "trash",
                        role: .destructive,
                        action: .deleteSeparator(item.id)
                    )
                ])
            ]

        case .folder(let folder):
            return folderSections(for: folder, in: viewModel)

        case .rootApp(let item):
            return appSections(
                item: item,
                includeOpenWhenRunning: false,
                closeFolderPopover: false,
                trailingSection: DockContextMenuSection(items: [
                    item.isPinned
                        ? .button(
                            title: "Supprimer l'application du dock",
                            systemImage: "pin.slash",
                            action: .togglePin(item.id)
                        )
                        : .button(
                            title: "Garder l'application dans le dock",
                            systemImage: "pin",
                            action: .togglePin(item.id)
                        )
                ]),
                separateTrailingSection: false,
                in: viewModel
            )

        case let .folderCapsuleSubApp(subApp, folder):
            let currentFolder = viewModel.resolvedFolder(for: folder)
            return appSections(
                item: subApp,
                includeOpenWhenRunning: true,
                closeFolderPopover: false,
                trailingSection: DockContextMenuSection(items: [
                    .button(
                        title: "Sortir « \(subApp.title) » du dossier « \(currentFolder.title) »",
                        systemImage: "arrow.up.right.square",
                        action: .removeFromFolder(subItemId: subApp.id, folderId: currentFolder.id)
                    ),
                    .button(
                        title: "Ouvrir le dossier « \(currentFolder.title) »",
                        systemImage: "folder",
                        action: .openFolder(currentFolder)
                    )
                ]),
                separateTrailingSection: true,
                in: viewModel
            )

        case let .folderPopoverSubApp(subApp, folder):
            let currentFolder = viewModel.resolvedFolder(for: folder)
            return appSections(
                item: subApp,
                includeOpenWhenRunning: true,
                closeFolderPopover: true,
                trailingSection: DockContextMenuSection(items: [
                    .button(
                        title: "Sortir « \(subApp.title) » du dossier « \(currentFolder.title) »",
                        systemImage: "arrow.up.right.square",
                        action: .removeFromFolder(subItemId: subApp.id, folderId: currentFolder.id)
                    )
                ]),
                separateTrailingSection: true,
                in: viewModel
            )

        case .installedApp(let app):
            return [
                DockContextMenuSection(items: [
                    .button(
                        title: "Ouvrir « \(app.name) »",
                        systemImage: "arrow.up.forward.app",
                        action: .launchInstalledApp(app)
                    ),
                    .button(
                        title: "Afficher « \(app.name) » dans le Finder",
                        systemImage: "folder",
                        action: .revealInstalledAppInFinder(app.url)
                    )
                ]),
                DockContextMenuSection(items: [
                    .button(
                        title: "Épingler à FoldyDock",
                        systemImage: "pin",
                        action: .pinInstalledApp(app)
                    )
                ])
            ]

        case .emptyDockArea(let insertionIndex):
            return emptyDockAreaSections(insertionIndex: insertionIndex, in: viewModel)

        case .calendarWidget:
            return [
                DockContextMenuSection(items: [
                    .button(
                        title: "Ouvrir Calendrier",
                        systemImage: "calendar",
                        action: .openCalendarApp
                    ),
                    .button(
                        title: "Actualiser",
                        systemImage: "arrow.clockwise",
                        action: .refreshCalendarWidget
                    )
                ]),
                DockContextMenuSection(items: [
                    .button(
                        title: "Masquer le widget calendrier",
                        systemImage: "eye.slash",
                        action: .hideCalendarWidget
                    )
                ])
            ]

        case .nowPlayingWidget:
            let isPlaying = viewModel.nowPlayingState.isPlaying
            return [
                DockContextMenuSection(items: [
                    .button(
                        title: "Ouvrir \(viewModel.nowPlayingSourceDisplayName)",
                        systemImage: "arrow.up.forward.app",
                        action: .activateNowPlayingSource
                    ),
                    .button(
                        title: isPlaying ? "Pause" : "Lecture",
                        systemImage: isPlaying ? "pause.fill" : "play.fill",
                        action: .togglePlayPause
                    ),
                    .button(
                        title: "Morceau précédent",
                        systemImage: "backward.fill",
                        action: .previousTrack
                    ),
                    .button(
                        title: "Morceau suivant",
                        systemImage: "forward.fill",
                        action: .nextTrack
                    )
                ]),
                DockContextMenuSection(items: [
                    .button(
                        title: "Masquer le widget musique",
                        systemImage: "eye.slash",
                        action: .hideNowPlayingWidget
                    )
                ])
            ]

        case .appLauncher:
            return [
                DockContextMenuSection(items: [
                    .button(
                        title: "Ouvrir le dossier Applications",
                        systemImage: "folder",
                        action: .openApplicationsFolder
                    )
                ]),
                DockContextMenuSection(items: [
                    .button(
                        title: "Paramètres FoldyDock…",
                        systemImage: "gearshape",
                        action: .openSettings
                    ),
                    .button(
                        title: "Masquer le lanceur d'applications",
                        systemImage: "eye.slash",
                        action: .hideAppLauncher
                    )
                ]),
                DockContextMenuSection(items: [
                    .button(
                        title: "Quitter FoldyDock",
                        systemImage: "power",
                        action: .quitFoldyDock
                    )
                ])
            ]

        case .trash:
            return [
                DockContextMenuSection(items: [
                    .button(
                        title: "Ouvrir la corbeille",
                        systemImage: "trash",
                        action: .openTrash
                    ),
                    .button(
                        title: "Vider la corbeille",
                        systemImage: "trash.slash",
                        role: .destructive,
                        isDisabled: viewModel.isTrashEmpty,
                        action: .emptyTrash
                    )
                ]),
                DockContextMenuSection(items: [
                    .button(
                        title: "Masquer la corbeille",
                        systemImage: "eye.slash",
                        action: .hideTrash
                    )
                ])
            ]
        }
    }

    private static func folderSections(for folder: DockItem, in viewModel: DockViewModel) -> [DockContextMenuSection] {
        let current = viewModel.resolvedFolder(for: folder)
        let primaryItems: [DockContextMenuItem] = [
            .button(
                title: "Ouvrir le dossier « \(current.title) »",
                systemImage: "folder",
                action: .openFolder(current)
            ),
            .button(
                title: "Renommer le dossier « \(current.title) »…",
                systemImage: "pencil",
                action: .renameFolder(current)
            ),
            .button(
                title: "Dissocier le dossier « \(current.title) »",
                systemImage: "rectangle.stack.badge.minus",
                action: .dissolveFolder(current.id)
            )
        ]

        var sections: [DockContextMenuSection] = [DockContextMenuSection(items: primaryItems)]

        let manageableRunning = viewModel.manageableRunningSubItems(for: current)
        if !manageableRunning.isEmpty {
            let allHidden = manageableRunning.allSatisfy { viewModel.isItemHidden($0) }
            sections.append(DockContextMenuSection(items: [
                .button(
                    title: allHidden
                        ? "Afficher les apps de « \(current.title) »"
                        : "Masquer les apps de « \(current.title) »",
                    systemImage: allHidden ? "eye" : "eye.slash",
                    action: .toggleFolderAppsVisibility(current)
                ),
                .button(
                    title: "Quitter toutes les apps de « \(current.title) »",
                    systemImage: "xmark.circle",
                    action: .terminateFolderApps(current)
                )
            ]))
        }

        sections.append(DockContextMenuSection(items: [
            .button(
                title: "Supprimer le dossier « \(current.title) » du dock",
                systemImage: "trash",
                role: .destructive,
                action: .deleteFolder(current, requiresConfirmation: viewModel.requiresDeleteConfirmation(for: current))
            )
        ]))
        return sections
    }

    private static func appSections(
        item: DockItem,
        includeOpenWhenRunning: Bool,
        closeFolderPopover: Bool,
        trailingSection: DockContextMenuSection,
        separateTrailingSection: Bool,
        in viewModel: DockViewModel
    ) -> [DockContextMenuSection] {
        var sections: [DockContextMenuSection] = []

        if item.isFinder {
            sections.append(DockContextMenuSection(items: [
                .button(
                    title: "Nouvelle fenêtre du Finder",
                    systemImage: "macwindow.badge.plus",
                    action: .openNewFinderWindow(closeFolderPopover: closeFolderPopover)
                )
            ]))
            sections.append(trailingSection)
            return sections
        }

        let running = viewModel.isItemRunning(item)
        var primaryItems: [DockContextMenuItem] = []

        if !running || includeOpenWhenRunning {
            primaryItems.append(.button(
                title: "Ouvrir « \(item.title) »",
                systemImage: "arrow.up.forward.app",
                action: .openApp(item, closeFolderPopover: closeFolderPopover)
            ))
        }

        if running {
            let hidden = viewModel.isItemHidden(item)
            primaryItems.append(.button(
                title: hidden ? "Afficher « \(item.title) »" : "Masquer « \(item.title) »",
                systemImage: hidden ? "eye" : "eye.slash",
                action: .toggleAppVisibility(item, closeFolderPopover: closeFolderPopover)
            ))

            let windows = viewModel.openWindows(for: item)
            if windows.count >= 2 {
                let windowButtons: [DockContextMenuButton] = windows.map { window in
                    DockContextMenuButton(
                        title: window.isMinimized ? "\(window.title) (minimisée)" : window.title,
                        systemImage: window.isMinimized ? "minus.square" : "macwindow",
                        isChecked: window.isMain && !window.isMinimized,
                        action: .selectWindow(window, app: item, closeFolderPopover: closeFolderPopover)
                    )
                }
                primaryItems.append(.submenu(
                    title: "Fenêtres",
                    systemImage: "macwindow.on.rectangle",
                    items: windowButtons
                ))
            }

            primaryItems.append(.button(
                title: "Quitter « \(item.title) »",
                systemImage: "xmark.circle",
                action: .terminateApp(item)
            ))
            primaryItems.append(.button(
                title: "Forcer à quitter « \(item.title) »",
                systemImage: "exclamationmark.octagon",
                role: .destructive,
                action: .forceTerminateApp(item)
            ))
        }

        if !primaryItems.isEmpty {
            sections.append(DockContextMenuSection(items: primaryItems))
        }

        var secondaryItems: [DockContextMenuItem] = [
            .button(
                title: "Afficher « \(item.title) » dans le Finder",
                systemImage: "folder",
                action: .revealInFinder(item, closeFolderPopover: closeFolderPopover)
            )
        ]

        if !trailingSection.items.isEmpty {
            if separateTrailingSection {
                sections.append(DockContextMenuSection(items: secondaryItems))
                sections.append(trailingSection)
            } else {
                secondaryItems.append(contentsOf: trailingSection.items)
                sections.append(DockContextMenuSection(items: secondaryItems))
            }
        } else {
            sections.append(DockContextMenuSection(items: secondaryItems))
        }

        return sections
    }

    private static func emptyDockAreaSections(insertionIndex: Int, in viewModel: DockViewModel) -> [DockContextMenuSection] {
        let appearanceButtons: [DockContextMenuButton] = [
            DockContextMenuButton(
                title: "Système (Auto)",
                systemImage: "circle.lefthalf.filled",
                isChecked: viewModel.config.appearanceMode == .system,
                action: .setAppearanceMode(.system)
            ),
            DockContextMenuButton(
                title: "Clair",
                systemImage: "sun.max",
                isChecked: viewModel.config.appearanceMode == .light,
                action: .setAppearanceMode(.light)
            ),
            DockContextMenuButton(
                title: "Sombre",
                systemImage: "moon",
                isChecked: viewModel.config.appearanceMode == .dark,
                action: .setAppearanceMode(.dark)
            )
        ]

        return [
            DockContextMenuSection(items: [
                .button(
                    title: viewModel.config.autohideEnabled
                        ? "Désactiver le masquage automatique"
                        : "Activer le masquage automatique",
                    systemImage: viewModel.config.autohideEnabled ? "dock.arrow.up.rectangle" : "dock.arrow.down.rectangle",
                    action: .toggleAutohide
                ),
                .submenu(
                    title: "Apparence",
                    systemImage: "paintbrush",
                    items: appearanceButtons
                )
            ]),
            DockContextMenuSection(items: [
                .button(
                    title: "Ajouter un séparateur vertical",
                    systemImage: "line.diagonal",
                    action: .insertSeparator(at: insertionIndex)
                ),
                .button(
                    title: "Créer un dossier vide",
                    systemImage: "folder.badge.plus",
                    action: .createEmptyFolder(at: insertionIndex)
                )
            ]),
            DockContextMenuSection(items: [
                .button(
                    title: "Paramètres FoldyDock…",
                    systemImage: "gearshape",
                    action: .openSettings
                ),
                .button(
                    title: "Quitter FoldyDock",
                    systemImage: "power",
                    action: .quitFoldyDock
                )
            ])
        ]
    }
}
