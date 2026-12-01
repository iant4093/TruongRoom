import AppKit
import PhotoApplication
import PhotoDomain

/// Builds the native menu bar in code (no storyboard).
///
/// Only standard application, editing and window items plus workspace navigation exist.
/// There is deliberately no Print/Page Setup and no Map, Book, Slideshow, Print, Web,
/// AI-culling, Lens Blur or generative item (ADR-017/032/033). Items appear only when they
/// do something; S02 added the catalog commands, S03 Import, S04 the Develop zoom items.
@MainActor
enum MainMenu {
    static let openRecentIdentifier = "menu.file.openRecent"

    static func build(appName: String = "TruongRoom") -> NSMenu {
        let mainMenu = NSMenu(title: "Main Menu")
        mainMenu.addItem(submenuItem(applicationMenu(appName: appName)))
        mainMenu.addItem(submenuItem(fileMenu()))
        mainMenu.addItem(submenuItem(editMenu()))
        // S19b: Library (collections, the quick and target collections, Remove from Catalog).
        mainMenu.addItem(submenuItem(SourcesPanelMenu.shared.libraryMenu()))
        mainMenu.addItem(submenuItem(photoMenu()))
        // S19c: Metadata ▸ Add Keywords… ⌘K, New Keyword…, Edit Metadata Templates….
        let metadata = submenuItem(MetadataMenuCommands.shared.menu())
        metadata.identifier = NSUserInterfaceItemIdentifier(MetadataMenuCommands.menuIdentifier)
        mainMenu.addItem(metadata)
        mainMenu.addItem(submenuItem(developMenu()))
        mainMenu.addItem(submenuItem(viewMenu()))
        let window = windowMenu()
        mainMenu.addItem(submenuItem(window))
        let help = NSMenu(title: "Help")
        mainMenu.addItem(submenuItem(help))
        NSApplication.shared.windowsMenu = window
        NSApplication.shared.helpMenu = help
        return mainMenu
    }

