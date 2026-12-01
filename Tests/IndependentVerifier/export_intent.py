#!/usr/bin/env python3
"""Reads an export job intent of either schema, independently of the app (standard library only).

Schema 1 (S06): {destinationName, destinationRootID, format: "jpeg"|"tiff16", jobID, outputCount,
recipeChoice, schema: 1, settings: {bitDepth, collision, colorProfile, compression, metadataPolicy,
naming, quality, resize, sharpening}, targetCount, targetManifestHash}.

Schema 2 (S21 brief 5.6): {configs: [{destination: {mode, name, rootID, subfolder}, index, naming,
preset, settings: <settings schema 2>}], jobID, outputCount, recipeChoice, schema: 2, targetCount,
targetManifestHash}.

`settings(intent, config_index)` returns the schema 2 settings object either way, so a verifier
states what an item was asked to be without trusting an app-reported status.
"""

import json
import sys

sys.dont_write_bytecode = True

FORMATS = ("jpeg", "tiff", "png", "heic", "avif", "jxl")
POLICIES = {"copyrightAndCapture": "copyrightCapture", "requiredOnly": "none", "allSupported": "all",
            "copyrightCapture": "copyrightCapture", "none": "none", "all": "all"}
EXTENSIONS = {"jpeg": "jpg", "tiff": "tif", "png": "png", "heic": "heic", "avif": "avif", "jxl": "jxl"}


class IntentError(ValueError):
    pass


def parse(intent):
    if isinstance(intent, (bytes, bytearray, memoryview)):
        intent = bytes(intent).decode("utf-8")
    if isinstance(intent, str):
        intent = json.loads(intent)
    if not isinstance(intent, dict):
        raise IntentError("intent is not a JSON object")
    return intent


def schema(intent):
    return parse(intent).get("schema")


def config_count(intent):
    parsed = parse(intent)
    return 1 if parsed.get("schema") == 1 else len(parsed.get("configs", []))


def settings(intent, config_index=0):
    """The schema 2 settings of one configuration of the job."""
    parsed = parse(intent)
    version = parsed.get("schema")
    if version == 1:
        old = parsed.get("settings", {})
        name = parsed.get("format")
        if name not in ("jpeg", "tiff16"):
            raise IntentError(f"schema 1 format {name!r}")
        fmt = "tiff" if name == "tiff16" else "jpeg"
        if old.get("colorProfile") != "srgb-iec61966-2.1" or old.get("compression") != "none":
            raise IntentError("schema 1 settings outside S06's values")
        return {
            "schema": 2, "format": fmt, "bitDepth": old.get("bitDepth"), "colorSpace": "srgb", "quality": old.get("quality"),
            "lossless": fmt == "tiff", "effort": None, "tiffCompression": "none" if fmt == "tiff" else None,
            "resize": {"mode": "none", "a": None, "b": None, "unit": "px", "dontEnlarge": True, "ppi": 240},
            "sharpening": {"medium": "none", "amount": "standard"},
            "metadata": {"policy": POLICIES.get(old.get("metadataPolicy"), "?"), "keywords": False, "ratingLabel": False,
                         "excludeLocation": True},
            "watermark": None,
        }
    if version == 2:
        configs = parsed.get("configs")
        if not isinstance(configs, list) or not (0 <= config_index < len(configs)):
            raise IntentError("no such configuration")
        value = configs[config_index].get("settings")
        if not isinstance(value, dict) or value.get("schema") != 2 or value.get("format") not in FORMATS:
            raise IntentError("configuration settings are not schema 2")
        return value
    raise IntentError(f"unknown intent schema {version!r}")


def legacy_format_name(value):
    """S06's oracle tolerance key: "jpeg" or "tiff16"; None for anything S06 did not write."""
    if value.get("colorSpace") != "srgb" or value.get("resize", {}).get("mode") != "none":
        return None
    if value.get("format") == "jpeg" and value.get("bitDepth") == 8:
        return "jpeg"
    if value.get("format") == "tiff" and value.get("bitDepth") == 16 and value.get("tiffCompression") == "none":
        return "tiff16"
    return None


def color_encoding(value):
    """The raster encoding a settings object asks for (S21 brief 2.3; C21-12)."""
    space = value.get("colorSpace")
    if space == "rec2020":
        return "rec2020-srgb" if value.get("format") == "jxl" else "rec2020-bt709"
    return space


if __name__ == "__main__":
    for line in sys.stdin:
        line = line.strip()
        if line:
            print(json.dumps(settings(line), sort_keys=True))
