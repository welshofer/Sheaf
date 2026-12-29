#!/usr/bin/env python3
"""Generate a dependency-free, deterministic Xcode project from the source tree."""
from pathlib import Path
import hashlib
import io
import json
import plistlib
import subprocess
import sys
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
PROJECT = ROOT / "Sheaf.xcodeproj"
SCHEMES = PROJECT.name + "/xcshareddata/xcschemes/"
OBJECTS = {}


def check_sources():
    """Check source membership and required bundled resources before a build."""
    project = json.loads(subprocess.check_output([
        "plutil", "-convert", "json", "-o", "-", str(PROJECT / "project.pbxproj")
    ]))["objects"]
    for target in (item for item in project.values() if item["isa"] == "PBXNativeTarget"):
        ui_test_folders = {"Sheaf UI Tests": "Tests/SheafUITests", "Sheaf Mac UI Tests": "Tests/SheafMacUITests"}
        if target["name"] in ui_test_folders:
            expected = {str(p.relative_to(ROOT)) for p in (ROOT / ui_test_folders[target["name"]]).glob("*.swift")}
            actual = {project[project[f]["fileRef"]]["path"] for phase in target["buildPhases"]
                      if project[phase]["isa"] == "PBXSourcesBuildPhase" for f in project[phase]["files"]}
            if actual != expected: raise SystemExit("Stale UI test membership; regenerate the project")
            print(f"PASS: {target['name']} includes all {len(expected)} Swift sources")
            continue
        folder = "ShareExtension" if target["name"] == "SheafShare" else "App"
        expected = {str(file.relative_to(ROOT)) for root in (folder, "Shared")
                    for file in (ROOT / root).rglob("*.swift")}
        actual = [project[project[file]["fileRef"]]["path"]
                  for phase in target["buildPhases"] if project[phase]["isa"] == "PBXSourcesBuildPhase"
                  for file in project[phase]["files"]]
        if set(actual) != expected or len(actual) != len(expected):
            raise SystemExit(f"{target['name']}: stale source membership; run python3 Scripts/generate_project.py. "
                             f"Missing: {sorted(expected - set(actual))}; extra: {sorted(set(actual) - expected)}")
        print(f"PASS: {target['name']} includes all {len(expected)} Swift sources")
        privacy_path = folder + "/PrivacyInfo.xcprivacy"
        bundled_manifests = [project[project[file]["fileRef"]]["path"]
                             for phase in target["buildPhases"] if project[phase]["isa"] == "PBXResourcesBuildPhase"
                             for file in project[phase]["files"]
                             if project[project[file]["fileRef"]]["path"].endswith(".xcprivacy")]
        if bundled_manifests != [privacy_path]:
            raise SystemExit(f"{target['name']}: bundle exactly {privacy_path}; regenerate the project.")
        manifest = plistlib.loads((ROOT / privacy_path).read_bytes())
        if not manifest.get("NSPrivacyAccessedAPITypes"):
            raise SystemExit(f"{privacy_path}: missing required-reason API declarations")
        print(f"PASS: {target['name']} bundles {privacy_path}")
        if target["name"] != "SheafShare":
            frameworks = {project[project[file]["fileRef"]]["path"]
                          for phase in target["buildPhases"] if project[phase]["isa"] == "PBXFrameworksBuildPhase"
                          for file in project[phase]["files"] if "fileRef" in project[file]}
            if "System/Library/Frameworks/AVKit.framework" not in frameworks:
                raise SystemExit(f"{target['name']}: AVKit must be linked explicitly for VideoPlayer; regenerate the project.")
            print(f"PASS: {target['name']} explicitly links AVKit for native video playback")


def uid(name):
    return hashlib.sha1(name.encode()).hexdigest()[:24].upper()


def obj(key, isa, **fields):
    identifier = uid(key)
    OBJECTS[identifier] = {"isa": isa, **fields}
    return identifier