    private static func submenuItem(_ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    private static func item(
        _ title: String,
        _ action: Selector?,
        _ key: String = "",
        _ modifiers: NSEvent.ModifierFlags = [.command]
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        if !key.isEmpty { item.keyEquivalentModifierMask = modifiers }
        return item
    }

    private static func applicationMenu(appName: String) -> NSMenu {
        let menu = NSMenu(title: appName)
        menu.addItem(item("About \(appName)", #selector(AppDelegate.showAboutPanel(_:))))
        // ADR-157: user-clicked updater; no automatic, scheduled or launch check exists.
        let checkForUpdates = item("Check for Updates…", #selector(AppDelegate.checkForUpdates(_:)))
        checkForUpdates.identifier = NSUserInterfaceItemIdentifier("menu.app.checkForUpdates")
        menu.addItem(checkForUpdates)
        // S21a: the notices of the bundled third-party code (Resources/Licenses; document 25).
        let acknowledgements = item("Acknowledgements…", #selector(AppDelegate.showAcknowledgements(_:)))
        acknowledgements.identifier = NSUserInterfaceItemIdentifier("menu.app.acknowledgements")
        menu.addItem(acknowledgements)
        // S18b: Settings ▸ Camera Defaults (which camera models start new photos with their look).
        let cameraDefaults = item("Camera Defaults…", #selector(AppDelegate.showCameraDefaults(_:)))
        cameraDefaults.identifier = NSUserInterfaceItemIdentifier("menu.app.cameraDefaults")
        menu.addItem(cameraDefaults)
        // ADR-142: Settings ▸ Lens Profiles (find Adobe's lens profiles on this Mac, import LCP files, remove them).
        let lensProfiles = item("Lens Profiles…", #selector(AppDelegate.showLensProfiles(_:)))
        lensProfiles.identifier = NSUserInterfaceItemIdentifier("menu.app.lensProfiles")
        menu.addItem(lensProfiles)
        menu.addItem(.separator())
        let services = NSMenu(title: "Services")
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        servicesItem.submenu = services
        NSApplication.shared.servicesMenu = services
        menu.addItem(servicesItem)
        menu.addItem(.separator())
        menu.addItem(item("Hide \(appName)", #selector(NSApplication.hide(_:)), "h"))
        menu.addItem(item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]))
        menu.addItem(item("Show All", #selector(NSApplication.unhideAllApplications(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Quit \(appName)", #selector(NSApplication.terminate(_:)), "q"))
        return menu
    }

    private static func fileMenu() -> NSMenu {
        let menu = NSMenu(title: "File")
        // Catalog commands (document 02). New Catalog… has no shortcut, as in Lightroom
        // Classic, whose ⌘N/⌘⇧N belong to collections, snapshots and presets. Open Catalog… shows
        // ⇧⌘O, Lightroom Classic's macOS key (keymap pass row 9.5, ADR-090.3); ⌘O, the macOS habit
        // that Lightroom leaves unused, stays as a hidden alternate item (a different key
        // equivalent, so the one-item-per-key rule of macOS 27's AppKit holds).
        let newCatalog = item("New Catalog…", #selector(AppDelegate.newCatalog(_:)))
        newCatalog.identifier = NSUserInterfaceItemIdentifier("menu.file.newCatalog")
        menu.addItem(newCatalog)
        let openCatalog = item("Open Catalog…", #selector(AppDelegate.openCatalog(_:)), "o", [.command, .shift])
        openCatalog.identifier = NSUserInterfaceItemIdentifier("menu.file.openCatalog")
        menu.addItem(openCatalog)
        let openRecent = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        openRecent.identifier = NSUserInterfaceItemIdentifier(openRecentIdentifier)
        openRecent.submenu = NSMenu(title: "Open Recent")
        menu.addItem(openRecent)
        // The hidden ⌘O alternate follows Open Recent, so the visible items keep their order.
        let openCatalogAlternate = item("Open Catalog…", #selector(AppDelegate.openCatalog(_:)), "o")
        openCatalogAlternate.identifier = NSUserInterfaceItemIdentifier(openCatalogAlternateIdentifier)
        openCatalogAlternate.isHidden = true
        openCatalogAlternate.allowsKeyEquivalentWhenHidden = true
        menu.addItem(openCatalogAlternate)
        menu.addItem(.separator())
        // Import Photos… ⌘⇧I (document 02 lists Import ⌘⇧I "(verify)"; S03 decision C-13
        // binds it now and records the verification against the installed reference).
        let importPhotos = item("Import Photos…", #selector(AppDelegate.importPhotos(_:)), "i", [.command, .shift])
        importPhotos.identifier = NSUserInterfaceItemIdentifier("menu.file.import")
        menu.addItem(importPhotos)
        // S22a: Lightroom-format .xmp develop presets and .zip preset packs (the same command as
        // the + button of Develop's Presets panel). Presets are shared by all catalogs (ADR-054.1),
        // so this needs no open catalog.
        let importPresets = item("Import Develop Presets…", #selector(AppDelegate.importDevelopPresets(_:)))
        importPresets.identifier = NSUserInterfaceItemIdentifier("menu.file.importPresets")
        menu.addItem(importPresets)
        // S23a (WF-22): reads a private copy of a Lightroom Classic catalog and shows what an
        // import would bring over. No shortcut (Lightroom has no such command to mirror).
        let importLightroom = item("Import Lightroom Catalog…", #selector(AppDelegate.importLightroomCatalog(_:)))
        importLightroom.identifier = NSUserInterfaceItemIdentifier("menu.file.importLightroom")
        menu.addItem(importLightroom)
        // S23b (ADR-050.4): an import that was cancelled or interrupted continues where it stopped.
        let resumeLightroom = item("Resume Lightroom Import…", #selector(AppDelegate.resumeLightroomImport(_:)))
        resumeLightroom.identifier = NSUserInterfaceItemIdentifier("menu.file.resumeLightroomImport")
        menu.addItem(resumeLightroom)
        // S23c: the catalog's Lightroom imports: relink offline folders, Remove Imported Photos….
        let lightroomImports = item("Lightroom Imports…", #selector(AppDelegate.showLightroomImports(_:)))
        lightroomImports.identifier = NSUserInterfaceItemIdentifier("menu.file.lightroomImports")
        menu.addItem(lightroomImports)
        menu.addItem(.separator())
        // Lightroom-familiar ⌘⇧E (S06, C6-14): opens the Export workspace and visibly replaces its
        // draft with the current selection (the selection-scoped Export command); it never starts
        // an export job.
        let export = item("Export…", #selector(AppDelegate.exportSelection(_:)), "e", [.command, .shift])
        export.identifier = NSUserInterfaceItemIdentifier("menu.file.export")
        menu.addItem(export)
        menu.addItem(.separator())
        // S05b: catalog backup, restore and storage (brief section 7). Lightroom Classic keeps its
        // Catalog Settings (⌥⌘,) and Optimize Catalog in the application/File menus; TruongRoom
        // has one File menu for catalog commands. Back Up Catalog Now has no shortcut: ⌥⌘B is
        // Library ▸ Save Quick Collection… (Lightroom's key; orchestrator decision 2026-10-03, INT-2).
        let settings = item("Catalog Settings…", #selector(AppDelegate.showCatalogSettings(_:)), ",", [.command, .option])
        settings.identifier = NSUserInterfaceItemIdentifier("menu.catalog.settings")
        menu.addItem(settings)
        let backUp = item("Back Up Catalog Now", #selector(AppDelegate.backUpCatalogNow(_:)))
        backUp.identifier = NSUserInterfaceItemIdentifier("menu.catalog.backUpNow")
        menu.addItem(backUp)
        let restore = item("Restore Catalog from Backup…", #selector(AppDelegate.restoreCatalogFromBackup(_:)))
        restore.identifier = NSUserInterfaceItemIdentifier("menu.catalog.restore")
        menu.addItem(restore)
        let optimize = item("Optimize Catalog Storage…", #selector(AppDelegate.optimizeCatalogStorage(_:)))
        optimize.identifier = NSUserInterfaceItemIdentifier("menu.catalog.optimize")
        menu.addItem(optimize)
        menu.addItem(.separator())
        menu.addItem(item("Close", #selector(NSWindow.performClose(_:)), "w"))
        return menu
    }

    private static func editMenu() -> NSMenu {
        let menu = NSMenu(title: "Edit")
        // No generative AI anywhere (ADR-032). AppKit inserts a Writing Tools submenu into
        // the main Edit menu (`automaticallyInsertsWritingToolsItems` covers only context
        // menus), so a delegate removes it whenever the menu updates.
        menu.delegate = EditMenuSanitizer.shared
        // S05 (ADR-040 item 1): in Develop, ⌘Z/⇧⌘Z step through the active photo's persisted
        // history; titles name the step ("Undo Exposure"). A focused text field keeps its own undo.
        let undo = item("Undo", #selector(AppDelegate.undoEdit(_:)), "z")
        undo.identifier = NSUserInterfaceItemIdentifier("menu.edit.undo")
        menu.addItem(undo)
        let redo = item("Redo", #selector(AppDelegate.redoEdit(_:)), "z", [.command, .shift])
        redo.identifier = NSUserInterfaceItemIdentifier("menu.edit.redo")
        menu.addItem(redo)
        menu.addItem(.separator())
        menu.addItem(item("Cut", #selector(NSText.cut(_:)), "x"))
        menu.addItem(item("Copy", #selector(NSText.copy(_:)), "c"))
        menu.addItem(item("Paste", #selector(NSText.paste(_:)), "v"))
        menu.addItem(item("Select All", #selector(NSText.selectAll(_:)), "a"))
        // Keymap pass (ADR-090.3, Lightroom Classic's keys): ⌘D Select None (Develop keeps only its
        // active photo) and ⌥⌘A Select Flagged (Library). A text editor with focus disables both, so
        // its own keys reach it.
        let selectNone = item("Select None", #selector(AppDelegate.selectNone(_:)), "d")
        selectNone.identifier = NSUserInterfaceItemIdentifier("menu.edit.selectNone")
        selectNone.toolTip = "Deselect every photo (in Develop the active photo stays selected)"
        menu.addItem(selectNone)
        let selectFlagged = item("Select Flagged", #selector(AppDelegate.selectFlaggedPhotos(_:)), "a", [.command, .option])
        selectFlagged.identifier = NSUserInterfaceItemIdentifier("menu.edit.selectFlagged")
        selectFlagged.toolTip = "Select the flagged (picked) photos shown in the Library grid"
        menu.addItem(selectFlagged)
        return menu
    }

    /// Photo (S05a, C5a-5): flag, rating and color label equivalents of the plain keys P/X/U,
    /// 0–5 and 6–9, plus Auto Advance. Plain keys cannot be key equivalents (they would fire in
    /// text fields), so each title carries its key as text and the key router owns the keys.
    /// Items validate against the same workspace, focus and save-state rules as the keys.
    static func photoMenu() -> NSMenu {
        let menu = NSMenu(title: "Photo")
        menu.autoenablesItems = true
        let flag = NSMenu(title: "Set Flag")
        for (title, value) in [("Flagged (P)", "picked"), ("Unflagged (U)", "unflagged"), ("Rejected (X)", "rejected")] {
            flag.addItem(photoItem(title, identifier: "menu.photo.flag.\(value)"))
        }
        // Keymap pass (ADR-090.3): the relative flag and rating keys. ⌘↑/⌘↓ cannot be key equivalents
        // (a text field moves its cursor with them), so, like P/X/U, the key router owns them and the
        // title carries the key as text.
        flag.addItem(.separator())
        for (title, step) in [("Increase Flag (⌘↑)", "up"), ("Decrease Flag (⌘↓)", "down"), ("Toggle Flag (`)", "toggle")] {
            flag.addItem(photoStepItem(title, identifier: metadataStepPrefix + "flag." + step))
        }
        let rating = NSMenu(title: "Set Rating")
        for stars in 0...5 {
            let title = stars == 0 ? "None (0)" : "\(stars) Star\(stars == 1 ? "" : "s") (\(stars))"
            rating.addItem(photoItem(title, identifier: "menu.photo.rating.\(stars)"))
        }
        rating.addItem(.separator())
        for (title, step) in [("Increase Rating (])", "up"), ("Decrease Rating ([)", "down")] {
            rating.addItem(photoStepItem(title, identifier: metadataStepPrefix + "rating." + step))
        }
        let label = NSMenu(title: "Set Color Label")
        for (title, value) in [("None", "none"), ("Red (6)", "red"), ("Yellow (7)", "yellow"), ("Green (8)", "green"), ("Blue (9)", "blue"),
                               ("Purple", "purple")] {
            label.addItem(photoItem(title, identifier: "menu.photo.label.\(value)"))
        }
        for (submenu, identifier) in [(flag, "menu.photo.flag"), (rating, "menu.photo.rating"), (label, "menu.photo.label")] {
            let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
            item.identifier = NSUserInterfaceItemIdentifier(identifier)
            item.submenu = submenu
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let advance = item("Auto Advance", #selector(AppDelegate.toggleAutoAdvance(_:)))
        advance.identifier = NSUserInterfaceItemIdentifier("menu.photo.autoAdvance")
        advance.toolTip = "After a flag, rating or label, move to the next photo (Shift with the key, or Caps Lock, does it once)"
        menu.addItem(advance)
        menu.addItem(.separator())
        // S16 (document 02: Rotate 90° ⌘[ / ⌘]): Develop turns the active photo (one history step);
        // Library turns the selection as one batch. Flip has no default key (Lightroom has none;
        // unverified).
        for (title, action, key, identifier) in [
            ("Rotate Left", #selector(AppDelegate.rotateLeft(_:)), "[", "menu.photo.rotateLeft"),
            ("Rotate Right", #selector(AppDelegate.rotateRight(_:)), "]", "menu.photo.rotateRight"),
            ("Flip Horizontal", #selector(AppDelegate.flipHorizontal(_:)), "", "menu.photo.flipHorizontal"),
            ("Flip Vertical", #selector(AppDelegate.flipVertical(_:)), "", "menu.photo.flipVertical"),
        ] {
            let turn = item(title, action, key)
            turn.identifier = NSUserInterfaceItemIdentifier(identifier)
            menu.addItem(turn)
        }
        menu.addItem(.separator())
        // Photo ▸ Develop Settings is ONE submenu (batch B1-F): S20a's Copy, Paste, Sync and Reset
        // commands first, then the single-photo commands of S09, S08, S10, S16 and S04b.
        let settings = NSMenu(title: "Develop Settings")
        settings.autoenablesItems = true
        addDevelopSettingsCommands(to: settings)
        settings.addItem(.separator())
        // S09 (document 02: Photo ▸ Develop Settings): Auto Tone ⌘U on Develop's active photo.
        // Plain U stays "Unflagged" (S05a).
        let autoTone = item("Auto Tone", #selector(AppDelegate.autoTone(_:)), "u")
        autoTone.identifier = NSUserInterfaceItemIdentifier("menu.photo.developSettings.autoTone")
        autoTone.toolTip = "Sets Exposure, Highlights, Shadows, Whites and Blacks from the photo (one history step). Contrast is set to 0."
        settings.addItem(autoTone)
        // S08: Auto White Balance ⇧⌘U is visible and disabled in Beta 1 (ADR-150 item 14);
        // validation always answers no, with the reason.
        let autoWhiteBalance = item("Auto White Balance", #selector(AppDelegate.autoWhiteBalance(_:)), "u", [.command, .shift])
        autoWhiteBalance.identifier = NSUserInterfaceItemIdentifier("menu.photo.developSettings.autoWhiteBalance")
        autoWhiteBalance.toolTip = WhiteBalanceFeatures.autoUnavailableReason
        settings.addItem(autoWhiteBalance)
        // S08: the white balance selector. `W` is a plain key (the key router owns it, so it never
        // fires in a text field); the title carries the key as text (C-21; to be verified).
        let selector = item("White Balance Selector (W)", #selector(AppDelegate.toggleWhiteBalanceSelector(_:)))
        selector.identifier = NSUserInterfaceItemIdentifier("menu.photo.developSettings.whiteBalanceSelector")
        selector.toolTip = "In Develop, click a neutral gray or white area of the photo to set the white balance"
        settings.addItem(selector)
        // S10 (document 02 keymap: Black & white treatment `V`): Color ↔ Black & White on Develop's
        // active photo, one history step. `V` is a plain key (the key router owns it, so it never
        // fires in a text field); the title carries the key as text.
        let blackAndWhite = item("Black & White (V)", #selector(AppDelegate.toggleTreatment(_:)))
        blackAndWhite.identifier = NSUserInterfaceItemIdentifier("menu.photo.developSettings.blackAndWhite")
        blackAndWhite.toolTip = "Treatment: Color or Black & White with its own mixer (one history step; both sets of mixer values are kept)"
        settings.addItem(blackAndWhite)
        // S16: the crop tool. `R` is a plain key (the key router owns it, so it never fires in a
        // text field); the title carries the key as text. Reset Crop ⌥⌘R is Lightroom's (observed,
        // ADR-098 item 3: it resets the angle and the frame).
        let crop = item("Crop (R)", #selector(AppDelegate.toggleCropTool(_:)))
        crop.identifier = NSUserInterfaceItemIdentifier("menu.photo.developSettings.crop")
        crop.toolTip = "Crop and straighten. Return or R applies, Esc cancels. In the crop tool: X turns the aspect, A locks it, Shift-A uses the previous crop's aspect, O changes the guides, W applies the crop and picks white balance."
        settings.addItem(crop)
        let resetCrop = item("Reset Crop", #selector(AppDelegate.resetCrop(_:)), "r", [.command, .option])
        resetCrop.identifier = NSUserInterfaceItemIdentifier("menu.photo.developSettings.resetCrop")
        resetCrop.toolTip = "Resets the crop frame and the angle; the rotation and the flip are kept, as in Lightroom (one history step)"
        settings.addItem(resetCrop)
        // Keymap pass (ADR-090.3, Lightroom's ⌥⇧⌘R): the whole frame at the Original aspect; the angle,
        // the turns, the flip and Constrain stay (one history step, or part of an open crop session).
        let cropToOriginal = item("Crop to Original", #selector(AppDelegate.cropToOriginal(_:)), "r", [.command, .option, .shift])
        cropToOriginal.identifier = NSUserInterfaceItemIdentifier("menu.photo.developSettings.cropToOriginal")
        cropToOriginal.toolTip = "As Reset Crop: the whole photo at its original aspect ratio and angle 0; the rotation and flip stay (one history step)"
        settings.addItem(cropToOriginal)
        // S04b: the explicit decoder upgrade (Develop: the active photo; Library: the selection).
        settings.addItem(.separator())
        let decoder = item(DecoderUpgradeText.libraryCommand, #selector(AppDelegate.updateRawDecoder(_:)))
        decoder.identifier = NSUserInterfaceItemIdentifier("menu.photo.developSettings.updateDecoder")
        decoder.toolTip = "Re-pins photos edited with an older Apple RAW decoder to their file's current decoder (one history step each; the look may change)"
        settings.addItem(decoder)
        let settingsItem = NSMenuItem(title: settings.title, action: nil, keyEquivalent: "")
        settingsItem.identifier = NSUserInterfaceItemIdentifier("menu.photo.developSettings")
        settingsItem.submenu = settings
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        // S20c: Create Virtual Copy ⌘', Rename Virtual Copy…, Stacking ▸ … (their target validates them).
        for item in VariantsStacksMenu.shared.menuItems() { menu.addItem(item) }
        menu.addItem(.separator())
        // S07: rendered previews for the selection, built in the background (ADR-044).
        let previews = item("Build Previews", #selector(AppDelegate.buildPreviews(_:)))
        previews.identifier = NSUserInterfaceItemIdentifier("menu.photo.buildPreviews")
        previews.toolTip = "Build rendered previews (1024 and 256 px) of the selected photos in the background"
        menu.addItem(previews)
        // S23c: relink the focused photo's offline Lightroom original (S23 brief section 10).
        let locate = item("Locate Original…", #selector(AppDelegate.locateOriginal(_:)))
        locate.identifier = NSUserInterfaceItemIdentifier("menu.photo.locateOriginal")
        locate.toolTip = "Point TruongRoom at the folder that holds this photo's original (photos imported from Lightroom while offline)"
        menu.addItem(locate)
        return menu
    }

    /// Photo ▸ Develop Settings (S20a; S20 brief section 2.4; document 02 lines 52, 99–100, 103):
    /// Copy Settings… ⇧⌘C, Paste Settings ⇧⌘V, Paste Settings from Previous ⌥⌘V, Sync Settings…
    /// ⇧⌘S, Reset ⇧⌘R, Reset Selected Settings…, Reset to Defaults (S22b) and Auto Tone (Each Photo). The same submenu
    /// serves Library and Develop; each item validates against the workspace, the frozen scope it
    /// would act on and the save state, and its help says why it is unavailable. There is no Auto
    /// Sync (ADR-051 item 5). The Lightroom shortcuts are to be verified in the keymap pass.
    ///
    /// Batch B1-F: these commands are added to the one Develop Settings submenu that
    /// ``photoMenu()`` builds (identifier `menu.photo.developSettings`); S20a and S09 each made a
    /// submenu of that title and identifier, and the Photo menu showed both.
    static func addDevelopSettingsCommands(to menu: NSMenu) {
        func add(_ title: String, _ identifier: String, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = [.command, .shift]) {
            let entry = item(title, #selector(AppDelegate.performDevelopSettingsCommand(_:)), key, modifiers)
            entry.identifier = NSUserInterfaceItemIdentifier(identifier)
            menu.addItem(entry)
        }
        add("Copy Settings…", "menu.develop.copy", "c")
        add("Paste Settings", "menu.develop.paste", "v")
        add("Paste Settings from Previous", "menu.develop.pastePrevious", "v", [.command, .option])
        add("Sync Settings…", "menu.develop.sync", "s")
        // Keymap pass (ADR-090.3, Lightroom's ⌥⌘S): the same sync with the remembered checklist, no sheet.
        add("Sync Settings (No Dialog)", "menu.develop.syncNow", "s", [.command, .option])
        menu.addItem(.separator())
        add("Reset", "menu.develop.reset", "r")
        add("Reset Selected Settings…", "menu.develop.resetSelected")
        // S22b (ADR-049.3): Reset returns to the import baseline (a sidecar's settings, when the
        // photo had one); Reset to Defaults returns to the neutral recipe. No shortcut is recalled
        // for it in Lightroom Classic (to be checked in the keymap pass).
        add("Reset to Defaults", "menu.develop.resetToDefaults")
        // ADR-100.1 / ADR-101: Lightroom's Photo ▸ Develop Settings ▸ Update to Current Process (no shortcut).
        add("Update to Current Process", "menu.develop.updateProcess")
        menu.addItem(.separator())
        add("Auto Tone (Each Photo)", "menu.develop.autoToneEach")
        // S17b (S17 brief sections 2, 3, 9; ADR-054 item 4): one Library batch each, every photo
        // resolved for itself; photos imported before lens support keep their look until then.
        menu.addItem(.separator())
        func lens(_ title: String, _ identifier: String) {
            let entry = item(title, #selector(AppDelegate.performLensBatchCommand(_:)))
            entry.identifier = NSUserInterfaceItemIdentifier(identifier)
            menu.addItem(entry)
        }
        lens("Apply Lens Defaults to Selected", "menu.develop.lensDefaults")
        lens("Update Lens Corrections to Current Database", "menu.develop.lensUpdate")
        // S18b: each selected photo gets the default look of its own camera (Settings ▸ Camera Defaults);
        // photos already in the catalog keep their look until then.
        let cameraDefault = item(CameraLookText.applyCameraDefaultMenuTitle, #selector(AppDelegate.applyCameraDefaultToSelected(_:)))
        cameraDefault.identifier = NSUserInterfaceItemIdentifier("menu.develop.cameraDefault")
        menu.addItem(cameraDefault)
    }

    /// Develop (S20b, S22c): New Snapshot… ⌘N (document 02's keymap: "New snapshot, Cmd-N (Develop)")
    /// and New Preset… ⇧⌘N (S22c; recalled from Lightroom Classic's Develop menu). The New Preset
    /// item validates only in Develop with an open photo and a loaded preset library.
    /// The item validates only in the Develop workspace with an open photo, so ⌘N does nothing
    /// elsewhere (Library's ⌘N is New Collection, S19). The Lightroom reference is still to be
    /// verified in the keymap pass.
    /// ⌘N follows the workspace (batch B1-F): New Snapshot… in Develop, New Collection… elsewhere (it validates only in
    /// Library). macOS 27.0.1's AppKit keeps one key equivalent per shortcut in the main menu: installing a menu with
    /// both items at ⌘N clears the later one, and setting ⌘N on an item while another holds it is ignored (measured in
    /// the hosted app). So the inactive item's ⌘N is cleared first, then the active one's is set; the two items stay.
    static func assignCommandN(in mainMenu: NSMenu?, developActive: Bool) {
        guard let mainMenu else { return }
        func find(_ identifier: String, in menu: NSMenu) -> NSMenuItem? {
            for entry in menu.items {
                if entry.identifier?.rawValue == identifier { return entry }
                if let submenu = entry.submenu, let found = find(identifier, in: submenu) { return found }
            }
            return nil
        }
        guard let snapshot = find("menu.develop.newSnapshot", in: mainMenu),
              let collection = find(SourcesPanelMenu.newCollectionIdentifier, in: mainMenu)
        else { return }
        let (active, inactive) = developActive ? (snapshot, collection) : (collection, snapshot)
        inactive.keyEquivalent = ""
        active.keyEquivalent = "n"
        active.keyEquivalentModifierMask = [.command]
    }

    static func developMenu() -> NSMenu {
        let menu = NSMenu(title: "Develop")
        menu.autoenablesItems = true
        let snapshot = item("New Snapshot…", #selector(AppDelegate.newSnapshot(_:)), "n")
        snapshot.identifier = NSUserInterfaceItemIdentifier("menu.develop.newSnapshot")
        snapshot.toolTip = "Save the photo's current develop settings under a name (Develop workspace)"
        menu.addItem(snapshot)
        let newPreset = item("New Preset…", #selector(AppDelegate.newDevelopPreset(_:)), "n", [.command, .shift])
        newPreset.identifier = NSUserInterfaceItemIdentifier("menu.develop.newPreset")
        newPreset.toolTip = "Save the open photo's checked settings as a develop preset (Develop workspace)"
        menu.addItem(newPreset)
        return menu
    }

    private static func photoItem(_ title: String, identifier: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(AppDelegate.setPhotoMetadata(_:)), keyEquivalent: "")
        item.identifier = NSUserInterfaceItemIdentifier(identifier)
        return item
    }

    static let metadataStepPrefix = "menu.photo.step."
    static let openCatalogAlternateIdentifier = "menu.file.openCatalog.alternate"

    private static func photoStepItem(_ title: String, identifier: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(AppDelegate.stepPhotoMetadata(_:)), keyEquivalent: "")
        item.identifier = NSUserInterfaceItemIdentifier(identifier)
        return item
    }

    /// The relative command a Photo ▸ Set Flag / Set Rating step item sends (`menu.photo.step.flag.up` …).
    static func metadataStep(forIdentifier identifier: String) -> MetadataKeyCommand? {
        switch identifier.hasPrefix(metadataStepPrefix) ? String(identifier.dropFirst(metadataStepPrefix.count)) : "" {
        case "flag.up": .flagUp
        case "flag.down": .flagDown
        case "flag.toggle": .flagToggle
        case "rating.up": .ratingUp
        case "rating.down": .ratingDown
        default: nil
        }
    }

    /// The value a Photo menu item sets, from its identifier (`menu.photo.rating.3` …).
    static func metadataValue(forIdentifier identifier: String) -> MetadataValue? {
        let parts = identifier.split(separator: ".").map(String.init)
        guard parts.count == 4, parts[0] == "menu", parts[1] == "photo" else { return nil }
        let field: MetadataField
        switch parts[2] {
        case "flag": field = .pick
        case "rating": field = .rating
        case "label": field = .colorLabel
        default: return nil
        }
        return try? MetadataValue(field: field, storedValue: parts[3])
    }

    private static func viewMenu() -> NSMenu {
        let menu = NSMenu(title: "View")
        let library = item("Library", #selector(AppDelegate.showLibraryWorkspace(_:)), "1", [.command, .option])
        library.identifier = NSUserInterfaceItemIdentifier("menu.view.library")
        let develop = item("Develop", #selector(AppDelegate.showDevelopWorkspace(_:)), "2", [.command, .option])
        develop.identifier = NSUserInterfaceItemIdentifier("menu.view.develop")
        let export = item("Export", #selector(AppDelegate.showExportWorkspace(_:)), "3", [.command, .option])
        export.identifier = NSUserInterfaceItemIdentifier("menu.view.export")
        menu.addItem(library)
        menu.addItem(develop)
        menu.addItem(export)
        menu.addItem(.separator())
        // Develop zoom (document 02: Z toggles; ⌘= / ⌘- step). S04 has two levels only: Fit
        // and 100% (one image pixel per display pixel; Lightroom's 1:1 on Retina unverified).
        let zoomIn = item("Zoom In (100%)", #selector(AppDelegate.zoomToActualPixels(_:)), "=")
        zoomIn.identifier = NSUserInterfaceItemIdentifier("menu.view.zoomIn")
        let zoomOut = item("Zoom Out (Fit)", #selector(AppDelegate.zoomToFit(_:)), "-")
        zoomOut.identifier = NSUserInterfaceItemIdentifier("menu.view.zoomOut")
        menu.addItem(zoomIn)
        menu.addItem(zoomOut)
        // S20d: Loupe (E), Grid (G) and Develop's Before/After (`\`, Y, ⌥Y, ⇧Y); validated by their target.
        for item in ViewerMenuCommands.shared.menuItems() { menu.addItem(item) }
        menu.addItem(.separator())
        // S09 (document 02): persistent clipping indicators. `J` is a plain key (the key router
        // owns it, so it never fires in a text field); the title carries the key as text.
        let clipping = item("Show Clipping (J)", #selector(AppDelegate.toggleClippingIndicators(_:)))
        clipping.identifier = NSUserInterfaceItemIdentifier("menu.view.showClipping")
        clipping.toolTip = "In Develop, mark clipped highlights red and clipped shadows blue on the photo (view only; never exported)"
        menu.addItem(clipping)
        menu.addItem(.separator())
        // S10 (brief section 7; Lightroom recall, to be verified): the Targeted Adjustment Tool's
        // modes. Display state only: choosing one is never an edit. S11: Tone Curve (⌥⇧⌘T) is one of the modes.
        let target = NSMenu(title: "Target Adjustment")
        let none = item("None", #selector(AppDelegate.setTargetAdjustment(_:)), "n", [.command, .option, .shift])
        none.identifier = NSUserInterfaceItemIdentifier(targetAdjustmentPrefix + "none")
        target.addItem(none)
        for mode in TargetedMode.allCases {
            let entry = item(mode.menuTitle, #selector(AppDelegate.setTargetAdjustment(_:)), mode.key, [.command, .option, .shift])
            entry.identifier = NSUserInterfaceItemIdentifier(targetAdjustmentPrefix + mode.rawValue)
            target.addItem(entry)
        }
        let targetItem = NSMenuItem(title: target.title, action: nil, keyEquivalent: "")
        targetItem.identifier = NSUserInterfaceItemIdentifier("menu.view.targetAdjustment")
        targetItem.submenu = target
        menu.addItem(targetItem)
        // S10 (brief section 7): ⌘1 and ⌘3 bring the Basic and Color Mixer panels into view (the
        // other panels' keys arrive with their slices; ⌥⌘1–3 stay the workspaces).
        // S11: ⌘2 brings the Tone Curve panel into view. S12: ⌘4 the Color Grading panel (its collapsed groups open).
        for (title, key, panel) in [("Basic Panel", "1", DevelopPanel.basic), ("Tone Curve Panel", "2", DevelopPanel.toneCurve),
                                    ("Color Mixer Panel", "3", DevelopPanel.colorMixer),
                                    ("Color Grading Panel", "4", DevelopPanel.colorGrading)] {
            let entry = item(title, #selector(AppDelegate.showDevelopPanel(_:)), key)
            entry.identifier = NSUserInterfaceItemIdentifier(developPanelPrefix + panel.rawValue)
            menu.addItem(entry)
        }
        // Keymap pass (ADR-090.3; Lightroom's ⌘0–9 open the right panels top to bottom): ⌘5 Detail,
        // ⌘6 Lens Corrections, ⌘7 Transform. S15: ⌘8 brings the Effects panel into view. ⌘9 waits for a
        // Calibration panel; ⌘0 stays unbound (Adobe's pages give it two meanings).
        for (title, key, panel) in [("Detail Panel", "5", DevelopPanel.detail), ("Lens Corrections Panel", "6", DevelopPanel.lensCorrections),
                                    ("Transform Panel", "7", DevelopPanel.transform), ("Effects Panel", "8", DevelopPanel.effects)] {
            let entry = item(title, #selector(AppDelegate.showDevelopPanel(_:)), key)
            entry.identifier = NSUserInterfaceItemIdentifier(developPanelPrefix + panel.rawValue)
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        // S19a: the Library filter bar and sort (Find ⌘F, Enable Filters ⌘L, Show Filter Bar `\`,
        // Clear Filter, Sort ▸ …). Their target validates them: Library with a catalog open only.
        for item in LibraryMenuCommands.shared.menuItems() { menu.addItem(item) }
        return menu
    }

    static let targetAdjustmentPrefix = "menu.view.targetAdjustment."
    static let developPanelPrefix = "menu.view.panel."

    /// The targeted mode a View ▸ Target Adjustment item enters (nil for "None").
    static func targetedMode(forIdentifier identifier: String) -> TargetedMode? {
        guard identifier.hasPrefix(targetAdjustmentPrefix) else { return nil }
        return TargetedMode(rawValue: String(identifier.dropFirst(targetAdjustmentPrefix.count)))
    }

    /// The panel a View ▸ … Panel item brings into view.
    static func developPanel(forIdentifier identifier: String) -> DevelopPanel? {
        guard identifier.hasPrefix(developPanelPrefix) else { return nil }
        return DevelopPanel(rawValue: String(identifier.dropFirst(developPanelPrefix.count)))
    }

    private static func windowMenu() -> NSMenu {
        let menu = NSMenu(title: "Window")
        menu.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
        menu.addItem(item("Zoom", #selector(NSWindow.performZoom(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))))
        return menu
    }
}

/// Removes system-inserted Writing Tools (generative text) items from the Edit menu.
/// AppKit may re-insert them while a menu opens, so both delegate hooks strip them.
@MainActor
final class EditMenuSanitizer: NSObject, NSMenuDelegate {
    static let shared = EditMenuSanitizer()

    func menuNeedsUpdate(_ menu: NSMenu) {
        Self.removeWritingTools(from: menu)
    }

    func menuWillOpen(_ menu: NSMenu) {
        Self.removeWritingTools(from: menu)
    }

    static func isWritingToolsItem(_ item: NSMenuItem) -> Bool {
        let writingTools = #selector(NSResponder.showWritingTools(_:))
        if item.action == writingTools { return true }
        if let identifier = item.identifier?.rawValue, identifier.contains("WritingTools") { return true }
        return item.submenu?.items.contains(where: { $0.action == writingTools }) == true
    }

    static func removeWritingTools(from menu: NSMenu) {
        for item in menu.items where isWritingToolsItem(item) {
            menu.removeItem(item)
        }
        // Collapse separators left adjacent (or leading) by the removal.
        var previousWasSeparator = true
        for item in menu.items {
            if item.isSeparatorItem, previousWasSeparator {
                menu.removeItem(item)
            } else {
                previousWasSeparator = item.isSeparatorItem
            }
        }
    }
}
