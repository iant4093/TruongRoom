#!/usr/bin/env python3
"""Builds synthetic Lightroom-Classic-shaped catalogs for the S23a and S23b tests. Standard library only.

  make_synthetic_lrcat.py --out DIR [--photos N]

Writes one folder per fixture under DIR (generated files are build outputs in TestWork/, never
committed) and, next to each readable catalog, `<name>.lrcat.expect.json`: the counts the import
preview must show, computed here from the fixture's own data model (never by querying the
catalog), so it is an independent oracle.

  standard-1504001/Synthetic.lrcat   every family: virtual copies, stacks, a 3-level keyword tree
                                     with synonyms and a person keyword, custom labels, a reject,
                                     sets / smart / book / slideshow / publish / quick collections,
                                     caption + GPS, a snapshot, history with one corrupt step,
                                     every mask kind, process versions 5.7 / 11.0 / 15.4 / 16.0,
                                     a develop text that fails the parser, parent cycles, a
                                     duplicate id_global, a photo with no file record; originals as
                                     placeholder files with path-unique bytes (one root next to the
                                     catalog, one under located/ with one file missing); S23b: the
                                     identity variable Adobe_storeProviderID (synthetic value);
                                     ADR-129 item 6c: photo 110 has orientation BC (EXIF 6) and an
                                     axis-aligned crop at 0 degrees, whose expected crop (crs-map/7 H5:
                                     the sensor-frame rectangle shown through the orientation) is
                                     written to the expect file's `sensorFrameCrops`; ADR-129 item 6
                                     (virtual-copy frame): photo 115 is a virtual copy of 110 (its row
                                     carries the master's BC) with its own 0-degree crop, expected
                                     through its master's orientation (`sensorFrameCrops` too); S23
                                     Transform turn: photo 110 also has a manual Transform (ROTATED_TRANSFORM, an
                                     observed case: Vertical without Horizontal, Scale default),
                                     expected through its orientation by the import oracle
  standard-1400000/Synthetic14.lrcat the same data in the 1400000 shape (no AI-culling or
                                     duplicate-stack tables, no aiEditStatus / additionalInfo)
  wal/Wal.lrcat + Wal.lrcat-wal      two photos exist only in the write-ahead log
  locked/Locked.lrcat + .lock        a lock file next to the catalog
  journal/Journal.lrcat + -journal   a non-empty rollback journal next to the catalog
  unsupported-version/Synthetic13.lrcat   Adobe_DBVersion 1300000
  missing-column/MissingColumn.lrcat      AgLibraryKeyword has no `parent`; no stack tables
  wrong-types/WrongTypes.lrcat            values of unexpected storage classes; a view named
                                          like a contract table
  oversized/Oversized.lrcat               one develop text just over the 8 MiB parser bound
  truncated/Truncated.lrcat               the first 300 bytes of a catalog
  truncated-half/TruncatedHalf.lrcat      the first half of a catalog (header intact)
  empty-journal/EmptyJournal.lrcat        empty -journal and -wal siblings (not a refusal)
  not-sqlite/NotACatalog.lrcat            text
  not-lightroom/Other.lrcat               an SQLite database that is not a Lightroom catalog
  many/Many.lrcat (with --photos N)       N photos, for paging
  relink-1504001/Relink.lrcat             S23c: Lightroom previews, Smart Previews and relinking.
                                     Two offline roots. RelinkRoot holds five JPG masters and one
                                     virtual copy, and ProxyRoot holds four CR3 masters with
                                     AgDNGProxyInfo rows. `Relink Previews.lrdata` has previews.db
                                     (store version 13 shape) and one plain-JPEG file per pyramid
                                     level. One level file is missing and one is truncated.
                                     `Relink Smart Previews.lrdata` has valid strip and tiled DNGs,
                                     one corrupt DNG and one absent DNG. relink-originals/RelinkRoot
                                     has 64x48 JPEG originals: two match, one is byte-identical to
                                     existing/EXIST_0003.jpg (the merge case), one disagrees with
                                     Lightroom's recorded size, and one is absent. Each original
                                     carries an EXIF DateTimeOriginal (+ SubSecTimeOriginal) equal
                                     to the catalog's captureTime to the second, as a camera writes
                                     it: the relink identity rule needs name, pixel size and capture
                                     time (batch B1-I follow-up round 2). Every image is made by
                                     lightroom_media.py.

The schema below is written from the column list of the Q12 version table (table and column
names are facts of the format); it is not Adobe's DDL, and no row comes from any real catalog.
Encodings the measured catalogs do not contain (creationId of Book/Slideshow collections,
keywordType 'person', label texts) are recalled and unverified: these fixtures test the
reader's logic, not Lightroom's behavior.
"""
import argparse
import hashlib
import json
import os
import shutil
import sqlite3
import struct
import sys
import zlib

sys.dont_write_bytecode = True      # before the sibling import below: no __pycache__ in the tree
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lightroom_media  # noqa: E402

LUA_LIMIT = 8 << 20
CURRENT_PROCESS = "15.4"
DEFAULT_LABELS = ("Red", "Yellow", "Green", "Blue", "Purple")

# ---- Schema -------------------------------------------------------------------------------

TABLES_COMMON = {
    "Adobe_variablesTable": "id_local INTEGER PRIMARY KEY, id_global, name, type, value",
    "AgLibraryRootFolder": "id_local INTEGER PRIMARY KEY, id_global, absolutePath, name, relativePathFromCatalog",
    "AgLibraryFolder": "id_local INTEGER PRIMARY KEY, id_global, parentId, pathFromRoot, rootFolder, visibility",
    "AgLibraryFile": "id_local INTEGER PRIMARY KEY, id_global, baseName, extension, folder, originalFilename, sidecarExtensions, "
                     "importHash, md5, modTime, externalModTime",
    "Adobe_images": "id_local INTEGER PRIMARY KEY, id_global, rootFile, captureTime, orientation, fileFormat, masterImage, copyName, "
                    "copyReason, copyCreationTime, originalCaptureTime, fileWidth, fileHeight, touchTime, positionInFolder, editLock, "
                    "originalRootEntity, rating, pick, colorLabels",
    "AgLibraryCollection": "id_local INTEGER PRIMARY KEY, creationId, name, parent, genealogy, systemOnly, imageCount",
    "AgLibraryCollectionContent": "id_local INTEGER PRIMARY KEY, collection, content, owningModule",
    "AgLibraryCollectionImage": "id_local INTEGER PRIMARY KEY, collection, image, positionInCollection, pick",
    "AgLibraryKeyword": "id_local INTEGER PRIMARY KEY, id_global, name, parent, genealogy, lc_name, keywordType, includeOnExport, "
                        "includeParents, includeSynonyms, dateCreated",
    "AgLibraryKeywordImage": "id_local INTEGER PRIMARY KEY, image, tag",
    "AgLibraryKeywordSynonym": "id_local INTEGER PRIMARY KEY, keyword, name",
    "AgLibraryFolderStack": "id_local INTEGER PRIMARY KEY, id_global, collapsed, text",
    "AgLibraryFolderStackImage": "id_local INTEGER PRIMARY KEY, image, stack, position, collapsed",
    "AgLibraryCollectionStack": "id_local INTEGER PRIMARY KEY, collection, collapsed",
    "AgLibraryCollectionStackImage": "id_local INTEGER PRIMARY KEY, image, stack, position, collection",
    "Adobe_AdditionalMetadata": "id_local INTEGER PRIMARY KEY, image, xmp, embeddedXmp, isRawFile, monochrome",
    "AgLibraryIPTC": "id_local INTEGER PRIMARY KEY, image, caption, copyright, altTextAccessibility, extDescrAccessibility",
    "AgHarvestedExifMetadata": "id_local INTEGER PRIMARY KEY, image, cameraModelRef, lensRef, isoSpeedRating, aperture, shutterSpeed, "
                               "focalLength, hasGPS, gpsLatitude, gpsLongitude, flashFired",
    "Adobe_imageDevelopSettings": "id_local INTEGER PRIMARY KEY, image, text, processVersion, digest, hasMasks, hasAIMasks, hasBigData, "
                                  "hasLensBlur, hasPointColor, hasRetouch, isHdrEditMode, croppedWidth, croppedHeight, settingsID, "
                                  "historySettingsID, grayscale, whiteBalance, profileCorrections, removeChromaticAberration",
    "Adobe_libraryImageDevelopHistoryStep": "id_local INTEGER PRIMARY KEY, id_global, image, text, dateCreated, name, valueString, "
                                            "relValueString, hasBigData",
    "Adobe_libraryImageDevelopSnapshot": "id_local INTEGER PRIMARY KEY, id_global, image, text, name, snapshotID, locked, hasBigData",
    "AgDNGProxyInfo": "id_local INTEGER PRIMARY KEY, fileUUID, status, statusDateTime",
    "AgLibraryFace": "id_local INTEGER PRIMARY KEY, image",
    "AgLibraryPublishedCollection": "id_local INTEGER PRIMARY KEY, creationId, name",
    "AgLibraryPublishedCollectionImage": "id_local INTEGER PRIMARY KEY, collection, image",
    "AgVideoInfo": "id_local INTEGER PRIMARY KEY, image",
    "Adobe_libraryImageDevelop3DLUTColorTable": "id_local INTEGER PRIMARY KEY",
    "AgLibraryCollectionCoverImage": "collection INTEGER PRIMARY KEY, collectionImage",
    "AgLibraryFolderLabel": "id_local INTEGER PRIMARY KEY, folder, label, labelData",
}
# Added between 1400000 and 1504001 (version table "Drift").
TABLES_1504001 = {
    "AgLibraryDuplicateStack": "id_local INTEGER PRIMARY KEY",
    "AgLibraryDuplicateStackImage": "id_local INTEGER PRIMARY KEY, image, stack",
    "AgLibraryImageCullingScore": "id_local INTEGER PRIMARY KEY, image",
    "AgLibraryImageEmbeddings": "id_local INTEGER PRIMARY KEY, image",
}
COLUMNS_1504001 = {
    "Adobe_imageDevelopSettings": ["aiEditStatus"],
    "Adobe_libraryImageDevelopSnapshot": ["additionalInfo"],
}


