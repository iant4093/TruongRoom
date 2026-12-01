import AppKit
import PhotoApplication
import PhotoContracts
import PhotoDomain
import SwiftUI
import UniformTypeIdentifiers

/// The Library's left-panel sources in Lightroom order (S19b; S19 brief section 4; document 33):
/// **Catalog** (All Photographs, Quick Collection, Previous Import), **Folders** (each root by its
/// display name, never a full path, with an availability badge and counts) and **Collections**
/// (sets, collections and smart collections sorted by name, with counts; the target collection
/// is marked "+"). A click shows the source in the grid; context menus carry the commands; photos
/// dragged from the grid drop onto a collection or the quick collection.
///
/// Nothing is color-only: the selected row is filled and reports "selected"; badges are words.
struct SourcesPanelView: View {
    let sources: SourcesPanelController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CatalogSectionView(sources: sources)
            FoldersSectionView(sources: sources)
            CollectionsSectionView(sources: sources)
            notices
            facts
        }
    }

    @ViewBuilder
    private var notices: some View {
        if let notice = sources.collections.notice {
            NoticeLine(text: notice, identifier: "library.organization.notice") { sources.collections.dismissNotice() }
        }
        if let notice = sources.folders.notice {
            NoticeLine(text: notice, identifier: "library.folders.notice") { sources.folders.dismissNotice() }
        }
        if let busy = sources.folders.busy {
            Text(busy)
                .font(Theme.secondaryFont)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .accessibilityIdentifier("library.folders.busy")
        }
    }

    /// The durable state of organization commands, as accessibility values without visible text
    /// (the UI tests wait on them; the independent verifier checks the catalog itself).
    private var facts: some View {
        HStack(spacing: 0) {
            fact("library.organizationState", "Collections save state", sources.collections.state.accessibilityValue)
            fact("library.folderOutcome", "Last folder command", sources.folders.lastOutcome)
            fact("library.includeSubfolders", "Include photos from subfolders", sources.includeSubfolders ? "on" : "off")
            fact("library.targetCollection", "Target collection", sources.collections.snapshot.targetName)
            fact("library.undoTop", "Library undo", sources.collections.undoTops.undo?.menuLabel ?? "none")
            fact("library.redoTop", "Library redo", sources.collections.undoTops.redo?.menuLabel ?? "none")
        }
    }

    private func fact(_ identifier: String, _ label: String, _ value: String) -> some View {
        Color.clear
            .frame(width: 1, height: 1)
            .accessibilityElement()
            // A role trait: without one SwiftUI exposes AXUnknown and drops the value (B2-A lease 9).
            .accessibilityAddTraits(.isStaticText)
            .accessibilityIdentifier(identifier)
            .accessibilityLabel(label)
            .accessibilityValue(value)
    }
}