def encode(value, indent=0):
    if isinstance(value, dict):
        return "{\n" + "".join("\t" * (indent + 1) + json.dumps(str(k)) + " = " + encode(v, indent + 1) + ";\n" for k, v in value.items()) + "\t" * indent + "}"
    if isinstance(value, list):
        return "(\n" + "".join("\t" * (indent + 1) + encode(v, indent + 1) + ",\n" for v in value) + "\t" * indent + ")"
    return json.dumps(str(value))


def plist_bytes(content):
    return plistlib.dumps(content, sort_keys=False)


def file_ref(path):
    types = {".swift": "sourcecode.swift", ".xcconfig": "text.xcconfig", ".plist": "text.plist.xml", ".xcprivacy": "text.xml", ".entitlements": "text.plist.entitlements", ".xcassets": "folder.assetcatalog"}
    return obj("file:" + path, "PBXFileReference", lastKnownFileType=types.get(Path(path).suffix, "text"), path=path, sourceTree="<group>")


def config_list(key, settings, base=None):
    configs = []
    for mode in ("Debug", "Release"):
        values = dict(settings)
        values.update({"SWIFT_OPTIMIZATION_LEVEL": "-Onone" if mode == "Debug" else "-O",
                       "DEBUG_INFORMATION_FORMAT": "dwarf" if mode == "Debug" else "dwarf-with-dsym"})
        if key == "projectconfig":
            # Match Swift package architecture selection for a concrete Debug destination.
            # Release and generic destinations still build all supported architectures.
            values["ONLY_ACTIVE_ARCH"] = "YES" if mode == "Debug" else "NO"
            if mode == "Release": values["SWIFT_COMPILATION_MODE"] = "wholemodule"
        if mode == "Debug":
            values["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] = values.get("SWIFT_ACTIVE_COMPILATION_CONDITIONS", "$(inherited)") + " DEBUG"
            values["ENABLE_TESTABILITY"] = "YES"
        extra = {"baseConfigurationReference": base} if base else {}
        configs.append(obj(key + mode, "XCBuildConfiguration", buildSettings=values, name=mode, **extra))
    return obj(key + "list", "XCConfigurationList", buildConfigurations=configs, defaultConfigurationIsVisible=0, defaultConfigurationName="Release")


def scheme(name, target, product, test_target=None, test_product=None, test_name=None):
    root = ET.Element("Scheme", LastUpgradeVersion="2600", version="1.3")
    build = ET.SubElement(root, "BuildAction", parallelizeBuildables="YES", buildImplicitDependencies="YES")
    entries = ET.SubElement(build, "BuildActionEntries")
    entry = ET.SubElement(entries, "BuildActionEntry", buildForTesting="YES", buildForRunning="YES", buildForProfiling="YES", buildForArchiving="YES", buildForAnalyzing="YES")
    attrs = dict(BuildableIdentifier="primary", BlueprintIdentifier=target, BuildableName=product, BlueprintName=name, ReferencedContainer="container:Sheaf.xcodeproj")
    ET.SubElement(entry, "BuildableReference", **attrs)
    test = ET.SubElement(root, "TestAction", buildConfiguration="Debug", selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB", selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB", shouldUseLaunchSchemeArgsEnv="YES")
    if test_target:
        testables = ET.SubElement(test, "Testables")
        testable = ET.SubElement(testables, "TestableReference", skipped="NO")
        ET.SubElement(testable, "BuildableReference", BuildableIdentifier="primary", BlueprintIdentifier=test_target,
                      BuildableName=test_product, BlueprintName=test_name, ReferencedContainer="container:Sheaf.xcodeproj")
    launch = ET.SubElement(root, "LaunchAction", buildConfiguration="Debug", selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB", selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB", launchStyle="0", useCustomWorkingDirectory="NO", ignoresPersistentStateOnLaunch="NO", debugDocumentVersioning="YES", debugServiceExtension="internal", allowLocationSimulation="YES")
    runnable = ET.SubElement(launch, "BuildableProductRunnable", runnableDebuggingMode="0")
    ET.SubElement(runnable, "BuildableReference", **attrs)
    profile = ET.SubElement(root, "ProfileAction", buildConfiguration="Release", shouldUseLaunchSchemeArgsEnv="YES", savedToolIdentifier="", useCustomWorkingDirectory="NO", debugDocumentVersioning="YES")
    ET.SubElement(ET.SubElement(profile, "BuildableProductRunnable", runnableDebuggingMode="0"), "BuildableReference", **attrs)
    ET.SubElement(root, "AnalyzeAction", buildConfiguration="Debug")
    ET.SubElement(root, "ArchiveAction", buildConfiguration="Release", revealArchiveInOrganizer="YES")
    ET.indent(root)
    output = io.BytesIO()
    ET.ElementTree(root).write(output, encoding="UTF-8", xml_declaration=True)
    return output.getvalue()


def render():
    """Return every generated file as {path relative to ROOT: bytes}. Writes nothing."""
    OBJECTS.clear()
    outputs = {}
    base_info = {
        "CFBundleDevelopmentRegion": "en", "CFBundleDisplayName": "Sheaf",
        "CFBundleExecutable": "$(EXECUTABLE_NAME)", "CFBundleIdentifier": "$(PRODUCT_BUNDLE_IDENTIFIER)",
        "CFBundleInfoDictionaryVersion": "6.0", "CFBundleName": "Sheaf",
        "CFBundlePackageType": "$(PRODUCT_BUNDLE_PACKAGE_TYPE)",
        "CFBundleShortVersionString": "$(MARKETING_VERSION)", "CFBundleVersion": "$(CURRENT_PROJECT_VERSION)",
        # CryptoKit is used for SHA-256 integrity checks.
        "ITSAppUsesNonExemptEncryption": False
    }
    ios_info = {**base_info, "LSRequiresIPhoneOS": True,
                "SheafAppGroupIdentifier": "$(SHEAF_APP_GROUP)",
                "NSCameraUsageDescription": "Scan paper documents into PDFs in your Sheaf folder.",
                "UIApplicationSceneManifest": {"UIApplicationSupportsMultipleScenes": False},
                "UILaunchScreen": {},
                "UISupportedInterfaceOrientations": ["UIInterfaceOrientationPortrait", "UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight"],
                "UISupportedInterfaceOrientations~ipad": ["UIInterfaceOrientationPortrait", "UIInterfaceOrientationPortraitUpsideDown", "UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight"]}
    outputs["Config/iOS-Info.plist"] = plist_bytes(ios_info)
    outputs["Config/macOS-Info.plist"] = plist_bytes({**base_info, "LSApplicationCategoryType": "public.app-category.productivity", "NSPrincipalClass": "NSApplication", "NSHighResolutionCapable": True})
    outputs["Config/Share-Info.plist"] = plist_bytes({**base_info, "SheafAppGroupIdentifier": "$(SHEAF_APP_GROUP)", "CFBundleDisplayName": "Add to Sheaf", "NSExtension": {
        "NSExtensionPointIdentifier": "com.apple.share-services", "NSExtensionPrincipalClass": "$(PRODUCT_MODULE_NAME).ShareViewController",
        # Offer only the file types accepted by the intake pipeline.
        "NSExtensionAttributes": {"NSExtensionActivationRule":
            'SUBQUERY(extensionItems, $extensionItem, SUBQUERY($extensionItem.attachments, $attachment, '
            'ANY $attachment.registeredTypeIdentifiers UTI-CONFORMS-TO "com.adobe.pdf" OR '
            'ANY $attachment.registeredTypeIdentifiers UTI-CONFORMS-TO "public.image"'
            ').@count BETWEEN {1, 10}).@count >= 1'}
    }})
    outputs["Config/iOS.entitlements"] = plist_bytes({"com.apple.security.application-groups": ["$(SHEAF_APP_GROUP)"]})
    outputs["Config/Share.entitlements"] = plist_bytes({"com.apple.security.application-groups": ["$(SHEAF_APP_GROUP)"]})
    outputs["Config/macOS.entitlements"] = plist_bytes({"com.apple.security.app-sandbox": True, "com.apple.security.files.user-selected.read-write": True, "com.apple.security.files.bookmarks.app-scope": True,
        # Printing the open PDF. A sandboxed app cannot show the print panel without it.
        "com.apple.security.print": True})
    # Asset catalogs are single resources; their images and manifests belong inside them.
    # Include only shared configuration. Local signing overrides must never change the project.
    files = sorted({str(p.relative_to(ROOT)) for folder in ["App", "Shared", "ShareExtension", "Tests/SheafUITests", "Tests/SheafMacUITests"]
                    for p in (ROOT / folder).rglob("*")
                    if (p.suffix in {".swift", ".xcprivacy"} and p.is_file() or p.suffix == ".xcassets")
                    and not any(part.startswith(".") for part in p.relative_to(ROOT).parts)
                    and not any(parent.suffix == ".xcassets" for parent in p.parents)} | set(outputs) | {"Config/Shared.xcconfig"})
    refs = {path: file_ref(path) for path in files}
    source_group = obj("sources", "PBXGroup", name="Source and configuration", children=list(refs.values()), sourceTree="<group>")
    # The SwiftUI VideoPlayer overlay alone can leave AVPlayerView unavailable
    # at runtime when building with a newer SDK for an older supported macOS.
    avkit = obj("AVKit", "PBXFileReference", lastKnownFileType="wrapper.framework",
                path="System/Library/Frameworks/AVKit.framework", sourceTree="SDKROOT")
    system_frameworks = obj("systemFrameworks", "PBXGroup", name="Frameworks", children=[avkit], sourceTree="<group>")
    package = obj("package", "XCLocalSwiftPackageReference", relativePath=".")
    product_refs, target_ids = [], []
    targets = [
        ("Sheaf iOS", "Sheaf.app", "application", "iphoneos", "iphoneos iphonesimulator", "iOS", "$(SHEAF_BUNDLE_ID)"),
        ("Sheaf macOS", "Sheaf.app", "application", "macosx", "macosx", "macOS", "$(SHEAF_BUNDLE_ID)"),
        ("SheafShare", "SheafShare.appex", "app-extension", "iphoneos", "iphoneos iphonesimulator", "Share", "$(SHEAF_BUNDLE_ID).Share")
    ]
    for name, product, product_type, sdk, platforms, config, bundle in targets:
        key = "target:" + name
        product_ref = obj(key + "product", "PBXFileReference", explicitFileType="wrapper.app-extension" if config == "Share" else "wrapper.application", includeInIndex=0, path=product, sourceTree="BUILT_PRODUCTS_DIR")
        product_refs.append(product_ref)
        swift_files = [p for p in files if p.endswith(".swift") and (p.startswith("Shared/") or p.startswith("ShareExtension/" if config == "Share" else "App/"))]
        build_files = [obj(key + p, "PBXBuildFile", fileRef=refs[p]) for p in swift_files]
        sources = obj(key + "sources", "PBXSourcesBuildPhase", buildActionMask=2147483647, files=build_files, runOnlyForDeploymentPostprocessing=0)
        dependency = obj(key + "package", "XCSwiftPackageProductDependency", package=package, productName="SheafCore")
        framework_file = obj(key + "frameworkfile", "PBXBuildFile", productRef=dependency)
        framework_files = [framework_file]
        if config != "Share": framework_files.append(obj(key + "AVKit", "PBXBuildFile", fileRef=avkit))
        frameworks = obj(key + "frameworks", "PBXFrameworksBuildPhase", buildActionMask=2147483647, files=framework_files, runOnlyForDeploymentPostprocessing=0)
        asset_files = [p for p in files if p.endswith(".xcassets") and
                       p.startswith("ShareExtension/" if config == "Share" else "App/")]
        privacy_file = ("ShareExtension/" if config == "Share" else "App/") + "PrivacyInfo.xcprivacy"
        resource_files = [obj(key + p, "PBXBuildFile", fileRef=refs[p]) for p in asset_files + [privacy_file]]
        resources = obj(key + "resources", "PBXResourcesBuildPhase", buildActionMask=2147483647, files=resource_files, runOnlyForDeploymentPostprocessing=0)
        phases, dependencies = [sources, frameworks, resources], []
        if name == "Sheaf iOS":
            proxy = obj("shareproxy", "PBXContainerItemProxy", containerPortal=uid("project"), proxyType=1, remoteGlobalIDString=uid("target:SheafShare"), remoteInfo="SheafShare")
            dependencies = [obj("sharedependency", "PBXTargetDependency", target=uid("target:SheafShare"), targetProxy=proxy)]
            embedded = obj("shareembedfile", "PBXBuildFile", fileRef=uid("target:SheafShareproduct"), settings={"ATTRIBUTES": ["RemoveHeadersOnCopy"]})
            phases.append(obj("shareembed", "PBXCopyFilesBuildPhase", buildActionMask=2147483647, dstPath="", dstSubfolderSpec=13, files=[embedded], name="Embed App Extensions", runOnlyForDeploymentPostprocessing=0))
        settings = {"PRODUCT_NAME": "SheafShare" if config == "Share" else "Sheaf", "PRODUCT_MODULE_NAME": "SheafShare" if config == "Share" else "Sheaf",
                    "PRODUCT_BUNDLE_IDENTIFIER": bundle, "SDKROOT": sdk, "SUPPORTED_PLATFORMS": platforms,
                    "INFOPLIST_FILE": "Config/" + config + "-Info.plist", "CODE_SIGN_ENTITLEMENTS": "Config/" + config + ".entitlements",
                    "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/Frameworks", "@executable_path/../Frameworks"],
                    "ENABLE_HARDENED_RUNTIME": "YES",
                    "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "$(inherited) $(GATHER_DUO_SWIFT_CONDITIONS)"}
        if sdk == "iphoneos": settings.update({"TARGETED_DEVICE_FAMILY": "1,2", "SUPPORTS_MACCATALYST": "NO"})
        if config == "Share": settings.update({"APPLICATION_EXTENSION_API_ONLY": "YES", "SKIP_INSTALL": "YES"})
        else: settings["ASSETCATALOG_COMPILER_APPICON_NAME"] = "AppIcon"
        config_ref = config_list(key, settings, refs["Config/Shared.xcconfig"])
        target = obj(key, "PBXNativeTarget", buildConfigurationList=config_ref, buildPhases=phases, buildRules=[], dependencies=dependencies, name=name, packageProductDependencies=[dependency], productName=product, productReference=product_ref, productType="com.apple.product-type." + product_type)
        target_ids.append(target)
        # The Sheaf UI tests join the Sheaf iOS test action only; its build action is unchanged.
        if name == "Sheaf iOS": outputs[SCHEMES + name + ".xcscheme"] = scheme(name, target, product, uid("target:Sheaf UI Tests"), "SheafUITests.xctest", "Sheaf UI Tests")
        # The Mac interface tests join the Sheaf macOS test action only.
        elif name == "Sheaf macOS": outputs[SCHEMES + name + ".xcscheme"] = scheme(name, target, product, uid("target:Sheaf Mac UI Tests"), "SheafMacUITests.xctest", "Sheaf Mac UI Tests")
        elif config != "Share": outputs[SCHEMES + name + ".xcscheme"] = scheme(name, target, product)
    # The shipping Sheaf interface, driven through its synthetic smoke fixture.
    sheaf_test_key = "target:Sheaf UI Tests"
    sheaf_test_product = obj(sheaf_test_key + "product", "PBXFileReference", explicitFileType="wrapper.cfbundle", includeInIndex=0,
                             path="SheafUITests.xctest", sourceTree="BUILT_PRODUCTS_DIR")
    product_refs.append(sheaf_test_product)
    sheaf_test_sources = obj(sheaf_test_key + "sources", "PBXSourcesBuildPhase", buildActionMask=2147483647,
                             files=[obj(sheaf_test_key + p, "PBXBuildFile", fileRef=refs[p]) for p in files if p.startswith("Tests/SheafUITests/") and p.endswith(".swift")],
                             runOnlyForDeploymentPostprocessing=0)
    sheaf_test_config = config_list(sheaf_test_key, {"PRODUCT_NAME": "SheafUITests", "PRODUCT_MODULE_NAME": "SheafUITests",
        "PRODUCT_BUNDLE_IDENTIFIER": "$(SHEAF_BUNDLE_ID).SheafUITests", "SDKROOT": "iphoneos",
        "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator", "TARGETED_DEVICE_FAMILY": "1,2",
        "GENERATE_INFOPLIST_FILE": "YES", "TEST_TARGET_NAME": "Sheaf iOS",
        "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/Frameworks", "@loader_path/Frameworks"]}, refs["Config/Shared.xcconfig"])
    sheaf_test_dependency = obj(sheaf_test_key + "dependency", "PBXTargetDependency", target=uid("target:Sheaf iOS"))
    target_ids.append(obj(sheaf_test_key, "PBXNativeTarget", buildConfigurationList=sheaf_test_config, buildPhases=[sheaf_test_sources],
                          buildRules=[], dependencies=[sheaf_test_dependency], name="Sheaf UI Tests", productName="SheafUITests",
                          productReference=sheaf_test_product, productType="com.apple.product-type.bundle.ui-testing"))
    # The same interface on the Mac, in a Debug build opened with the synthetic fixture.
    mac_test_key = "target:Sheaf Mac UI Tests"
    mac_test_product = obj(mac_test_key + "product", "PBXFileReference", explicitFileType="wrapper.cfbundle", includeInIndex=0,
                           path="SheafMacUITests.xctest", sourceTree="BUILT_PRODUCTS_DIR")
    product_refs.append(mac_test_product)
    mac_test_sources = obj(mac_test_key + "sources", "PBXSourcesBuildPhase", buildActionMask=2147483647,
                           files=[obj(mac_test_key + p, "PBXBuildFile", fileRef=refs[p]) for p in files if p.startswith("Tests/SheafMacUITests/") and p.endswith(".swift")],
                           runOnlyForDeploymentPostprocessing=0)
    mac_test_config = config_list(mac_test_key, {"PRODUCT_NAME": "SheafMacUITests", "PRODUCT_MODULE_NAME": "SheafMacUITests",
        "PRODUCT_BUNDLE_IDENTIFIER": "$(SHEAF_BUNDLE_ID).SheafMacUITests", "SDKROOT": "macosx",
        "SUPPORTED_PLATFORMS": "macosx", "GENERATE_INFOPLIST_FILE": "YES", "TEST_TARGET_NAME": "Sheaf macOS",
        "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/../Frameworks", "@loader_path/../Frameworks"]}, refs["Config/Shared.xcconfig"])
    mac_test_dependency = obj(mac_test_key + "dependency", "PBXTargetDependency", target=uid("target:Sheaf macOS"))
    target_ids.append(obj(mac_test_key, "PBXNativeTarget", buildConfigurationList=mac_test_config, buildPhases=[mac_test_sources],
                          buildRules=[], dependencies=[mac_test_dependency], name="Sheaf Mac UI Tests", productName="SheafMacUITests",
                          productReference=mac_test_product, productType="com.apple.product-type.bundle.ui-testing"))
    products = obj("products", "PBXGroup", name="Products", children=product_refs, sourceTree="<group>")
    group = obj("main", "PBXGroup", children=[source_group, system_frameworks, products], sourceTree="<group>")
    project_config = config_list("projectconfig", {'CLANG_ENABLE_MODULES': 'YES', 'CLANG_ENABLE_OBJC_ARC': 'YES', 'CLANG_WARN_BLOCK_CAPTURE_AUTORELEASING': 'YES', 'CLANG_WARN_BOOL_CONVERSION': 'YES', 'CLANG_WARN_COMMA': 'YES', 'CLANG_WARN_CONSTANT_CONVERSION': 'YES', 'CLANG_WARN_DEPRECATED_OBJC_IMPLEMENTATIONS': 'YES', 'CLANG_WARN_EMPTY_BODY': 'YES', 'CLANG_WARN_ENUM_CONVERSION': 'YES', 'CLANG_WARN_INFINITE_RECURSION': 'YES', 'CLANG_WARN_INT_CONVERSION': 'YES', 'CLANG_WARN_NON_LITERAL_NULL_CONVERSION': 'YES', 'CLANG_WARN_OBJC_IMPLICIT_RETAIN_SELF': 'YES', 'CLANG_WARN_OBJC_LITERAL_CONVERSION': 'YES', 'CLANG_WARN_QUOTED_INCLUDE_IN_FRAMEWORK_HEADER': 'YES', 'CLANG_WARN_RANGE_LOOP_ANALYSIS': 'YES', 'CLANG_WARN_STRICT_PROTOTYPES': 'YES', 'CLANG_WARN_SUSPICIOUS_MOVE': 'YES', 'CLANG_WARN_UNREACHABLE_CODE': 'YES', 'CLANG_WARN__DUPLICATE_METHOD_MATCH': 'YES', 'DEAD_CODE_STRIPPING': 'YES', 'ENABLE_STRICT_OBJC_MSGSEND': 'YES', 'GCC_NO_COMMON_BLOCKS': 'YES', 'GCC_WARN_64_TO_32_BIT_CONVERSION': 'YES', 'GCC_WARN_ABOUT_RETURN_TYPE': 'YES', 'GCC_WARN_UNDECLARED_SELECTOR': 'YES', 'GCC_WARN_UNINITIALIZED_AUTOS': 'YES', 'GCC_WARN_UNUSED_FUNCTION': 'YES', 'GCC_WARN_UNUSED_VARIABLE': 'YES', 'STRING_CATALOG_GENERATE_SYMBOLS': 'YES'})
    project = obj("project", "PBXProject", attributes={"BuildIndependentTargetsInParallel": "YES", "LastSwiftUpdateCheck": "2600", "LastUpgradeCheck": "2600"}, buildConfigurationList=project_config, compatibilityVersion="Xcode 16.0", developmentRegion="en", hasScannedForEncodings=0, knownRegions=["en", "Base"], mainGroup=group, productRefGroup=products, packageReferences=[package], projectDirPath="", projectRoot="", targets=target_ids)
    content = {"archiveVersion": 1, "classes": {}, "objectVersion": 77, "objects": OBJECTS, "rootObject": project}
    outputs[PROJECT.name + "/project.pbxproj"] = ("// !$*UTF8*$!\n" + encode(content) + "\n").encode("utf-8")
    return outputs, f"Generated {PROJECT.name}: {len(target_ids)} targets, {len(files)} source/configuration references"


def main():
    outputs, summary = render()
    for relative_path, data in outputs.items():
        path = ROOT / relative_path
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
    print(summary)


def check_generated():
    """Compare every file the generator writes with the file on disk."""
    outputs, _ = render()
    differing = []
    for relative_path, data in outputs.items():
        path = ROOT / relative_path
        if path.is_file() and path.read_bytes() == data:
            print(f"PASS: {relative_path} matches the generator")
        else:
            print(f"FAIL: {relative_path} differs from the generator")
            differing.append(relative_path)
    if differing:
        raise SystemExit("Generated files differ from Scripts/generate_project.py; change their definitions there "
                         f"and run python3 Scripts/generate_project.py: {', '.join(differing)}")


if __name__ == "__main__":
    if "--check" in sys.argv:
        check_sources()
        check_generated()
    else: main()