def create_schema(connection, version, drop_tables=(), drop_columns=None, untyped_keys=()):
    tables = dict(TABLES_COMMON)
    if version >= 1504001:
        tables.update(TABLES_1504001)
    for name, columns in tables.items():
        if name in drop_tables:
            continue
        column_list = [c.strip() for c in columns.split(",")]
        if version >= 1504001:
            column_list += COLUMNS_1504001.get(name, [])
        for removed in (drop_columns or {}).get(name, []):
            column_list = [c for c in column_list if c.split()[0] != removed]
        if name in untyped_keys:
            column_list = [c.replace(" INTEGER PRIMARY KEY", "") for c in column_list]
        connection.execute(f'CREATE TABLE "{name}" ({", ".join(column_list)})')


def insert(connection, table, **values):
    columns = ", ".join(f'"{name}"' for name in values)
    marks = ", ".join("?" for _ in values)
    connection.execute(f'INSERT INTO "{table}" ({columns}) VALUES ({marks})', list(values.values()))


# ---- Lua text -----------------------------------------------------------------------------

def quote(text):
    out = []
    for character in text:
        if character == '"':
            out.append('\\"')
        elif character == "\\":
            out.append("\\\\")
        elif character == "\n":
            out.append("\\\n")
        else:
            out.append(character)
    return '"' + "".join(out) + '"'


def lua(value, depth=1):
    if value is True:
        return "true"
    if value is False:
        return "false"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        return "%.6g" % value
    if isinstance(value, str):
        return quote(value)
    indent, closing = "\t" * depth, "\t" * (depth - 1)
    if isinstance(value, list):
        if not value:
            return "{  }"
        return "{\n" + "".join(f"{indent}{lua(item, depth + 1)},\n" for item in value) + closing + "}"
    if not value:
        return "{  }"
    lines = []
    for key, item in value.items():
        name = key if key.replace("_", "a").isalnum() and not key[0].isdigit() else f"[{quote(key)}]"
        lines.append(f"{indent}{name} = {lua(item, depth + 1)},\n")
    return "{\n" + "".join(lines) + closing + "}"


def settings_text(settings):
    return "s = " + lua(settings) + "\n"


def framed(data):
    """The 4-byte big-endian decoded length + zlib framing of history steps and metadata packets."""
    return struct.pack(">I", len(data)) + zlib.compress(data, 6)


def xmp_packet(city):
    return (
        '<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
        '<rdf:Description rdf:about="" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" '
        f'photoshop:City="{city}"/></rdf:RDF></x:xmpmeta>'
    ).encode("utf-8")


# ---- The data model -------------------------------------------------------------------------

def mask(what, **fields):
    record = {"What": what}
    record.update(fields)
    return record


RADIAL = "Mask/CircularGradient"
PERSON_PARTS = {1: "Person", 2: "Facial skin", 3: "Iris and pupil", 4: "Body skin", 5: "Hair", 6: "Lips", 7: "Facial hair",
                8: "Eye sclera", 9: "Eyebrows", 11: "Clothes", 12: "Teeth"}


def base_settings(process="15.4", profile="Camera Faithful", **extra):
    settings = {"ProcessVersion": process, "Version": "18.0", "WhiteBalance": "As Shot", "Exposure2012": 0.35,
                "Contrast2012": 12, "CameraProfile": profile, "LensProfileEnable": 0, "LensBlur": {}, "PointColors": {}}
    if process is None:
        del settings["ProcessVersion"]
    if profile is None:
        del settings["CameraProfile"]
    settings.update(extra)
    return settings


# One value per Beta 1 operator family, each inside the public field table's range (batch B1-I).
EVERY_OPERATOR = dict(
    Shadows2012=-20, Highlights2012=15, Whites2012=5, Blacks2012=-8, Texture=10, Clarity2012=12, Vibrance=15, Saturation=-5,
    Sharpness=70, SharpenRadius=1.2, SharpenDetail=30, SharpenEdgeMasking=10, LuminanceSmoothing=30, ColorNoiseReduction=40,
    GrainAmount=25, GrainSize=30, GrainFrequency=55, PostCropVignetteAmount=-20, PostCropVignetteStyle=1,
    WhiteBalance="Custom", Temperature=5300, Tint=16, ToneCurvePV2012=[0, 0, 128, 140, 255, 255],
    ParametricShadows=-10, ParametricHighlights=8, HueAdjustmentRed=10, SaturationAdjustmentBlue=-15, LuminanceAdjustmentGreen=5,
    SplitToningShadowHue=220, SplitToningShadowSaturation=20, ColorGradeMidtoneHue=40, ColorGradeMidtoneSat=10,
    LensProfileEnable=1, LensProfileName="Synthetic Lens Profile", LensProfileDistortionScale=80, AutoLateralCA=1,
    LensManualDistortionAmount=5, PerspectiveVertical=-10, PerspectiveRotate=1.5,
    HasCrop=True, CropLeft=0.1, CropTop=0.1, CropRight=0.9, CropBottom=0.9, CropAngle=0,
    Dehaze=20, RetouchAreas=[{"SpotType": "heal"}, {"SpotType": "clone"}],
    # Batch B1-J: S17d's Defringe (FT-186…191; structural, unverified units). ADR-096: carried, not rendered, until R1, so the
    # import keeps these numbers in the retained settings text, reports them deferred ("Defringe not applied in this build
    # (planned for R1)") and the baseline holds no defringe.
    DefringePurpleAmount=4, DefringePurpleHueLo=25, DefringePurpleHueHi=75, DefringeGreenAmount=2, DefringeGreenHueLo=40, DefringeGreenHueHi=60,
)


def correction(*masks):
    return {"What": "Correction", "CorrectionActive": True, "LocalExposure2012": -0.25, "CorrectionMasks": list(masks)}


class Photo:
    def __init__(self, identifier, name, folder, **options):
        self.id = identifier
        self.name = name
        self.folder = folder
        self.master = options.get("master")
        self.copy_name = options.get("copy_name")
        self.rating = options.get("rating")
        self.pick = options.get("pick", 0)
        self.label = options.get("label", "")
        self.global_id = options.get("global_id", f"00000000-0000-4000-8000-{identifier:012d}")
        self.has_file = options.get("has_file", True)
        self.present = options.get("present", True)      # the placeholder original exists on disk
        # Develop: "settings" (a dict, written as text), "raw" (text written as is), or neither (no row).
        self.settings = options.get("settings")
        self.raw = options.get("raw")
        self.as_blob = options.get("as_blob", False)
        self.null_text = options.get("null_text", False)
        self.expect_blocked = options.get("expect_blocked", False)
        # Adobe_images.orientation: two corner letters (Q12: AB = 1 and DA = 8 measured; the other six unverified).
        self.orientation = options.get("orientation", "AB")


# S23 Transform turn: Lightroom's manual Transform sliders on the turned photo 110. ADR-129 (orchestrator 2026-11-07): an
# observed case only (E-LRP batch 2/3 on orientations 6/8: Vertical alone, Aspect, Rotate, X/Y; Horizontal 0, Scale default),
# so the import oracle judges it rather than reporting it NOT RUN ("not yet observed in Lightroom").
ROTATED_TRANSFORM = dict(PerspectiveVertical=10, PerspectiveAspect=-20, PerspectiveRotate=1.5, PerspectiveX=5, PerspectiveY=-3)