/// A nonmodal note with Dismiss.
struct NoticeLine: View {
    let text: String
    let identifier: String
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(text)
                .font(Theme.secondaryFont)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(identifier)
                .accessibilityValue(text)
            Button("Dismiss", action: dismiss)
                .buttonStyle(.link)
                .font(Theme.secondaryFont)
                .accessibilityIdentifier(identifier + ".dismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

/// One row of a source list: an optional disclosure triangle, a symbol, the name, a word badge
/// and the photo count. The whole row is one button for accessibility and UI automation.
struct SourceRow<MenuContent: View>: View {
    let identifier: String
    let title: String
    let symbol: String
    var count: Int?
    var badge: String?
    var indent = 0
    var selected = false
    /// nil: not expandable; true: open; false: closed.
    var expanded: Bool?
    var onToggle: (() -> Void)?
    var help: String?
    let action: () -> Void
    @ViewBuilder let menu: () -> MenuContent

    var body: some View {
        HStack(spacing: 4) {
            if let expanded {
                Button {
                    onToggle?()
                } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 12, height: 18)
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
            } else {
                Color.clear.frame(width: 12, height: 18)
            }
            Image(systemName: symbol)
                .font(.system(size: 11))
                .frame(width: 16)
                .foregroundStyle(.secondary)
            Text(title)
                .lineLimit(1)
                .truncationMode(.middle)
            if let badge {
                Text(badge)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            Spacer(minLength: 2)
            if let count {
                Text("\(count)")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .font(Theme.secondaryFont)
        .padding(.leading, CGFloat(6 + indent * 12))
        .padding(.trailing, 10)
        .frame(height: 22)
        .background(selected ? Color.accentColor.opacity(0.28) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
        .contextMenu { menu() }
        .help(help ?? title)
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier(identifier)
        .accessibilityLabel(title)
        .accessibilityValue(accessibilityText)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { action() }
        .accessibilityAction(named: "Expand or Collapse") { onToggle?() }
    }

    /// "12 photos, selected, target collection".
    private var accessibilityText: String {
        var parts: [String] = []
        if let count { parts.append(count == 1 ? "1 photo" : "\(count) photos") }
        if selected { parts.append("selected") }
        if let badge { parts.append(badge == "+" ? "target collection" : badge.lowercased()) }
        if let expanded { parts.append(expanded ? "expanded" : "collapsed") }
        return parts.joined(separator: ", ")
    }
}

// MARK: Catalog

struct CatalogSectionView: View {
    let sources: SourcesPanelController

    var body: some View {
        let snapshot = sources.collections.snapshot
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionHeader(title: "Catalog")
            SourceRow(
                identifier: "library.source.all", title: "All Photographs", symbol: "photo.on.rectangle", count: snapshot.allPhotographsCount,
                selected: sources.isSelected(.allPhotographs), action: { sources.select(.allPhotographs) }, menu: { EmptyView() }
            )
            SourceRow(
                identifier: "library.source.quick", title: CollectionName.quickCollection, symbol: "circle.dashed", count: snapshot.quickCount,
                badge: snapshot.targetID == nil ? "+" : nil, selected: sources.isSelected(.quickCollection),
                help: "Press B to add the selected photos to the target collection (⌘B shows this)",
                action: { sources.select(.quickCollection) },
                menu: {
                    Button("Save Quick Collection…") { sources.presentSaveQuickCollection() }
                        .disabled(snapshot.quickCount == 0)
                    Button("Clear Quick Collection") { sources.clearQuickCollection() }
                        .disabled(snapshot.quickCount == 0)
                    Divider()
                    Button("Set as Target Collection") { sources.setTarget(nil) }
                        .disabled(snapshot.targetID == nil)
                }
            )
            .onDrop(of: [UTType.utf8PlainText, UTType.plainText], isTargeted: nil) { _ in
                sources.dropDraggedPhotos(on: nil)
            }
            SourceRow(
                identifier: "library.source.previousImport", title: "Previous Import", symbol: "square.and.arrow.down",
                count: snapshot.previousImportCount, selected: sources.isSelected(.previousImport),
                action: { sources.select(.previousImport) }, menu: { EmptyView() }
            )
            Divider().padding(.top, 6)
        }
    }
}

// MARK: Folders

struct FoldersSectionView: View {
    let sources: SourcesPanelController

    var body: some View {
        let roots = sources.folders.snapshot.roots
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionHeader(title: "Folders")
            if roots.isEmpty {
                Text(sources.collections.isAvailable ? "No folders yet. Import photos to see their folders here."
                    : (sources.collections.isCatalogOpen ? "This catalog needs a format upgrade for folders and collections" : "No catalog open"))
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            } else {
                ForEach(roots) { root in
                    FolderNodeView(sources: sources, root: root, node: root.tree, depth: 0)
                }
            }
            Divider().padding(.top, 6)
        }
    }
}

/// One folder and, when open, its subfolders.
struct FolderNodeView: View {
    let sources: SourcesPanelController
    let root: FolderRoot
    let node: FolderNode
    let depth: Int

    private var isRoot: Bool { node.path.isEmpty }
    private var isOpen: Bool { !sources.collapsedFolders.contains(node.id) }
    private var writable: Bool { sources.folders.isWritable }

    /// "Offline" (the root cannot be reached), "Missing" (the folder is not on disk) or nil.
    private var badge: String? {
        if sources.folders.unavailableRoots.contains(root.rootID) { return isRoot ? "Offline" : nil }
        return sources.folders.missingFolders[root.rootID]?.contains(node.path) == true ? "Missing" : nil
    }

    private var identifier: String {
        isRoot ? "library.folder.\(root.displayName)" : "library.folder.\(root.displayName)/\(node.path)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SourceRow(
                identifier: identifier, title: node.name, symbol: isRoot ? "externaldrive" : "folder",
                count: sources.includeSubfolders ? node.totalCount : node.directCount, badge: badge, indent: depth,
                selected: sources.isSelected(.folder(root: root.rootID, path: node.path, includeSubfolders: true)),
                expanded: node.children.isEmpty ? nil : isOpen, onToggle: { sources.toggleCollapsed(folder: node.id) },
                action: { sources.select(.folder(root: root.rootID, path: node.path, includeSubfolders: sources.includeSubfolders)) },
                menu: { menu }
            )
            if isOpen {
                ForEach(node.children) { child in
                    FolderNodeView(sources: sources, root: root, node: child, depth: depth + 1)
                }
            }
        }
    }

    @ViewBuilder
    private var menu: some View {
        // S19d: compares the folder with the catalog first; nothing changes before the dialog.
        Button("Synchronize Folder…") { sources.synchronizeFolder(root: root.rootID, path: node.path) }
            .disabled(!writable || badge != nil)
        Divider()
        if !isRoot {
            Button("Rename…") { sources.presentFolderRename(root: root.rootID, path: node.path) }
                .disabled(!writable)
            Button("Move…") { sources.presentFolderMove(root: root.rootID, path: node.path) }
                .disabled(!writable)
        }
        Button("New Subfolder…") { sources.presentNewSubfolder(root: root.rootID, parent: node.path) }
            .disabled(!writable)
        Button("Locate Missing Folder…") { sources.locateMissingFolder(root: root.rootID, path: node.path) }
            .disabled(!writable || badge == nil)
        Button("Show in Finder") { sources.showInFinder(root: root.rootID, path: node.path) }
            .disabled(badge != nil)
        Divider()
        Button("Remove from Catalog…") { sources.removeFolderFromCatalog(root: root.rootID, path: node.path) }
            .disabled(!writable || node.totalCount == 0)
    }
}

// MARK: Collections

struct CollectionsSectionView: View {
    let sources: SourcesPanelController

