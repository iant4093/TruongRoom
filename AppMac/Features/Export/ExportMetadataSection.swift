import PhotoDomain
import SwiftUI

/// Export ▸ Metadata (S21a; ADR-045 item 2, ADR-052 item 2; S21 brief 5.5):
///
/// - **Copyright and capture information** (default) and **None except required** never write the
///   capture location or a camera or lens serial number;
/// - **All supported metadata** is the deliberate choice that includes them, and the section says
///   so the moment it is chosen. **Exclude location** removes GPS and also the IPTC city,
///   state/province, country and sublocation. Ratings and color labels can be included; flags
///   never are;
/// - S21e (C19-16): the title, caption, creator, copyright and location text an export writes are
///   the **effective** values: what you set in the Library, otherwise the original file's. Which of
///   them a policy writes is stated under the menu (`ExportDescriptivePolicy.summary`, the same
///   rule the export applies). **Keywords** is a choice of All supported metadata, off until
///   switched on. **Remove person info** appears next to Exclude location while Keywords is on, and
///   is on by default: keywords marked as a person are then left out of the file.
struct ExportMetadataSection: View {
    let export: ExportController

    var body: some View {
        let metadata = export.settings.metadata
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionHeader(title: "Metadata")
            VStack(alignment: .leading, spacing: 6) {
                Picker("Metadata", selection: Binding(get: { export.settings.metadataPolicy }, set: { export.setMetadataPolicy($0) })) {
                    ForEach(ExportMetadataPolicy.allCases, id: \.self) { policy in
                        Text(policy.title).tag(policy)
                    }
                }
                .labelsHidden()
                .accessibilityIdentifier("export.metadata")
                if metadata.policy == .allSupported {
                    Label(metadata.excludeLocation
                          ? "Includes camera and lens serial numbers. Location is removed."
                          : "Includes the capture location (GPS) and camera and lens serial numbers.",
                          systemImage: "exclamationmark.triangle")
                        .font(Theme.secondaryFont)
                        .foregroundStyle(Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("export.metadata.warning")
                    Toggle("Exclude location", isOn: Binding(get: { export.settings.metadata.excludeLocation },
                                                            set: { export.setExcludeLocation($0) }))
                        .help("Removes GPS and the IPTC city, state or province, country and sublocation.")
                        .accessibilityIdentifier("export.metadata.excludeLocation")
                    Text("Also removes the IPTC city, state or province, and country.")
                        .font(Theme.secondaryFont).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    // S21e: the other privacy choice, wherever keywords can be written (on by default).
                    if metadata.writesKeywords {
                        Toggle("Remove person info", isOn: Binding(get: { export.settings.metadata.removePersonInfo },
                                                                   set: { export.setRemovePersonInfo($0) }))
                            .help("Leaves out every keyword marked as a person in the Keyword List: its name, its synonyms and "
                                  + "any hierarchy entry that contains it.")
                            .accessibilityIdentifier("export.metadata.removePersonInfo")
                    }
                    Toggle("Ratings and color labels", isOn: Binding(get: { export.settings.metadata.ratingLabel },
                                                                    set: { export.setRatingLabel($0) }))
                        .accessibilityIdentifier("export.metadata.ratingLabel")
                    Toggle("Keywords", isOn: Binding(get: { export.settings.metadata.keywords }, set: { export.setKeywords($0) }))
                        .help("Writes the photo's keywords as a flat list and as a hierarchy. A keyword that is not set to export in the "
                              + "Keyword List is left out.")
                        .accessibilityIdentifier("export.metadata.keywords")
                    Text(ExportDescriptivePolicy.summary(metadata) + " Flags are never exported.")
                        .font(Theme.secondaryFont).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("export.metadata.catalogIPTC")
                } else {
                    Text("Location (GPS) and camera serial numbers are removed.")
                        .font(Theme.secondaryFont).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("export.metadata.note")
                    Text(ExportDescriptivePolicy.summary(metadata))
                        .font(Theme.secondaryFont).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("export.metadata.catalogIPTC")
                }
            }
            .padding(.horizontal, 12).padding(.bottom, 10)
        }
    }
}