def standard_photos():
    part = lambda category: mask("Mask/Image", MaskSubType=3, MaskSubCategoryID=category, MaskInverted=False)  # noqa: E731
    preset_copy = {"Amount": 0.8, "Name": "Synthetic Preset", "Parameters": {
        "MaskGroupBasedCorrections": [correction(mask("Mask/Image", MaskSubType=2))]}}
    return [
        Photo(101, "SYN_0001", 10, rating=5, pick=1, label="Red", settings=base_settings(
            LensProfileEnable=1, LensProfileName="Synthetic Lens Profile", Preset=preset_copy,
            MaskGroupBasedCorrections=[
                correction(mask(RADIAL, MaskInverted=False), mask(RADIAL, MaskInverted=True)),
                correction(mask("Mask/Image", MaskSubType=1, MaskInverted=False), part(2), part(3), part(4), part(5), part(6)),
            ])),
        Photo(102, "SYN_0002", 10, rating=0, pick=-1, label="Purple", settings=base_settings(
            profile="Adobe Standard", Look={"Name": "Adobe Color", "Copyright": "© Synthetic"},
            LensProfileEnable=1, LensProfileName="Synthetic Lens Profile",
            MaskGroupBasedCorrections=[correction(
                mask("Mask/Gradient"), mask("Mask/Paint"), mask("Mask/RangeMask"), mask("Mask/Image", MaskSubType=2),
                mask("Mask/Image", MaskSubType=1, MaskInverted=True), mask("Mask/FutureKind"))],
            GradientBasedCorrections=[correction(mask("Mask/Gradient"))])),
        Photo(103, "SYN_0003", 10, rating=2, label="Approved", settings={"ProcessVersion": "5.7", "Exposure": 1.0, "Brightness": 60}),
        Photo(104, "SYN_0004", 11, rating=3, label="Approved", settings=base_settings(process="11.0", profile="Adobe Standard")),
        Photo(105, "SYN_0005", 11, rating=4, pick=1, label="Green", raw="s = " + "{ " * 40 + "}" * 40 + "\n", expect_blocked=True),
        Photo(106, "SYN_0006", 11, rating=1, label="Blue"),
        Photo(107, "SYN_0007", 11, label="To Print", as_blob=True, settings=base_settings(
            MaskGroupBasedCorrections=[correction(mask(RADIAL))])),
        Photo(108, "SYN_0008", 20, raw="s = { -- a comment\n\tExposure2012 = 1,\n}\n", expect_blocked=True),
        Photo(109, "SYN_0009", 20, rating=3, settings=base_settings(
            Look={"Name": "Adobe Color"}, MaskGroupBasedCorrections=[correction(part(9), part(2))])),
        # ADR-129 item 6c: a photo Lightroom shows turned (BC, EXIF 6) with an axis-aligned crop at 0 degrees. Lightroom keeps
        # the crop in the unrotated sensor frame (crs-map/7 H5); the expected crop is in the expect file (sensor_frame_crop).
        # S23 Transform turn: and a manual Transform, which Lightroom keeps in the same frame (E-LRP batch 2 K2, batch 3 K2/X6);
        # the import oracle expects it through the orientation (lr_import_oracle.transform_frame).
        Photo(110, "SYN_0010", 20, orientation="BC", settings=base_settings(
            process="16.0", HasCrop=True, CropLeft=0.1, CropTop=0.2, CropRight=0.7, CropBottom=0.9, CropAngle=0, **ROTATED_TRANSFORM)),
        Photo(111, "SYN_0011", 20, settings=base_settings(process=None, profile=None), global_id="00000000-0000-4000-8000-00000000dupe"),
        Photo(112, "SYN_0012", 20, null_text=True, has_file=False, global_id="00000000-0000-4000-8000-00000000dupe"),
        # Virtual copies carry their own rating, label and settings.
        Photo(113, "SYN_0001", 10, master=101, copy_name="Copy 1", rating=1, label="Yellow",
              settings=base_settings(ConvertToGrayscale=True)),
        # Batch B1-I: this copy states a setting of every Beta 1 operator family (and what an import must not apply:
        # spot removals, a lens profile name; Luminance noise reduction, which an import baseline never takes; ADR-130: Dehaze now applies),
        # so the import oracle's field comparison (lr_import_oracle.py, V-L3-developFields) has every family to compare.
        Photo(114, "SYN_0002", 10, master=102, copy_name="Copy 1", pick=1, settings=base_settings(profile="Adobe Standard", **EVERY_OPERATOR)),
        # ADR-129 item 6 (virtual-copy frame): a virtual copy of the turned photo 110 with its own axis-aligned crop at 0 degrees.
        # Lightroom keeps it in the same unrotated sensor frame as its master's (they share the file); the import takes it through
        # the master's orientation (Adobe_images, which the copy's row repeats), exactly as 110's (sensorFrameCrops).
        Photo(115, "SYN_0010", 20, master=110, copy_name="Copy 1", orientation="BC", settings=base_settings(
            HasCrop=True, CropLeft=0.05, CropTop=0.3, CropRight=0.6, CropBottom=0.85, CropAngle=0)),
    ]


ROOTS = [
    # (id, name, another machine's path, relativePathFromCatalog)
    (1, "RootA", "/Volumes/OldMachineDisk/RootA/", None),
    (2, "RootB", "/Volumes/OldMachineDisk/RootB/", "originals/RootB/"),
]
FOLDERS = [(10, 1, "2026/"), (11, 1, "2026/trip/"), (20, 2, "")]   # (id, root, pathFromRoot)
MISSING_ORIGINAL = "SYN_0006"   # deliberately absent from located/RootA

SMART_RULES = (
    's = {\n\t{\n\t\tcriteria = "rating",\n\t\toperation = ">=",\n\t\tvalue = 3,\n\t},\n\t{\n\t\t{\n\t\t\tcriteria = "labelColor",\n'
    '\t\t\toperation = "==",\n\t\t\tvalue = 1,\n\t\t},\n\t\t{\n\t\t\tcriteria = "keywords",\n\t\t\toperation = "empty",\n\t\t},\n'
    '\t\tcombine = "union",\n\t},\n\tcombine = "intersect",\n}\n'
)
SMART_RULE_COUNT = 3


def is_parsed(photo):
    return (photo.settings is not None or photo.raw is not None) and not photo.expect_blocked and not photo.null_text


def masks_of(photo):
    """The mask components of the four top-level correction groups (the copy inside an
    applied-preset record does not count)."""
    found = []
    if not is_parsed(photo) or photo.settings is None:
        return found
    for group in ("MaskGroupBasedCorrections", "PaintBasedCorrections", "GradientBasedCorrections", "CircularGradientBasedCorrections"):
        for item in photo.settings.get(group, []):
            found.extend(item.get("CorrectionMasks", []))
    return found


def ai_name(component):
    sub_type, category, inverted = component.get("MaskSubType"), component.get("MaskSubCategoryID"), component.get("MaskInverted", False)
    if sub_type == 1:
        return "Background (inverted subject)" if inverted else "Subject"
    if sub_type == 2:
        return "Sky"
    if sub_type == 3:
        return PERSON_PARTS.get(category, f"Person part {category}" if category is not None else "Person part")
    return f"Other selection (type {sub_type})" if sub_type is not None else "Other selection"


def bump(counts, key, amount=1):
    counts[key] = counts.get(key, 0) + amount


def expected_develop(photos):
    """Develop and mask counts from the model (the import preview's page scan must equal them)."""
    counts = {}
    for key in ("edits.withSettings", "edits.withoutSettings", "edits.blocked", "edits.legacyProcess", "edits.otherProcess",
                "edits.unknownProcess", "edits.lensProfile", "edits.presetRecord", "masks.photos", "masks.photosAI", "masks.radial",
                "masks.linear", "masks.brush", "masks.range", "masks.ai", "masks.unknown"):
        counts[key] = 0
    shapes = {RADIAL: "masks.radial", "Mask/Gradient": "masks.linear", "Mask/Paint": "masks.brush", "Mask/Brush": "masks.brush",
              "Mask/RangeMask": "masks.range", "Mask/Image": "masks.ai"}
    for photo in photos:
        if photo.expect_blocked:
            bump(counts, "edits.blocked")
            continue
        if not is_parsed(photo):
            bump(counts, "edits.withoutSettings")
            continue
        bump(counts, "edits.withSettings")
        settings = photo.settings or {}
        process = settings.get("ProcessVersion")
        try:
            number = float(process)
        except (TypeError, ValueError):
            number = None
        if number is None:
            bump(counts, "edits.unknownProcess")
        elif number < 6.7:
            bump(counts, "edits.legacyProcess")
        elif process != CURRENT_PROCESS:
            bump(counts, "edits.otherProcess")
        if settings.get("CameraProfile"):
            bump(counts, "edits.cameraProfile|" + settings["CameraProfile"])
        look = settings.get("Look", {}).get("Name") if isinstance(settings.get("Look"), dict) else None
        if look:
            bump(counts, "edits.look|" + look)
        if settings.get("LensProfileName"):
            bump(counts, "edits.lensProfile")
        if settings.get("Preset"):
            bump(counts, "edits.presetRecord")
        components = masks_of(photo)
        if components:
            bump(counts, "masks.photos")
        if any(c["What"] == "Mask/Image" for c in components):
            bump(counts, "masks.photosAI")
        for component in components:
            bump(counts, shapes.get(component["What"], "masks.unknown"))
            if component["What"] == "Mask/Image":
                bump(counts, "masks.aiKind|" + ai_name(component))
    return counts


# The displayed corners, A…D clockwise from the top-left, in unit-square coordinates (x right, y down).
DISPLAYED_CORNERS = {"A": (0, 0), "B": (1, 0), "C": (1, 1), "D": (0, 1)}


def sensor_frame_crop(code, crop):
    """ADR-129 item 6c, crs-map/7 H5 at 0 degrees, from the corner notation alone: Lightroom's crop edges are fractions of
    the unrotated sensor frame; shown with orientation `code`, the stored top-left corner lands on the displayed corner of
    the code's first letter and the stored top-right on its second. The square's symmetry that does this maps a stored
    unit-square point (x, y) to P + x·(Q − P) + y·(R − P), with P, Q the two letters' corners and R the corner next to P
    that is not Q (where the stored bottom-left lands). Edges in millionths; the result is the displayed rectangle."""
    p, q = DISPLAYED_CORNERS[code[0]], DISPLAYED_CORNERS[code[1]]
    r = next(c for c in DISPLAYED_CORNERS.values() if c not in (p, q) and abs(c[0] - p[0]) + abs(c[1] - p[1]) == 1)

    def shown(x, y):
        return (p[0] * 1_000_000 + x * (q[0] - p[0]) + y * (r[0] - p[0]), p[1] * 1_000_000 + x * (q[1] - p[1]) + y * (r[1] - p[1]))

    a, b = shown(crop["left"], crop["top"]), shown(crop["right"], crop["bottom"])
    return {"left": min(a[0], b[0]), "top": min(a[1], b[1]), "right": max(a[0], b[0]), "bottom": max(a[1], b[1])}


