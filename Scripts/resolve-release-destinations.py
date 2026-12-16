#!/usr/bin/env python3
"""Preflight the exact release simulators. Only the final pass writes UDIDs to stdout."""

import json
import os
from pathlib import Path
import re
import subprocess
import sys
import uuid


ROOT = Path(__file__).resolve().parent.parent
MODELS = ("iPhone 17 Pro", "iPad Air 11-inch (M3)")
IOS = "com.apple.CoreSimulator.SimRuntime.iOS-"
SCHEME = "ServerDashMobile"


def run(command, *, include_diagnostics=False):
    try:
        result = subprocess.run(command, stdout=subprocess.PIPE, timeout=180, check=True,
                                stderr=subprocess.STDOUT if include_diagnostics else subprocess.PIPE,
                                env={**os.environ, "LC_ALL": "C", "LANG": "C"})
    except subprocess.CalledProcessError as error:
        raise ValueError(f"{' '.join(command[:2])} exited with status {error.returncode}") from error
    except subprocess.TimeoutExpired as error:
        raise ValueError(f"{' '.join(command[:2])} timed out") from error
    return result.stdout.decode("utf-8", errors="replace")


def version(value):
    if not isinstance(value, str) or not re.fullmatch(r"[0-9]{1,3}(?:\.[0-9]{1,3}){1,2}", value):
        return None
    return (tuple(map(int, value.split("."))) + (0,))[:3]


def udid(value):
    if isinstance(value, str):
        try:
            parsed = uuid.UUID(value)
        except ValueError:
            return None
        if parsed.int and str(parsed) == value.lower():
            return value.upper()
    return None


def deployment_target():
    spec = (ROOT / "project.yml").read_text(encoding="utf-8")
    pattern = r"""(?m)^[ \t]*IPHONEOS_DEPLOYMENT_TARGET:[ \t]*["']?([0-9.]+)["']?[ \t]*(?:#.*)?$"""
    targets = {version(v) for v in re.findall(pattern, spec)}
    if len(targets) != 1 or None in targets:
        raise ValueError("expected a single IPHONEOS_DEPLOYMENT_TARGET in project.yml")
    return targets.pop()


def simulator_candidates():
    minimum = deployment_target()
    inventory = run(["xcrun", "simctl", "list", "--json"])
    candidates = {}
    try:
        data = json.loads(inventory)
        # Simulator display names are editable. Resolve each actual hardware type instead.
        models = {kind["identifier"]: kind["name"] for kind in data["devicetypes"]
                  if kind["name"] in MODELS and kind["identifier"].startswith("com.apple.CoreSimulator.SimDeviceType.")}
        for runtime in data["runtimes"]:
            key = runtime["identifier"]
            os_version = version(runtime.get("version"))
            if (runtime.get("isAvailable") is not True or runtime.get("availabilityError") or not key.startswith(IOS)
                    or not os_version or os_version < minimum):
                continue
            supported = models.keys()
            if "supportedDeviceTypes" in runtime:
                supported = {kind["identifier"] if isinstance(kind, dict) else kind
                             for kind in runtime["supportedDeviceTypes"]}
            for device in data["devices"].get(key, []):
                kind = device.get("deviceTypeIdentifier")
                model = models.get(kind)
                identifier = udid(device.get("udid"))
                if (not model or kind not in supported or not identifier or device.get("isAvailable") is not True
                        or device.get("availabilityError")):
                    continue
                if identifier in candidates and candidates[identifier] != (model, os_version):
                    raise ValueError(f"conflicting simulator identifier for {candidates[identifier][0]} and {model}")
                candidates[identifier] = (model, os_version)
    except (AttributeError, KeyError, TypeError, json.JSONDecodeError) as error:
        raise ValueError("invalid xcrun simctl list --json inventory") from error
    return candidates


def xcode_destinations(package_cache):
    output = run([
        "xcodebuild", "-showdestinations",
        "-project", str(ROOT / "ServerDash.xcodeproj"), "-scheme", SCHEME, "-configuration", "Release",
        "-clonedSourcePackagesDirPath", package_cache, "-onlyUsePackageVersionsFromResolvedFile",
        "-disableAutomaticPackageResolution",
    ], include_diagnostics=True)
    # Ignore unavailable destinations, generic placeholders and similarly named physical devices.
    available = False
    destinations = set()
    for line in output.splitlines():
        line = line.strip()
        if not line:
            continue
        if not line.startswith("{") or not line.endswith("}"):
            available = line == f'Available destinations for the "{SCHEME}" scheme:'
            continue
        if not available or re.search(r",\s*error\s*:", line):
            continue
        fields = {}
        for entry in line[1:-1].split(","):
            key, _, value = entry.partition(":")
            if key.strip() == "name":
                break  # A user-defined name may contain more colons or commas.
            fields[key.strip()] = value.strip()
        identifier = udid(fields.get("id"))
        os_version = version(fields.get("OS"))
        if fields.get("platform") == "iOS Simulator" and identifier and os_version:
            destinations.add((identifier, os_version))
    return destinations


def select(candidates, source):
    # Each model can use a different eligible runtime. Prefer the newest, then the lowest UDID.
    selected = {}
    for identifier in sorted(candidates):
        model, os_version = candidates[identifier]
        if model not in selected or os_version > candidates[selected[model]][1]:
            selected[model] = identifier
    missing = [model for model in MODELS if model not in selected]
    if missing:
        raise ValueError(f"no compatible {source} destination for {', '.join(missing)}")
    return [selected[model] for model in MODELS]


def main():
    if len(sys.argv) != 2:
        sys.exit(f"Usage: {sys.argv[0]} --check-devices | PACKAGE_CACHE")
    try:
        candidates = simulator_candidates()
        select(candidates, "simctl")
        if sys.argv[1] == "--check-devices":
            return
        available = xcode_destinations(sys.argv[1])
        eligible = {key: pair for key, pair in candidates.items() if (key, pair[1]) in available}
        selected = select(eligible, f"Xcode {SCHEME} Release")
        for model, identifier in zip(MODELS, selected):
            runtime = ".".join(map(str, candidates[identifier][1]))
            print(f"Selected {model} on iOS {runtime} ({identifier})", file=sys.stderr)
        print(*selected)
    except (OSError, ValueError) as error:
        sys.exit(f"Simulator preflight failed: {error}. Check the active Xcode, iOS runtimes and simulator models.")


if __name__ == "__main__":
    main()