    var body: some View {
        let snapshot = sources.collections.snapshot
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                PanelSectionHeader(title: "Collections")
                Menu {
                    Button("Create Collection…") { sources.presentCreate(.manual) }
                    Button("Create Smart Collection…") { sources.presentCreate(.smart) }
                    Button("Create Collection Set…") { sources.presentCreate(.set) }
                } label: {
                    Image(systemName: "plus")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .padding(.trailing, 10)
                .disabled(sources.collections.blockedReason != nil)
                .help("Create a collection, smart collection or collection set")
                .accessibilityIdentifier("library.collections.add")
                .accessibilityLabel("Create collection")
            }
            if snapshot.collections.isEmpty {
                Text(sources.collections.isAvailable ? "No collections"
                    : (sources.collections.isCatalogOpen ? "This catalog needs a format upgrade for collections" : "No catalog open"))
                    .font(Theme.secondaryFont)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            } else {
                ForEach(snapshot.children(of: nil)) { record in
                    CollectionNodeView(sources: sources, record: record, depth: 0)
                }
            }
            Divider().padding(.top, 6)
        }
    }
}

/// One collection, smart collection or set and, when a set is open, what it holds.
struct CollectionNodeView: View {
    let sources: SourcesPanelController
    let record: CollectionRecord
    let depth: Int

    private var snapshot: CollectionsSnapshot { sources.collections.snapshot }
    private var isOpen: Bool { !sources.collapsedSets.contains(record.id) }
    private var isTarget: Bool { snapshot.targetID == record.id }

    private var symbol: String {
        switch record.kind {
        case .set: "archivebox"
        case .manual, .quick: "rectangle.stack"
        case .smart: "gearshape"
        }
    }

    private var badge: String? {
        // ADR-115 area review finding 10b: a set with an unreadable smart collection inside is partly shown.
        if record.kind == .set, snapshot.unreadableSmart(inside: record.id) != nil { return "Partly shown" }
        return switch record.ruleState {
        case .needsNewerBuild: "Needs newer version"
        case .damaged: "Unreadable rule"
        case .none, .readable: isTarget ? "+" : nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row
            if record.kind == .set, isOpen {
                ForEach(snapshot.children(of: record.id)) { child in
                    CollectionNodeView(sources: sources, record: child, depth: depth + 1)
                }
            }
        }
    }

    @ViewBuilder
    private var row: some View {
        let base = SourceRow(
            identifier: "library.collection.\(record.name)", title: record.name, symbol: symbol, count: record.photoCount, badge: badge,
            indent: depth, selected: sources.isSelected(.collection(record.id)),
            expanded: record.kind == .set ? isOpen : nil, onToggle: { sources.toggleCollapsed(set: record.id) },
            // A click shows the row's photos, a set's included (the union of what is inside it, as
            // in Lightroom); only the disclosure triangle opens and closes a set.
            action: { sources.select(.collection(record.id)) },
            menu: { menu }
        )
        if record.kind == .manual {
            base.onDrop(of: [UTType.utf8PlainText, UTType.plainText], isTargeted: nil) { _ in
                sources.dropDraggedPhotos(on: record.id)
            }
        } else {
            base
        }
    }

    @ViewBuilder
    private var menu: some View {
        switch record.kind {
        case .set:
            Button("Create Collection…") { sources.presentCreate(.manual, parent: record.id) }
            Button("Create Smart Collection…") { sources.presentCreate(.smart, parent: record.id) }
            Button("Create Collection Set…") { sources.presentCreate(.set, parent: record.id) }
            Divider()
        case .manual:
            Button(isTarget ? "Target Collection ✓" : "Set as Target Collection") { sources.setTarget(record.id) }
                .disabled(isTarget)
            Button("Add Selected Photos") { sources.add(sources.frozenTargets(), to: record.id) }
            Divider()
        case .smart:
            Button("Edit Smart Collection…") { sources.presentEditSmart(record.id) }
                .disabled(record.ruleState == .needsNewerBuild)
            Divider()
        case .quick:
            EmptyView()
        }
        Button("Rename…") { sources.presentRename(record.id) }
        Menu("Move to") {
            if record.parentID != nil {
                Button("Top Level") { sources.moveCollection(record.id, under: nil) }
            }
            ForEach(snapshot.collections.filter { $0.kind == .set && $0.id != record.parentID && snapshot.canMove(record.id, under: $0.id) }
                .sorted(by: CollectionsSnapshot.nameOrder)) { target in
                Button(target.name) { sources.moveCollection(record.id, under: target.id) }
            }
        }
        Button("Delete…") { sources.delete(record.id) }
    }
}