def sensor_frame_crops(photos):
    """{id: {orientation, lightroom, expected[, master]}} of every photo with a turned Lightroom orientation and an axis-aligned
    crop. ADR-129 item 6: a virtual copy shares its master's file, so its crop is in the same sensor frame and is taken through
    its master's orientation (`master` names it); a copy whose own row states another orientation is left out (not stated)."""
    by_id = {photo.id: photo for photo in photos}
    found = {}
    for photo in photos:
        settings = photo.settings or {}
        code = photo.orientation
        if photo.master is not None:
            code = by_id[photo.master].orientation if photo.master in by_id else None
            if code is None or photo.orientation not in (None, code):
                continue
        if code == "AB" or not settings.get("HasCrop") or settings.get("CropAngle", 0) != 0:
            continue
        crop = {edge: round(settings["Crop" + edge.capitalize()] * 1_000_000) for edge in ("left", "top", "right", "bottom")}
        found[str(photo.id)] = dict({"orientation": code, "lightroom": crop, "expected": sensor_frame_crop(code, crop)},
                                    **({"master": photo.master} if photo.master is not None else {}))
    return found


# ---- Writing one catalog ----------------------------------------------------------------------

def write_photos(connection, photos, version):
    for photo in photos:
        if photo.master is None and photo.has_file:
            insert(connection, "AgLibraryFile", id_local=photo.id + 1000, id_global=f"FILE-{photo.id}", baseName=photo.name,
                   extension="CR3", folder=photo.folder, originalFilename=photo.name + ".CR3", sidecarExtensions="")
        root_file = (photo.master or photo.id) + 1000 if photo.has_file else 9999
        insert(connection, "Adobe_images", id_local=photo.id, id_global=photo.global_id, rootFile=root_file,
               captureTime="2026-01-02T03:04:05.67", orientation=photo.orientation, fileFormat="RAW", masterImage=photo.master,
               copyName=photo.copy_name, fileWidth=6960, fileHeight=4640, touchTime=0.0,
               rating=float(photo.rating) if photo.rating else None, pick=float(photo.pick), colorLabels=photo.label)
        if photo.settings is not None or photo.raw is not None or photo.null_text:
            text = None if photo.null_text else (photo.raw if photo.raw is not None else settings_text(photo.settings))
            stored = framed(text.encode("utf-8")) if photo.as_blob and text is not None else text
            columns = {"id_local": photo.id + 2000, "image": photo.id, "text": stored, "processVersion": "15.4", "hasMasks": 0, "hasAIMasks": 0}
            if version >= 1504001:
                columns["aiEditStatus"] = 0
            insert(connection, "Adobe_imageDevelopSettings", **columns)
        insert(connection, "Adobe_AdditionalMetadata", id_local=photo.id + 3000, image=photo.id, xmp=framed(xmp_packet("Synthetic City")))


def write_standard(path, version=1504001, photos=None, db_version=None, drop_tables=(), drop_columns=None):
    """Writes the standard fixture and returns its expected counts."""
    photos = standard_photos() if photos is None else photos
    connection = sqlite3.connect(path)
    create_schema(connection, version, drop_tables=drop_tables, drop_columns=drop_columns)
    has = lambda table: table not in drop_tables  # noqa: E731
    insert(connection, "Adobe_variablesTable", id_local=1, name="Adobe_DBVersion", value=str(db_version or version))
    insert(connection, "Adobe_variablesTable", id_local=2, name="Adobe_CrsVersion", value="18.0.0")
    insert(connection, "Adobe_variablesTable", id_local=3, name="AgLibraryKeyword_rootTagID", value="200")
    # S23b: the catalog identity variable (recalled name; the value is synthetic).
    insert(connection, "Adobe_variablesTable", id_local=4, name="Adobe_storeProviderID", value=f"SYNTHETIC-STORE-{db_version or version}-0001")
    for identifier, name, absolute, relative in ROOTS:
        insert(connection, "AgLibraryRootFolder", id_local=identifier, id_global=f"ROOT-{identifier}", absolutePath=absolute, name=name,
               relativePathFromCatalog=relative)
    for identifier, root, path_from_root in FOLDERS:
        insert(connection, "AgLibraryFolder", id_local=identifier, id_global=f"FOLDER-{identifier}", pathFromRoot=path_from_root, rootFolder=root)
    write_photos(connection, photos, version)

    # History: two framed steps and one with a corrupt length prefix on 101; a text step on 102.
    step = framed(settings_text(base_settings()).encode("utf-8"))
    corrupt = bytearray(step)
    corrupt[3] ^= 0x7F
    history = [(1, 101, "Import", step, 1.0), (2, 101, "Exposure", framed(settings_text(base_settings(Exposure2012=1.0)).encode("utf-8")), 2.0),
               (3, 101, "Corrupt", bytes(corrupt), 3.0), (4, 102, "Text step", settings_text(base_settings()), 4.0)]
    for identifier, image, name, text, date in history:
        insert(connection, "Adobe_libraryImageDevelopHistoryStep", id_local=identifier, id_global=f"H-{identifier}", image=image, text=text,
               name=name, dateCreated=date)
    snapshot = {"id_local": 1, "id_global": "S-1", "image": 101, "text": settings_text(base_settings()), "name": "Before", "snapshotID": "S-1", "locked": 0}
    insert(connection, "Adobe_libraryImageDevelopSnapshot", **snapshot)

    # Keywords: root 200; Places > Japan > Kyoto; a person keyword; a two-node parent cycle.
    keywords = [(200, None, None, None), (201, "Places", 200, None), (202, "Japan", 201, None), (203, "Kyoto", 202, None),
                (204, "Synthetic Person", 200, "person"), (205, "Cycle A", 206, None), (206, "Cycle B", 205, None)]
    keyword_links = [(101, 203), (102, 203), (101, 204), (113, 201), (104, 202)]
    synonyms = [(203, "Miyako"), (202, "Nippon")]
    if has("AgLibraryKeyword"):
        for identifier, name, parent, kind in keywords:
            values = {"id_local": identifier, "id_global": f"K-{identifier}", "name": name, "keywordType": kind, "includeOnExport": 1}
            if "parent" not in (drop_columns or {}).get("AgLibraryKeyword", []):
                values["parent"] = parent
            insert(connection, "AgLibraryKeyword", **values)
        for index, (image, tag) in enumerate(keyword_links):
            insert(connection, "AgLibraryKeywordImage", id_local=index + 1, image=image, tag=tag)
        for index, (keyword, name) in enumerate(synonyms):
            insert(connection, "AgLibraryKeywordSynonym", id_local=index + 1, keyword=keyword, name=name)

    # Collections: a set, collections (two in a parent cycle), smart collections (one unreadable),
    # Book and Slideshow collections, an internal system collection and the Quick Collection.
    collections = [
        (300, "com.adobe.ag.library.group", "Synthetic Set", None, 0),
        (301, "com.adobe.ag.library.collection", "Synthetic Collection", 300, 0),
        (302, "com.adobe.ag.library.smart_collection", "Synthetic Smart", 300, 0),
        (303, "com.adobe.ag.library.smart_collection", "Unreadable Smart", None, 0),
        (304, "com.adobe.ag.book.book", "Synthetic Book", None, 0),
        (305, "com.adobe.ag.slideshow.slideshow", "Synthetic Slideshow", None, 0),
        (306, "com.adobe.ag.slideshow.unsaved", "Unsaved Slideshow", None, 1),
        (307, "com.adobe.ag.library.collection", "Quick Collection", None, 1),
        (308, "com.adobe.ag.library.collection", "Cycle One", 309, 0),
        (309, "com.adobe.ag.library.collection", "Cycle Two", 308, 0),
    ]
    for identifier, creation, name, parent, system in collections:
        insert(connection, "AgLibraryCollection", id_local=identifier, creationId=creation, name=name, parent=parent, systemOnly=float(system))
    insert(connection, "AgLibraryCollectionContent", id_local=1, collection=302, owningModule="ag.library.smart_collection", content=SMART_RULES)
    insert(connection, "AgLibraryCollectionContent", id_local=2, collection=303, owningModule="ag.library.smart_collection",
           content="s = { -- not data\n}\n")
    insert(connection, "AgLibraryCollectionContent", id_local=3, collection=304, owningModule="com.adobe.ag.book", content="layout")
    members = [(301, 102, 1.0, 0), (301, 101, 2.0, 1), (301, 113, 3.0, 0), (304, 104, 1.0, 0), (307, 105, 1.0, 0), (307, 106, 2.0, 0)]
    for index, (collection, image, position, pick) in enumerate(members):
        insert(connection, "AgLibraryCollectionImage", id_local=index + 1, collection=collection, image=image, positionInCollection=position,
               pick=float(pick))
    insert(connection, "AgLibraryPublishedCollection", id_local=1, creationId="com.adobe.lightroom.export.synthetic", name="Synthetic Publish")

    stacks = {400: [101, 102, 105], 401: [109, 110]}
    if has("AgLibraryFolderStack"):
        row = 0
        for stack, images in stacks.items():
            insert(connection, "AgLibraryFolderStack", id_local=stack, id_global=f"ST-{stack}", collapsed=1)
            for position, image in enumerate(images):
                row += 1
                insert(connection, "AgLibraryFolderStackImage", id_local=row, image=image, stack=stack, position=float(position + 1), collapsed=1)
    if has("AgLibraryCollectionStack"):
        insert(connection, "AgLibraryCollectionStack", id_local=1, collection=301, collapsed=0)

    iptc = [(101, "A synthetic caption", "© Synthetic"), (102, "", "© Synthetic"), (103, "", ""), (104, None, None)]
    for index, (image, caption, copyright_text) in enumerate(iptc):
        insert(connection, "AgLibraryIPTC", id_local=index + 1, image=image, caption=caption, copyright=copyright_text)
    for index, (image, gps) in enumerate([(101, 1.0), (102, 1.0), (103, 0.0)]):
        insert(connection, "AgHarvestedExifMetadata", id_local=index + 1, image=image, hasGPS=gps, gpsLatitude=35.0, gpsLongitude=135.7)

    # Counted only ("not imported").
    insert(connection, "AgLibraryFace", id_local=1, image=101)
    insert(connection, "AgVideoInfo", id_local=1, image=112)
    insert(connection, "AgLibraryFolderLabel", id_local=1, folder=10, label="Red")
    insert(connection, "AgLibraryCollectionCoverImage", collection=301, collectionImage=1)
    insert(connection, "AgDNGProxyInfo", id_local=1, fileUUID="FILE-101", status="valid")
    if version >= 1504001:
        insert(connection, "AgLibraryImageCullingScore", id_local=1, image=101)
        insert(connection, "AgLibraryImageCullingScore", id_local=2, image=102)
        insert(connection, "AgLibraryImageEmbeddings", id_local=1, image=101)
        insert(connection, "AgLibraryDuplicateStack", id_local=1)
    connection.commit()
    connection.close()

    # ---- Expected counts (from the model above) ----
    masters = [p for p in photos if p.master is None]
    copies = [p for p in photos if p.master is not None]
    labels = {}
    for photo in photos:
        if photo.label and photo.label not in DEFAULT_LABELS:
            bump(labels, photo.label)
    entries = {
        "photos.total": len(photos), "photos.masters": len(masters), "photos.virtualCopies": len(copies),
        "photos.withoutFile": sum(1 for p in photos if not p.has_file),
        "photos.picked": sum(1 for p in photos if p.pick == 1), "photos.rejected": sum(1 for p in photos if p.pick == -1),
        "photos.rated": sum(1 for p in photos if p.rating),
        "photos.defaultLabel": sum(1 for p in photos if p.label in DEFAULT_LABELS),
        "folders.roots": len(ROOTS), "folders.folders": len(FOLDERS),
        "collections.sets": 1, "collections.regular": 3, "collections.smart": 2, "collections.smartRules": SMART_RULE_COUNT,
        "collections.smartUnreadable": 1, "collections.quickPhotos": 2, "collections.otherModule|Book": 1,
        "collections.otherModule|Slideshow": 1, "collections.publish": 1, "collections.system": 1, "collections.memberships": len(members),
        "metadata.captionOrCopyright": 2, "metadata.gps": 2, "metadata.packets": len(photos),
        "edits.historySteps": len(history), "edits.snapshots": 1,
        "unsupported.faces": 1, "unsupported.videos": 1, "unsupported.folderLabels": 1, "unsupported.collectionCovers": 1,
        "unsupported.smartPreviews": 1, "unsupported.collectionFlags": 1,
    }
    for label, count in labels.items():
        entries["photos.customLabel|" + label] = count
    skipped = []
    if has("AgLibraryKeyword") and "parent" not in (drop_columns or {}).get("AgLibraryKeyword", []):
        entries.update({"keywords.keywords": sum(1 for k in keywords if k[2] is not None), "keywords.person": 1,
                        "keywords.synonyms": len(synonyms), "keywords.assignments": len(keyword_links)})
    else:
        skipped.append("keywords")
    if has("AgLibraryFolderStack"):
        entries.update({"stacks.stacks": len(stacks), "stacks.members": sum(len(v) for v in stacks.values())})
    else:
        skipped.append("stacks")
    if has("AgLibraryCollectionStack"):
        entries["unsupported.collectionStacks"] = 1
    if version >= 1504001:
        entries.update({"unsupported.culling": 3, "unsupported.duplicateStacks": 1})
    entries.update(expected_develop(photos))

    folder_root = {identifier: root for identifier, root, _ in FOLDERS}
    folder_path = {identifier: path_from_root for identifier, _, path_from_root in FOLDERS}
    roots = []
    for identifier, name, _, relative in ROOTS:
        files = [folder_path[p.folder] + p.name + ".CR3" for p in masters if p.has_file and folder_root[p.folder] == identifier]
        roots.append({
            "id": identifier, "name": name, "relativePathFromCatalog": relative,
            "folders": sum(1 for _, root, _ in FOLDERS if root == identifier),
            "photos": sum(1 for p in photos if p.has_file and folder_root[p.folder] == identifier),
            "files": sorted(files),
        })
    return {
        "catalog": os.path.basename(path), "dbVersion": str(db_version or version), "cameraRawVersion": "18.0.0",
        "entries": entries, "roots": roots, "skippedFamilies": skipped,
        "history": {"101": {"steps": 3, "unreadable": 1, "names": ["Import", "Exposure", "Corrupt"]}, "102": {"steps": 1, "unreadable": 0}},
        "sensorFrameCrops": sensor_frame_crops(photos),
    }


def write_expect(path, expect):
    with open(path + ".expect.json", "w", encoding="utf-8") as handle:
        json.dump(expect, handle, indent=1, sort_keys=True)
        handle.write("\n")


def touch(path):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb"):
        pass


def place_original(path, relative):
    """A placeholder original with content unique to its path (S23b: the import hashes online
    originals, and byte-identical files would be one photo, ADR-050.3). Not an image."""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as handle:
        handle.write(b"TruongRoom synthetic placeholder original: " + relative.encode("utf-8") + b"\n")


def fresh(folder):
    if os.path.isdir(folder):
        shutil.rmtree(folder)
    os.makedirs(folder)
    return folder


# ---- Fixtures ---------------------------------------------------------------------------------

def make_standard(out, version, name):
    folder = fresh(os.path.join(out, f"standard-{version}"))
    path = os.path.join(folder, name)
    expect = write_standard(path, version)
    # Originals: RootB next to the catalog (relativePathFromCatalog), RootA under located/ with
    # one file missing. Empty placeholder files with synthetic names.
    located = {}
    for root in expect["roots"]:
        base = os.path.join(folder, "originals", "RootB") if root["name"] == "RootB" else os.path.join(folder, "located", "RootA")
        present = [f for f in root["files"] if MISSING_ORIGINAL not in f]
        for relative in present:
            place_original(os.path.join(base, relative), root["name"] + "/" + relative)
        located[root["name"]] = {"folder": os.path.relpath(base, folder), "matched": len(present), "checked": len(root["files"])}
    expect["originals"] = located
    write_expect(path, expect)
    return path


def make_wal(out):
    """A catalog copied while its writer still had unflushed frames: two photos exist only in
    the write-ahead log (made with SQLite itself on a synthetic catalog, never a Lightroom file)."""
    folder = fresh(os.path.join(out, "wal"))
    work = fresh(os.path.join(out, "wal-work"))
    live = os.path.join(work, "Live.lrcat")
    photos = standard_photos()
    expect = write_standard(live, 1504001, photos=photos)
    without_wal = dict(expect["entries"])
    connection = sqlite3.connect(live)
    connection.execute("PRAGMA journal_mode = WAL")
    connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    connection.execute("PRAGMA wal_autocheckpoint = 0")
    extra = [Photo(201, "SYN_0201", 20, rating=5, label="Red", settings=base_settings(
                 MaskGroupBasedCorrections=[correction(mask(RADIAL), mask("Mask/Image", MaskSubType=1))])),
             Photo(202, "SYN_0202", 20, pick=1)]
    write_photos(connection, extra, 1504001)
    connection.commit()
    # Copy while the writer is still open, so nothing has been checkpointed.
    shutil.copyfile(live, os.path.join(folder, "Wal.lrcat"))
    shutil.copyfile(live + "-wal", os.path.join(folder, "Wal.lrcat-wal"))
    connection.close()
    shutil.rmtree(work)
    all_photos = photos + extra
    expect["catalog"] = "Wal.lrcat"
    entries = expect["entries"]
    for key in list(entries):
        if key.startswith("edits.") and key not in ("edits.historySteps", "edits.snapshots") or key.startswith("masks."):
            del entries[key]
    entries.update(expected_develop(all_photos))
    entries.update({
        "photos.total": len(all_photos), "photos.masters": sum(1 for p in all_photos if p.master is None),
        "photos.picked": sum(1 for p in all_photos if p.pick == 1), "photos.rated": sum(1 for p in all_photos if p.rating),
        "photos.defaultLabel": sum(1 for p in all_photos if p.label in DEFAULT_LABELS), "metadata.packets": len(all_photos),
    })
    for root in expect["roots"]:
        if root["name"] == "RootB":
            root["photos"] += len(extra)
            root["files"] = sorted(root["files"] + [p.name + ".CR3" for p in extra])
    expect["walOnly"] = {"photos": len(extra), "photosTotalWithoutWal": without_wal["photos.total"]}
    write_expect(os.path.join(folder, "Wal.lrcat"), expect)
    assert os.path.getsize(os.path.join(folder, "Wal.lrcat-wal")) > 0


def make_refusals(out):
    locked = fresh(os.path.join(out, "locked"))
    write_expect(os.path.join(locked, "Locked.lrcat"), write_standard(os.path.join(locked, "Locked.lrcat")))
    with open(os.path.join(locked, "Locked.lrcat.lock"), "w", encoding="utf-8") as handle:
        handle.write("synthetic lock\n")
    journal = fresh(os.path.join(out, "journal"))
    write_expect(os.path.join(journal, "Journal.lrcat"), write_standard(os.path.join(journal, "Journal.lrcat")))
    with open(os.path.join(journal, "Journal.lrcat-journal"), "wb") as handle:
        handle.write(b"\xd9\xd5\x05\xf9\x20\xa1\x63\xd7" + bytes(504))
    # An empty journal is not a refusal.
    empty = fresh(os.path.join(out, "empty-journal"))
    write_expect(os.path.join(empty, "EmptyJournal.lrcat"), write_standard(os.path.join(empty, "EmptyJournal.lrcat")))
    touch(os.path.join(empty, "EmptyJournal.lrcat-journal"))
    touch(os.path.join(empty, "EmptyJournal.lrcat-wal"))

    version = fresh(os.path.join(out, "unsupported-version"))
    write_standard(os.path.join(version, "Synthetic13.lrcat"), 1400000, db_version=1300000)

    truncated = fresh(os.path.join(out, "truncated"))
    source = os.path.join(locked, "Locked.lrcat")
    with open(source, "rb") as reader, open(os.path.join(truncated, "Truncated.lrcat"), "wb") as writer:
        writer.write(reader.read(300))
    # Half a catalog: the header is intact, later pages are missing.
    half = fresh(os.path.join(out, "truncated-half"))
    with open(source, "rb") as reader, open(os.path.join(half, "TruncatedHalf.lrcat"), "wb") as writer:
        writer.write(reader.read(os.path.getsize(source) // 2))
    not_sqlite = fresh(os.path.join(out, "not-sqlite"))
    with open(os.path.join(not_sqlite, "NotACatalog.lrcat"), "w", encoding="utf-8") as handle:
        handle.write("This is not a catalog.\n" * 64)
    other = fresh(os.path.join(out, "not-lightroom"))
    connection = sqlite3.connect(os.path.join(other, "Other.lrcat"))
    connection.execute("CREATE TABLE notes (id INTEGER PRIMARY KEY, body)")
    connection.execute("INSERT INTO notes (body) VALUES ('synthetic')")
    connection.commit()
    connection.close()


def make_missing_column(out):
    folder = fresh(os.path.join(out, "missing-column"))
    path = os.path.join(folder, "MissingColumn.lrcat")
    expect = write_standard(path, 1504001, drop_tables=("AgLibraryFolderStack", "AgLibraryFolderStackImage", "AgLibraryCollectionStack",
                                                         "AgLibraryCollectionStackImage"),
                            drop_columns={"AgLibraryKeyword": ["parent"]})
    write_expect(path, expect)


def make_wrong_types(out):
    """Values of unexpected storage classes, and a view named like a contract table: the reader
    must neither trap nor guess."""
    folder = fresh(os.path.join(out, "wrong-types"))
    path = os.path.join(folder, "WrongTypes.lrcat")
    connection = sqlite3.connect(path)
    create_schema(connection, 1504001, drop_tables=("AgLibraryFace",), untyped_keys=("Adobe_images", "AgLibraryRootFolder"))
    insert(connection, "Adobe_variablesTable", id_local=1, name="Adobe_DBVersion", value=1504001.0)   # a REAL
    insert(connection, "Adobe_variablesTable", id_local=2, name="Adobe_CrsVersion", value=b"\x00\x01")
    insert(connection, "AgLibraryRootFolder", id_local=1, id_global="R", absolutePath=b"\xff\xfe", name=7, relativePathFromCatalog=3.5)
    insert(connection, "AgLibraryRootFolder", id_local="not a number", id_global="R2", absolutePath="/x/", name="Text key")
    insert(connection, "AgLibraryFolder", id_local=10, id_global="F", pathFromRoot=5, rootFolder=1)
    insert(connection, "AgLibraryFile", id_local=1001, id_global="FILE", baseName="SYN_TYPES", extension=9, folder=10)
    insert(connection, "AgLibraryFile", id_local=1002, id_global="FILE2", baseName=b"\x01\x02", extension="CR3", folder=10)
    good = settings_text(base_settings(MaskGroupBasedCorrections=[correction(mask(RADIAL))]))
    rows = [
        # (id_local, masterImage, rating, pick, colorLabels, develop text or a marker)
        (1, None, "five", b"\x01", 7, good),
        (2, "x", 3.0, 1.0, "Red", 42),                 # develop text is an INTEGER
        (3, None, None, -1.0, "Custom Text", 1.5),      # … a REAL
        ("abc", None, 2.0, 0.0, "", good),             # a TEXT id_local: never paged
        (4.0, None, 9.0, 2.0, None, None),             # an integral REAL id_local is not an integer key
        (5, None, 4.0, 0.0, b"\x00", "NO ROW"),
    ]
    for identifier, master, rating, pick, label, text in rows:
        insert(connection, "Adobe_images", id_local=identifier, id_global=f"IMG-{identifier}", rootFile=1001, captureTime=20260102,
               orientation=1, fileFormat=b"RAW", masterImage=master, rating=rating, pick=pick, colorLabels=label)
        if text != "NO ROW":
            insert(connection, "Adobe_imageDevelopSettings", image=identifier, text=text)
    insert(connection, "Adobe_imageDevelopSettings", image="1", text=good)          # image as TEXT '1'
    insert(connection, "Adobe_libraryImageDevelopHistoryStep", id_local=1, image=1, text=2.5, name=b"\x00", dateCreated="yesterday")
    insert(connection, "AgLibraryCollection", id_local=1, creationId=12, name=None, parent="x", systemOnly="yes")
    insert(connection, "AgLibraryCollection", id_local=2, creationId="com.adobe.ag.library.smart_collection", name="S", systemOnly=None)
    insert(connection, "AgLibraryCollectionContent", id_local=1, collection=2, owningModule="ag.library.smart_collection", content=99)
    connection.execute('CREATE VIEW "AgLibraryFace" AS SELECT id_local, id_local AS image FROM "Adobe_images"')
    connection.commit()
    connection.close()
    expect = {
        "catalog": "WrongTypes.lrcat", "dbVersion": "1504001", "skippedFamilies": [],
        "entries": {
            "photos.total": 6, "photos.masters": 5, "photos.virtualCopies": 1, "photos.withoutFile": 0,
            "folders.roots": 2, "folders.folders": 1,
            "photos.picked": 1, "photos.rejected": 1, "photos.rated": 3, "photos.defaultLabel": 1, "photos.customLabel|Custom Text": 1,
            "collections.smart": 1, "collections.smartUnreadable": 1, "collections.smartRules": 0, "collections.system": 1,
            # Paged photos are the INTEGER keys 1, 2, 3 and 5.
            "edits.withSettings": 1, "edits.blocked": 2, "edits.withoutSettings": 1, "masks.photos": 1, "masks.radial": 1,
            "edits.cameraProfile|Camera Faithful": 1,
            "edits.historySteps": 1,
        },
        "absentEntries": ["unsupported.faces"],
        "pagedPhotos": [1, 2, 3, 5],
        "roots": [{"id": 1, "name": "", "photos": 6, "folders": 1}],
    }
    write_expect(path, expect)


def make_oversized(out):
    folder = fresh(os.path.join(out, "oversized"))
    path = os.path.join(folder, "Oversized.lrcat")
    big = "s = { Note = " + quote("x" * (LUA_LIMIT - 8)) + " }\n"
    assert len(big) > LUA_LIMIT
    photos = [Photo(101, "SYN_0001", 10, raw=big, expect_blocked=True), Photo(102, "SYN_0002", 10, settings=base_settings())]
    connection = sqlite3.connect(path)
    create_schema(connection, 1504001)
    insert(connection, "Adobe_variablesTable", id_local=1, name="Adobe_DBVersion", value="1504001")
    insert(connection, "AgLibraryRootFolder", id_local=1, id_global="ROOT-1", absolutePath="/Volumes/OldMachineDisk/RootA/", name="RootA")
    insert(connection, "AgLibraryFolder", id_local=10, id_global="FOLDER-10", pathFromRoot="", rootFolder=1)
    write_photos(connection, photos, 1504001)
    connection.commit()
    connection.close()
    entries = {"photos.total": 2, "photos.masters": 2, "photos.virtualCopies": 0, "folders.roots": 1, "folders.folders": 1, "metadata.packets": 2}
    entries.update(expected_develop(photos))
    write_expect(path, {"catalog": "Oversized.lrcat", "dbVersion": "1504001", "skippedFamilies": [], "entries": entries})


def make_many(out, count):
    """`count` photos cycling through four develop shapes, for paging (pages of at most 32)."""
    folder = fresh(os.path.join(out, "many"))
    path = os.path.join(folder, "Many.lrcat")
    shapes = [
        lambda: {"settings": base_settings(MaskGroupBasedCorrections=[correction(mask(RADIAL), mask(RADIAL, MaskInverted=True))])},
        lambda: {"settings": base_settings(profile="Adobe Standard", Look={"Name": "Adobe Color"})},
        lambda: {"settings": base_settings(MaskGroupBasedCorrections=[correction(mask("Mask/Image", MaskSubType=1))])},
        lambda: {},
    ]
    photos = [Photo(1000 + index, f"SYN_{index:05d}", 10, rating=index % 6, **shapes[index % 4]()) for index in range(count)]
    connection = sqlite3.connect(path)
    create_schema(connection, 1504001)
    insert(connection, "Adobe_variablesTable", id_local=1, name="Adobe_DBVersion", value="1504001")
    insert(connection, "AgLibraryRootFolder", id_local=1, id_global="ROOT-1", absolutePath="/Volumes/OldMachineDisk/RootA/", name="RootA")
    insert(connection, "AgLibraryFolder", id_local=10, id_global="FOLDER-10", pathFromRoot="2026/", rootFolder=1)
    write_photos(connection, photos, 1504001)
    connection.commit()
    connection.close()
    entries = {"photos.total": count, "photos.masters": count, "photos.virtualCopies": 0, "photos.rated": sum(1 for p in photos if p.rating),
               "metadata.packets": count, "folders.roots": 1, "folders.folders": 1}
    entries.update(expected_develop(photos))
    write_expect(path, {"catalog": "Many.lrcat", "dbVersion": "1504001", "skippedFamilies": [], "entries": entries,
                        "roots": [{"id": 1, "name": "RootA", "photos": count, "folders": 1}]})


# ---- S23c: previews, Smart Previews and relinking ----------------------------------------------

# Lightroom Classic 14/15 side files (observed on a lab copy, store version 13): previews.db plus
# one plain JPEG per pyramid level at <Name> Previews.lrdata/<uuid[0]>/<uuid[0:4]>/<uuid>-<digest>_<long side>.
# The file name's long side is written as an integer ("_320"), as observed. The Smart Preview
# layout <Name> Smart Previews.lrdata/<uuid[0]>/<uuid[0:4]>/<uuid>.dng is RECALLED AND UNVERIFIED:
# no real Smart Preview has been observed (docs/13; E-SP is phase 2).
RELINK_ROOTS = [(1, "RelinkRoot", "/Volumes/OldMachineDisk/RelinkRoot/"), (2, "ProxyRoot", "/Volumes/OldMachineDisk/ProxyRoot/")]
RELINK_FOLDERS = [(10, 1, "2025/"), (20, 2, "")]
PYRAMID_LEVELS = {320: 1.0, 855: 2.0, 1710: 3.0, 3420: 4.0}     # longDimension -> level
PREVIEW_LIMIT = 1024             # the importer keeps the largest level whose long side is <= this
ORIGINAL_SIZE = (64, 48)         # every provided original (relink-originals/, existing/)
SMART_PREVIEW_LIMIT = 2560

PREVIEW_SCHEMA = (
    "CREATE TABLE StoreInfo (version NOT NULL)",
    "CREATE TABLE Pyramid (uuid NOT NULL, digest NOT NULL, colorProfile NOT NULL, fileTimeStamp, quality NOT NULL, "
    "croppedWidth NOT NULL, croppedHeight NOT NULL, pyramidFileTimeStamp, fingerprint, fromProxy)",
    "CREATE UNIQUE INDEX index_uuid_digest ON Pyramid(uuid, digest)",
    "CREATE TABLE PyramidLevel (uuid NOT NULL, digest NOT NULL, level NOT NULL, longDimension NOT NULL, lastAccess NOT NULL, "
    "width NOT NULL, height NOT NULL, fileSize)",
    "CREATE UNIQUE INDEX index_uuid_digest_level ON PyramidLevel(uuid, digest, level)",
    "CREATE TABLE ImageCacheEntry (imageId NOT NULL, uuid NOT NULL, digest NOT NULL, orientation)",
    "CREATE UNIQUE INDEX index_imageId ON ImageCacheEntry(imageId)",
    # Present in the observed store but unused by the importer. Their columns are assumed.
    "CREATE TABLE DeletedPyramid (uuid NOT NULL, digest NOT NULL)",
    "CREATE TABLE MotionPreview (uuid NOT NULL, digest NOT NULL)",
    "CREATE TABLE FacePreview (uuid NOT NULL, digest NOT NULL)",
)


class RelinkPhoto(Photo):
    """A Photo with the S23c side-file facts. `levels`: longDimension -> "valid" | "missing" (a
    row, no file) | "truncated" (the first half of the file). `smart`: None (no AgDNGProxyInfo
    row) | ("valid", width, height, tiled) | "corrupt" | "absent". `original`: None (not provided)
    | "own" | "duplicate" (byte-identical to existing/EXIST_<n>.jpg)."""

    def __init__(self, identifier, base, extension, folder, **options):
        super().__init__(identifier, base, folder, **options)
        self.extension = extension
        self.file_format = options.get("file_format", "JPG")
        self.size = options.get("size", ORIGINAL_SIZE)
        self.levels = options.get("levels", {})
        self.smart = options.get("smart")
        self.original = options.get("original")
        self.file_global = f"5A1E0000-0000-4000-8000-{identifier:012d}"

    @property
    def file_name(self):
        return f"{self.name}.{self.extension}"


# Every RelinkPhoto's Lightroom captureTime, and the same instant as a camera writes it into EXIF
# (floating local, no offset): the relink identity rule compares them to the second.
RELINK_CAPTURE_TIME = "2026-01-02T03:04:05.67"
RELINK_EXIF_TIME = ("2026:01:02 03:04:05", "67")


def exif_app1(date_time_original, subsecond):
    """An APP1 Exif segment (little-endian TIFF) with IFD0 -> Exif IFD holding DateTimeOriginal (0x9003)
    and SubSecTimeOriginal (0x9291) only. Synthetic and project-made."""
    text = date_time_original.encode("ascii") + b"\x00"
    sub = subsecond.encode("ascii") + b"\x00"
    assert len(text) == 20 and len(sub) <= 4
    ifd0 = 8
    exif_ifd = ifd0 + 2 + 12 + 4
    data_at = exif_ifd + 2 + 2 * 12 + 4
    tiff = b"II*\x00" + struct.pack("<I", ifd0)
    tiff += struct.pack("<H", 1) + struct.pack("<HHII", 0x8769, 4, 1, exif_ifd) + struct.pack("<I", 0)
    tiff += struct.pack("<H", 2) + struct.pack("<HHII", 0x9003, 2, len(text), data_at)
    tiff += struct.pack("<HHI", 0x9291, 2, len(sub)) + sub.ljust(4, b"\x00") + struct.pack("<I", 0)
    tiff += text
    payload = b"Exif\x00\x00" + tiff
    return b"\xFF\xE1" + struct.pack(">H", len(payload) + 2) + payload


def original_jpeg(width, height, color_fn):
    """A relink original: lightroom_media's JPEG with the Exif segment after its JFIF APP0."""
    segments, scan = lightroom_media.jpeg_parts(width, height, color_fn)
    return b"\xFF\xD8" + segments[0] + exif_app1(*RELINK_EXIF_TIME) + b"".join(segments[1:]) + scan + b"\xFF\xD9"


def relink_photos():
    raw = {"extension": "CR3", "file_format": "RAW", "size": (6960, 4640)}
    return [
        RelinkPhoto(1001, "REL_0001", "JPG", 10, rating=3, settings=base_settings(), levels={320: "valid", 855: "valid"}, original="own"),
        RelinkPhoto(1002, "REL_0002", "JPG", 10, settings=base_settings(Exposure2012=0.75), levels={320: "valid"}, original="own"),
        RelinkPhoto(1003, "REL_0003", "JPG", 10, levels={320: "valid", 855: "truncated"}, original="duplicate"),
        RelinkPhoto(1004, "REL_0004", "JPG", 10, size=(6000, 4000), original="own"),
        RelinkPhoto(1005, "REL_0005", "JPG", 10, levels={320: "valid", 855: "missing"}),
        RelinkPhoto(1006, "REL_0002", "JPG", 10, master=1002, copy_name="Copy 1", settings=base_settings(Exposure2012=1.0),
                    levels={320: "valid"}),
        RelinkPhoto(2001, "PRX_0001", folder=20, smart=("valid", 256, 171, False), levels={320: "valid"}, **raw),
        RelinkPhoto(2002, "PRX_0002", folder=20, smart="corrupt", **raw),
        RelinkPhoto(2003, "PRX_0003", folder=20, smart="absent", **raw),
        RelinkPhoto(2004, "PRX_0004", folder=20, smart=("valid", 200, 150, True), **raw),
    ]


def relink_history():
    """1002: three framed steps and one text step (all readable)."""
    framed_step = lambda exposure: framed(settings_text(base_settings(Exposure2012=exposure)).encode("utf-8"))  # noqa: E731
    return [(1, 1002, "Import", framed_step(0.35), 1.0), (2, 1002, "Exposure", framed_step(0.5), 2.0),
            (3, 1002, "Exposure", framed_step(0.75), 3.0), (4, 1002, "Text step", settings_text(base_settings(Exposure2012=0.75)), 4.0)]


def level_size(size, long_dimension):
    """A pyramid level's (width, height): the long side is the level, the aspect is the photo's."""
    width, height = size
    long_side, short_side = max(width, height), min(width, height)
    scaled = (long_dimension * short_side * 2 + long_side) // (2 * long_side)     # round half up
    return (long_dimension, scaled) if width >= height else (scaled, long_dimension)


def preview_digest(photo):
    return hashlib.md5(f"TruongRoom synthetic preview digest {photo.id}".encode("utf-8")).hexdigest()


def flat(seed_r, seed_g, seed_b):
    """A color_fn with a gentle per-block gradient, distinct per seed."""
    return lambda x, y: ((seed_r + 9 * x) % 256, (seed_g + 13 * y) % 256, seed_b % 256)


def write_file(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as handle:
        handle.write(data)


def make_relink(out):
    folder = fresh(os.path.join(out, "relink-1504001"))
    path = os.path.join(folder, "Relink.lrcat")
    photos = relink_photos()
    by_id = {p.id: p for p in photos}
    master_of = lambda p: by_id[p.master] if p.master is not None else p  # noqa: E731
    history = relink_history()

    # ---- The catalog ----
    connection = sqlite3.connect(path)
    create_schema(connection, 1504001)
    for index, (name, value) in enumerate((("Adobe_DBVersion", "1504001"), ("Adobe_CrsVersion", "18.0.0"),
                                           ("Adobe_storeProviderID", "SYNTHETIC-STORE-RELINK-0001"))):
        insert(connection, "Adobe_variablesTable", id_local=index + 1, name=name, value=value)
    for identifier, name, absolute in RELINK_ROOTS:
        insert(connection, "AgLibraryRootFolder", id_local=identifier, id_global=f"ROOT-{identifier}", absolutePath=absolute, name=name,
               relativePathFromCatalog=None)
    for identifier, root, path_from_root in RELINK_FOLDERS:
        insert(connection, "AgLibraryFolder", id_local=identifier, id_global=f"FOLDER-{identifier}", pathFromRoot=path_from_root, rootFolder=root)
    for photo in photos:
        if photo.master is None:
            insert(connection, "AgLibraryFile", id_local=photo.id + 1000, id_global=photo.file_global, baseName=photo.name,
                   extension=photo.extension, folder=photo.folder, originalFilename=photo.file_name, sidecarExtensions="")
        master = master_of(photo)
        insert(connection, "Adobe_images", id_local=photo.id, id_global=photo.global_id, rootFile=master.id + 1000,
               captureTime=RELINK_CAPTURE_TIME, orientation="AB", fileFormat=master.file_format, masterImage=photo.master,
               copyName=photo.copy_name, fileWidth=master.size[0], fileHeight=master.size[1], touchTime=0.0,
               rating=float(photo.rating) if photo.rating else None, pick=float(photo.pick), colorLabels=photo.label)
        if photo.settings is not None:
            insert(connection, "Adobe_imageDevelopSettings", id_local=photo.id + 2000, image=photo.id, text=settings_text(photo.settings),
                   processVersion="15.4", hasMasks=0, hasAIMasks=0, aiEditStatus=0)
        insert(connection, "Adobe_AdditionalMetadata", id_local=photo.id + 3000, image=photo.id, xmp=framed(xmp_packet("Synthetic City")))
        if photo.smart is not None:
            insert(connection, "AgDNGProxyInfo", id_local=photo.id, fileUUID=photo.file_global, status="valid", statusDateTime=800000000.0)
    for identifier, image, name, text, date in history:
        insert(connection, "Adobe_libraryImageDevelopHistoryStep", id_local=identifier, id_global=f"H-{identifier}", image=image, text=text,
               name=name, dateCreated=date)
    connection.commit()
    connection.close()

    # ---- Lightroom previews ----
    lrdata = os.path.join(folder, "Relink Previews.lrdata")
    os.makedirs(lrdata)
    previews = sqlite3.connect(os.path.join(lrdata, "previews.db"))
    for statement in PREVIEW_SCHEMA:
        previews.execute(statement)
    insert(previews, "StoreInfo", version=13)
    for photo in photos:
        if not photo.levels:
            continue
        master = master_of(photo)
        uuid, digest = master.file_global, preview_digest(photo)
        insert(previews, "Pyramid", uuid=uuid, digest=digest, colorProfile="AdobeRGB", fileTimeStamp=800000000.0 + photo.id,
               quality="standard", croppedWidth=float(master.size[0]), croppedHeight=float(master.size[1]),
               pyramidFileTimeStamp=800000000.0 + photo.id, fingerprint=None, fromProxy=0)
        insert(previews, "ImageCacheEntry", imageId=float(photo.id), uuid=uuid, digest=digest, orientation="AB")
        for long_dimension, state in sorted(photo.levels.items()):
            width, height = level_size(master.size, long_dimension)
            data = lightroom_media.jpeg(width, height, flat(photo.id * 7 + long_dimension, photo.id * 3, long_dimension // 5))
            insert(previews, "PyramidLevel", uuid=uuid, digest=digest, level=PYRAMID_LEVELS[long_dimension],
                   longDimension=float(long_dimension), lastAccess=800000000.0 + photo.id, width=float(width), height=float(height),
                   fileSize=len(data))
            level_path = os.path.join(lrdata, uuid[0], uuid[0:4], f"{uuid}-{digest}_{long_dimension}")
            if state == "valid":
                write_file(level_path, data)
            elif state == "truncated":
                write_file(level_path, data[:len(data) // 2])
            else:
                assert state == "missing"
    previews.commit()
    previews.close()

    # ---- Smart Previews (layout unverified, see above) ----
    smart = os.path.join(folder, "Relink Smart Previews.lrdata")
    os.makedirs(smart)
    for photo in photos:
        if photo.smart is None or photo.smart == "absent":
            continue
        uuid = photo.file_global
        color = flat(photo.id % 256, 64, 200)
        if photo.smart == "corrupt":
            data = lightroom_media.dng(256, 171, color)[:200]
        else:
            _, width, height, tiled = photo.smart
            data = lightroom_media.dng(width, height, color, camera_model="Synthetic SP", tiled=tiled)
        write_file(os.path.join(smart, uuid[0], uuid[0:4], f"{uuid}.dng"), data)

    # ---- Originals for the relink step ----
    root_names = {identifier: name for identifier, name, _ in RELINK_ROOTS}
    folder_root = {identifier: root for identifier, root, _ in RELINK_FOLDERS}
    folder_path = {identifier: path_from_root for identifier, _, path_from_root in RELINK_FOLDERS}
    for photo in photos:
        if photo.master is not None or photo.original is None:
            continue
        data = original_jpeg(*ORIGINAL_SIZE, flat(photo.id % 256, 180, 40))
        target = os.path.join(folder, "relink-originals", root_names[folder_root[photo.folder]], folder_path[photo.folder] + photo.file_name)
        write_file(target, data)
        if photo.original == "duplicate":
            write_file(os.path.join(folder, "existing", "EXIST_" + photo.name.split("_")[1] + ".jpg"), data)

    # ---- Expected outcomes (from the model above, never read back) ----
    expected = {}
    counts = {"photos": len(photos), "masters": 0, "copies": 0, "offline": 0, "previewsKept": 0, "smartPreviewsKept": 0,
              "smartPreviewsNotUsable": 0, "smartPreviewsMissing": 0, "relinkMatches": 0, "relinkMerge": 0, "relinkMismatch": 0,
              "relinkNotFound": 0}
    for photo in photos:
        master = master_of(photo)
        root = folder_root[master.folder]
        if photo.levels:
            chosen = max(level for level in photo.levels if level <= PREVIEW_LIMIT)
            preview = "kept" if photo.levels[chosen] == "valid" else "unreadable"
            width, height = level_size(master.size, chosen)
            level = {"longDimension": chosen, "width": width, "height": height}
        else:
            preview, level = "none", None
        smart_state, smart_size = None, None
        if photo.smart == "absent":
            smart_state = "missing"
        elif photo.smart == "corrupt":
            smart_state = "notUsable"
        elif photo.smart is not None:
            _, width, height, _ = photo.smart
            assert max(width, height) <= SMART_PREVIEW_LIMIT
            smart_state, smart_size = "kept", [width, height]
        relink = None
        if photo.master is None and root == 1:
            if photo.original is None:
                relink = "notFound"
            elif photo.original == "duplicate":
                relink = "merged"
            elif tuple(photo.size) != ORIGINAL_SIZE:
                relink = "mismatch"
            else:
                relink = "relinked"
        steps = [h for h in history if h[1] == photo.id]
        expected[photo.global_id] = {
            "lr": photo.id, "name": master.file_name, "master": photo.master is None,
            "masterGlobal": master.global_id if photo.master is not None else None, "root": root,
            "relativePath": folder_path[master.folder] + master.file_name, "fileUUID": master.file_global,
            "preview": preview, "previewLevel": level, "smartPreview": smart_state, "smartPreviewSize": smart_size, "relink": relink,
            "historySteps": len(steps), "historyReadable": len(steps),     # framed and text steps are all readable here
        }
        counts["masters" if photo.master is None else "copies"] += 1
        counts["offline"] += 1 if photo.master is None else 0      # every root is imported offline
        counts["previewsKept"] += preview == "kept"
        counts["smartPreviewsKept"] += smart_state == "kept"
        counts["smartPreviewsNotUsable"] += smart_state == "notUsable"
        counts["smartPreviewsMissing"] += smart_state == "missing"
        counts["relinkMatches"] += relink == "relinked"
        counts["relinkMerge"] += relink == "merged"
        counts["relinkMismatch"] += relink == "mismatch"
        counts["relinkNotFound"] += relink == "notFound"
    write_expect(path, {"catalog": "Relink.lrcat", "dbVersion": "1504001", "originalsFolder": "relink-originals/RelinkRoot",
                        "existingFolder": "existing", "photos": expected, "counts": counts})
    return path


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", required=True, help="output folder (inside TestWork/); each fixture folder in it is replaced")
    parser.add_argument("--photos", type=int, default=0, help="also write many/Many.lrcat with this many photos")
    args = parser.parse_args()
    out = os.path.abspath(args.out)
    os.makedirs(out, exist_ok=True)
    made = [make_standard(out, 1504001, "Synthetic.lrcat"), make_standard(out, 1400000, "Synthetic14.lrcat")]
    make_wal(out)
    make_refusals(out)
    make_missing_column(out)
    make_wrong_types(out)
    make_oversized(out)
    if args.photos > 0:
        make_many(out, args.photos)
    relink = make_relink(out)
    print(json.dumps({"out": out, "standard": [os.path.relpath(p, out) for p in made], "relink": os.path.relpath(relink, out),
                      "sqlite": sqlite3.sqlite_version}))
    return 0


if __name__ == "__main__":
    sys.dont_write_bytecode = True
    sys.exit(main())
