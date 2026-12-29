from pathlib import Path
import json

ROOT = Path(__file__).resolve().parents[1]
PROJECT_DIR = ROOT / "ApolloLiveRadio.xcodeproj"


class IDs:
    def __init__(self):
        self.value = 0

    def next(self):
        self.value += 1
        return f"A{self.value:023X}"


ids = IDs()
objects = {}


def add(kind, **values):
    identifier = ids.next()
    objects[identifier] = {"isa": kind, **values}
    return identifier


def render(value, level=1):
    indentation = "\t" * level
    if isinstance(value, dict):
        lines = ["{"]
        for key, item in value.items():
            lines.append(f"{indentation}{key} = {render(item, level + 1)};")
        lines.append("\t" * (level - 1) + "}")
        return "\n".join(lines)
    if isinstance(value, list):
        lines = ["("]
        for item in value:
            lines.append(f"{indentation}{render(item, level + 1)},")
        lines.append("\t" * (level - 1) + ")")
        return "\n".join(lines)
    if isinstance(value, str):
        return json.dumps(value, ensure_ascii=False)
    return str(value)


file_types = {
    ".swift": "sourcecode.swift",
    ".xcstrings": "text.json.xcstrings",
    ".cpp": "sourcecode.cpp.cpp",
    ".h": "sourcecode.c.h",
    ".plist": "text.plist.xml",
    ".entitlements": "text.plist.entitlements",
    ".safetensors": "file",
    ".icon": "folder.iconcomposer.icon",
    ".xcprivacy": "text.xml",
    ".bin": "file",
}
file_references = {}


def file_reference(path):
    if path not in file_references:
        file_references[path] = add(
            "PBXFileReference",
            fileEncoding=4,
            lastKnownFileType=file_types.get(Path(path).suffix, "text"),
            path=path,
            sourceTree="SOURCE_ROOT",
        )
    return file_references[path]


def build_file(path):
    return add("PBXBuildFile", fileRef=file_reference(path))


def group(name, children):
    return add("PBXGroup", children=children, name=name, path=name, sourceTree="<group>")


def configuration_list(configurations):
    return add(
        "XCConfigurationList",
        buildConfigurations=configurations,
        defaultConfigurationIsVisible=0,
        defaultConfigurationName="Release",
    )


def configuration(name, settings):
    return add("XCBuildConfiguration", buildSettings=settings, name=name)


def target(
    name,
    product_type,
    product_name,
    sources,
    resources,
    dependencies,
    settings,
    package_product=None,
):
    product_reference = add(
        "PBXFileReference",
        explicitFileType={
            "com.apple.product-type.application": "wrapper.application",
            "com.apple.product-type.bundle.unit-test": "wrapper.cfbundle",
            "com.apple.product-type.bundle.ui-testing": "wrapper.cfbundle",
            "com.apple.product-type.tool": "compiled.mach-o.executable",
        }[product_type],
        includeInIndex=0,
        path=product_name,
        sourceTree="BUILT_PRODUCTS_DIR",
    )
    source_build_files = [build_file(path) for path in sources]
    resource_build_files = [build_file(path) for path in resources]
    phases = [
        add("PBXSourcesBuildPhase", files=source_build_files, runOnlyForDeploymentPostprocessing=0),
        add("PBXFrameworksBuildPhase", files=[], runOnlyForDeploymentPostprocessing=0),
        add("PBXResourcesBuildPhase", files=resource_build_files, runOnlyForDeploymentPostprocessing=0),
    ]
    dependency_ids = []
    for dependency in dependencies:
        proxy = add(
            "PBXContainerItemProxy",
            containerPortal=project_id,
            proxyType=1,
            remoteGlobalIDString=dependency,
            remoteInfo=name,
        )
        dependency_ids.append(add("PBXTargetDependency", target=dependency, targetProxy=proxy))
    if package_product:
        build_file_id = add("PBXBuildFile", productRef=package_product)
        objects[phases[1]]["files"] = [build_file_id]
    target_id = add(
        "PBXNativeTarget",
        buildConfigurationList="",
        buildPhases=phases,
        buildRules=[],
        dependencies=dependency_ids,
        name=name,
        productName=name,
        productReference=product_reference,
        productType=product_type,
    )
    debug = configuration("Debug", {**settings, "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG", "ENABLE_HARDENED_RUNTIME": "NO"})
    release = configuration("Release", {
        **settings,
        "ENABLE_TESTABILITY": "NO",
        "DEAD_CODE_STRIPPING": "YES",
        "CODE_SIGN_INJECT_BASE_ENTITLEMENTS": "NO",
    })
    objects[target_id]["buildConfigurationList"] = configuration_list([debug, release])
    return target_id, product_reference


app_sources = [
    "App/ApolloLiveRadioApp.swift", "App/Localization.swift", "App/MainMenuLocalizer.swift",
    "App/MainView.swift", "App/StreamMonitor.swift", "App/StationPrint.swift", "App/RadioSurface.swift",
    "App/FeatureViews.swift", "App/ConversionView.swift", "App/FileQueue.swift", "App/SettingsView.swift", "App/SupportLog.swift",
    "App/DiagnosticsView.swift",
    "App/StationStore.swift", "App/RadioMenu.swift", "App/ModelLibrary.swift", "App/ModelSettings.swift",
    "Audio/STFTRoundTrip.swift",
    "Audio/SpectralTransform.swift",
    "Audio/ArbitraryFFT.cpp",
    "Audio/FlacEncoder.swift",
    "Audio/PCM24Encoder.swift",
    "Audio/NativeFileReader.swift",
    "Audio/NativeAudioFileDecoder.swift",
    "Audio/FLACMetadataReader.swift",
    "Audio/NativeFLACFileWriter.swift",
    "Audio/NativeStreamDecoder.swift",
    "Audio/SourceRing.swift",
    "Audio/PlaybackTimeline.swift",
    "Audio/NativePlayer.swift",
    "Restoration/ModelArchive.swift",
    "Restoration/ApolloModel.swift",
    "Restoration/ModelCatalog.swift", "Restoration/MPASCNet.swift",
    "Restoration/LiveOverlap.swift",
    "Restoration/ModelExecutor.swift",
    "Restoration/RestorationCoordinator.swift",
    "Restoration/OfflineChunker.swift",
    "Restoration/NativeFileConverter.swift",
    "Restoration/MLXRuntime.swift",
    "Streaming/ICYStreamSplitter.swift",
    "Streaming/NativeHTTPStream.swift",
    "Streaming/MetadataTimeline.swift",
    "Streaming/NativeRadioSession.swift",
    "Streaming/OggFLACStream.swift",
    "Streaming/ICYWriter.swift",
    "Streaming/ShareClient.swift",
    "Streaming/PrivateInterface.swift",
    "Streaming/PrivateShareServer.swift", "Streaming/StationInfo.swift",
]
test_sources = [
    "Tests/NativeTests.swift",
    "Tools/TimelineHarness.swift",
    "Tools/FixtureURLProtocol.swift",
    "Audio/STFTRoundTrip.swift",
    "Audio/SpectralTransform.swift",
    "Audio/ArbitraryFFT.cpp",
    "Audio/FlacEncoder.swift",
    "Audio/PCM24Encoder.swift",
    "Audio/NativeFileReader.swift",
    "Audio/NativeAudioFileDecoder.swift",
    "Audio/FLACMetadataReader.swift",
    "Audio/NativeFLACFileWriter.swift",
    "Audio/NativeStreamDecoder.swift",
    "Audio/SourceRing.swift",
    "Audio/PlaybackTimeline.swift",
    "Audio/NativePlayer.swift",
    "Restoration/ModelArchive.swift",
    "Restoration/ApolloModel.swift",
    "Restoration/ModelCatalog.swift", "Restoration/MPASCNet.swift",
    "Restoration/LiveOverlap.swift",
    "Restoration/ModelExecutor.swift",
    "Restoration/RestorationCoordinator.swift",
    "Restoration/OfflineChunker.swift",
    "Restoration/NativeFileConverter.swift",
    "Restoration/MLXRuntime.swift",
    "Streaming/ICYStreamSplitter.swift",
    "Streaming/NativeHTTPStream.swift",
    "Streaming/MetadataTimeline.swift",
    "Streaming/NativeRadioSession.swift",
    "Streaming/OggFLACStream.swift",
    "Streaming/ICYWriter.swift",
    "Streaming/ShareClient.swift",
    "Streaming/PrivateInterface.swift",
    "Streaming/PrivateShareServer.swift", "Streaming/StationInfo.swift",
]
common = {
    "ALWAYS_SEARCH_USER_PATHS": "NO",
    "CLANG_CXX_LANGUAGE_STANDARD": "gnu++20",
    "CLANG_ENABLE_MODULES": "YES",
    "CLANG_ENABLE_OBJC_ARC": "YES",
    "CODE_SIGNING_ALLOWED": "NO",
    "CODE_SIGN_STYLE": "Manual",
    "CURRENT_PROJECT_VERSION": "21",
    "DEBUG_INFORMATION_FORMAT": "dwarf-with-dsym",
    "ENABLE_STRICT_OBJC_MSGSEND": "YES",
    "ENABLE_TESTABILITY": "YES",
    "ENABLE_USER_SCRIPT_SANDBOXING": "YES",
    "GCC_C_LANGUAGE_STANDARD": "gnu17",
    "GCC_NO_COMMON_BLOCKS": "YES",
    "MACOSX_DEPLOYMENT_TARGET": "15.0",
    "MARKETING_VERSION": "0.7.0",
    "ONLY_ACTIVE_ARCH": "YES",
    "PRODUCT_NAME": "$(TARGET_NAME)",
    "SDKROOT": "macosx",
    "SWIFT_EMIT_LOC_STRINGS": "YES",
    "SWIFT_INSTALL_OBJC_HEADER": "NO",
    "SWIFT_OPTIMIZATION_LEVEL": "-O",
    "SWIFT_VERSION": "6.0",
}
app_settings = {
    **common,
    "CODE_SIGNING_ALLOWED": "YES",
    "CODE_SIGN_IDENTITY": "-",
    "ENABLE_HARDENED_RUNTIME": "YES",
    "CODE_SIGN_ENTITLEMENTS": "App/ApolloLiveRadio.entitlements",
    "EMBEDDED_CONTENT_CONTAINS_SWIFT": "YES",
    "GENERATE_INFOPLIST_FILE": "NO",
    "INFOPLIST_FILE": "App/Info.plist",
    "LD_RUNPATH_SEARCH_PATHS": "$(inherited) @executable_path/../Frameworks",
    "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon",
    # Override only for an archive. Keep the local test host and package paths stable.
    "RADIO_PRODUCT_NAME": "$(TARGET_NAME)",
    "PRODUCT_NAME": "$(RADIO_PRODUCT_NAME)",
    "RADIO_DISPLAY_NAME": "Wellenfink",
    "RADIO_PRIVACY_URL": "",
    "RADIO_BUNDLE_ID": "com.example.ApolloLiveRadio",
    "PRODUCT_BUNDLE_IDENTIFIER": "$(RADIO_BUNDLE_ID)",
    "SWIFT_OBJC_BRIDGING_HEADER": "App/ApolloLiveRadio-Bridging-Header.h",
}
test_settings = {
    **common,
    "ALWAYS_EMBED_SWIFT_STANDARD_LIBRARIES": "YES",
    "BUNDLE_LOADER": "$(TEST_HOST)",
    "GENERATE_INFOPLIST_FILE": "NO",
    "INFOPLIST_FILE": "Tests/Info.plist",
    "PRODUCT_BUNDLE_IDENTIFIER": "com.example.ApolloLiveRadioTests",
    "SKIP_INSTALL": "YES",
    "SWIFT_OBJC_BRIDGING_HEADER": "App/ApolloLiveRadio-Bridging-Header.h",
    "TEST_HOST": "$(BUILT_PRODUCTS_DIR)/ApolloLiveRadio.app/Contents/MacOS/ApolloLiveRadio",
}
ui_settings = {
    **common,
    "ALWAYS_EMBED_SWIFT_STANDARD_LIBRARIES": "YES",
    "GENERATE_INFOPLIST_FILE": "NO",
    "INFOPLIST_FILE": "UITests/Info.plist",
    "PRODUCT_BUNDLE_IDENTIFIER": "com.example.ApolloLiveRadioUITests",
    "CODE_SIGNING_ALLOWED": "YES",
    "CODE_SIGN_IDENTITY": "-",
    "SKIP_INSTALL": "YES",
    "TEST_TARGET_NAME": "ApolloLiveRadio",
}
benchmark_settings = {
    **common,
    "GENERATE_INFOPLIST_FILE": "NO",
    "PRODUCT_BUNDLE_IDENTIFIER": "com.example.ApolloBenchmark",
    "SWIFT_OBJC_BRIDGING_HEADER": "App/ApolloLiveRadio-Bridging-Header.h",
}

project_id = ids.next()
package_reference = add(
    "XCRemoteSwiftPackageReference",
    repositoryURL="https://github.com/ml-explore/mlx-swift",
    requirement={"kind": "exactVersion", "version": "0.33.1"},
)
mlx_product = add("XCSwiftPackageProductDependency", package=package_reference, productName="MLX")
catalogs = [str(path.relative_to(ROOT)) for path in sorted((ROOT / "Resources/Localization").glob("*.xcstrings"))]
languages = sorted({"en"} | {
    language for path in catalogs for entry in json.loads((ROOT / path).read_text())["strings"].values()
    for language in entry.get("localizations", {})
})
notice_resources = [
    str(path.relative_to(ROOT))
    for path in sorted((ROOT / "Resources/ThirdParty").glob("*.txt"))
]
app_id, app_product = target(
    "ApolloLiveRadio",
    "com.apple.product-type.application",
    "ApolloLiveRadio.app",
    app_sources,
    [
        "Restoration/apollo-manifest.json",
        "Restoration/mpascnet.safetensors", "Restoration/mpascnet-manifest.json",
        "../LICENSE", "../NOTICE", "Resources/AppIcon.icon", "Resources/PrivacyInfo.xcprivacy",
    ] + notice_resources + catalogs,
    [],
    app_settings,
    mlx_product,
)
test_id, test_product = target(
    "ApolloLiveRadioTests",
    "com.apple.product-type.bundle.unit-test",
    "ApolloLiveRadioTests.xctest",
    test_sources,
    ["Tests/mpascnet-reference.bin", "Tests/mpascnet-double-fft.bin", "Tests/tiny-weights.safetensors", "Tests/inference-fixtures.safetensors", "Tests/stream-fixture.mp3", "Tests/stream-fixture.aac", "Restoration/apollo.safetensors", "Restoration/apollo-manifest.json",
        "Restoration/mpascnet.safetensors", "Restoration/mpascnet-manifest.json"],
    [app_id],
    test_settings,
    mlx_product,
)
ui_id, ui_product = target(
    "ApolloLiveRadioUITests",
    "com.apple.product-type.bundle.ui-testing",
    "ApolloLiveRadioUITests.xctest",
    ["UITests/ApolloLiveRadioUITests.swift"],
    [],
    [app_id],
    ui_settings,
)
benchmark_id, benchmark_product = target(
    "ApolloBenchmark",
    "com.apple.product-type.tool",
    "ApolloBenchmark",
    [
        "Tools/BenchmarkMain.swift",
        "Tools/TimelineHarness.swift",
        "Tools/SustainedHarness.swift",
        "Tools/SharingHarness.swift",
        "Tools/FileConversionHarness.swift",
        "Tools/FixtureURLProtocol.swift",
        "Tools/PacedFixtureURLProtocol.swift",
        "Tools/ProcessMemory.cpp",
        "Audio/STFTRoundTrip.swift",
        "Audio/SpectralTransform.swift",
        "Audio/ArbitraryFFT.cpp",
        "Audio/FlacEncoder.swift",
    "Audio/PCM24Encoder.swift",
    "Audio/NativeFileReader.swift",
    "Audio/NativeAudioFileDecoder.swift",
    "Audio/FLACMetadataReader.swift",
    "Audio/NativeFLACFileWriter.swift",
    "Audio/NativeStreamDecoder.swift",
    "Audio/SourceRing.swift",
    "Audio/PlaybackTimeline.swift",
    "Audio/NativePlayer.swift",
        "Restoration/ModelArchive.swift",
        "Restoration/ApolloModel.swift",
    "Restoration/ModelCatalog.swift", "Restoration/MPASCNet.swift",
        "Restoration/LiveOverlap.swift",
        "Restoration/ModelExecutor.swift",
    "Restoration/RestorationCoordinator.swift",
    "Restoration/OfflineChunker.swift",
    "Restoration/NativeFileConverter.swift",
    "Restoration/MLXRuntime.swift",
    "Streaming/ICYStreamSplitter.swift",
    "Streaming/NativeHTTPStream.swift",
    "Streaming/MetadataTimeline.swift",
    "Streaming/NativeRadioSession.swift",
    "Streaming/OggFLACStream.swift",
    "Streaming/ICYWriter.swift",
    "Streaming/ShareClient.swift",
    "Streaming/PrivateInterface.swift",
    "Streaming/PrivateShareServer.swift", "Streaming/StationInfo.swift",
    ],
    [],
    [],
    benchmark_settings,
    mlx_product,
)

app_group = group("App", [file_reference(path) for path in app_sources if path.startswith("App/")] + [
    file_reference("App/Info.plist"),
    file_reference("App/ApolloLiveRadio.entitlements"),
    file_reference("App/ApolloLiveRadio-Bridging-Header.h"),
])
audio_group = group("Audio", [file_reference(path) for path in [
    "Audio/STFTRoundTrip.swift",
    "Audio/SpectralTransform.swift", "Audio/ArbitraryFFT.cpp", "Audio/FlacEncoder.swift",
    "Audio/PCM24Encoder.swift",
    "Audio/NativeFileReader.swift",
    "Audio/NativeAudioFileDecoder.swift",
    "Audio/FLACMetadataReader.swift",
    "Audio/NativeFLACFileWriter.swift", "Audio/NativeStreamDecoder.swift", "Audio/SourceRing.swift",
    "Audio/PlaybackTimeline.swift", "Audio/NativePlayer.swift"
]])
restoration_group = group("Restoration", [file_reference(path) for path in [
    "Restoration/ModelArchive.swift", "Restoration/ApolloModel.swift",
    "Restoration/ModelCatalog.swift", "Restoration/MPASCNet.swift",
    "Restoration/LiveOverlap.swift", "Restoration/ModelExecutor.swift",
    "Restoration/RestorationCoordinator.swift",
    "Restoration/OfflineChunker.swift",
    "Restoration/NativeFileConverter.swift", "Restoration/MLXRuntime.swift"
]])
streaming_group = group("Streaming", [
    file_reference("Streaming/ICYStreamSplitter.swift"),
    file_reference("Streaming/NativeHTTPStream.swift"),
    file_reference("Streaming/MetadataTimeline.swift"),
    file_reference("Streaming/NativeRadioSession.swift"),
    file_reference("Streaming/OggFLACStream.swift"),
    file_reference("Streaming/ICYWriter.swift"),
    file_reference("Streaming/ShareClient.swift"),
    file_reference("Streaming/PrivateInterface.swift"),
    file_reference("Streaming/StationInfo.swift"), file_reference("Streaming/PrivateShareServer.swift")
])
test_group = group("Tests", [file_reference(path) for path in [
    "Tests/NativeTests.swift", "Tests/Info.plist", "Tests/tiny-weights.safetensors",
    "Tests/inference-fixtures.safetensors", "Tests/stream-fixture.mp3", "Tests/stream-fixture.aac"
]])
ui_group = group("UITests", [file_reference(path) for path in [
    "UITests/ApolloLiveRadioUITests.swift", "UITests/Info.plist"
]])
tools_group = group("Tools", [file_reference(path) for path in [
    "Tools/BenchmarkMain.swift", "Tools/generate_xcodeproj.py",
    "Tools/export_mpascnet.py", "Tools/model_archive.py", "Tools/export_apollo_weights.py", "Tools/export_inference_fixtures.py",
    "Tools/export_full_reference.py", "Tools/export_mixed_reference.py",
    "Tools/analyze_overlap.py", "Tools/archive_smoke.swift", "Tools/decoder_smoke.swift",
    "Tools/TimelineHarness.swift", "Tools/FixtureURLProtocol.swift", "Tools/ogg_smoke.swift",
    "Tools/SharingHarness.swift", "Tools/FileConversionHarness.swift", "Tools/SustainedHarness.swift",
    "Tools/PacedFixtureURLProtocol.swift",
    "Tools/ProcessMemory.cpp", "Tools/stft_smoke.cpp", "Tools/flac_smoke.swift",
    "Tools/flac_writer_smoke.swift", "Tools/metadata_probe.swift", "Tools/fft_debug.cpp",
]])
resources_group = group("Resources", [
    group("Localization", [file_reference(path) for path in catalogs]),
    group("ThirdParty", [file_reference(path) for path in notice_resources])
])
products_group = add(
    "PBXGroup",
    children=[app_product, test_product, ui_product, benchmark_product],
    name="Products",
    path="",
    sourceTree="<group>",
)
main_group = add(
    "PBXGroup",
    children=[app_group, audio_group, restoration_group, streaming_group, resources_group, test_group, ui_group, tools_group, products_group] + [file_reference("../LICENSE"), file_reference("../NOTICE")],
    name="ApolloLiveRadio",
    path="",
    sourceTree="<group>",
)
project_configurations = configuration_list([
    configuration("Debug", common),
    configuration("Release", common),
])
objects[project_id] = {
    "isa": "PBXProject",
    "attributes": {
        "BuildIndependentTargetsInParallel": "YES",
        "LastSwiftUpdateCheck": 2700,
        "LastUpgradeCheck": 2700,
        "TargetAttributes": {
            app_id: {"CreatedOnToolsVersion": 27.3},
            test_id: {"CreatedOnToolsVersion": 27.3, "TestTargetID": app_id},
            ui_id: {"CreatedOnToolsVersion": 27.3, "TestTargetID": app_id},
            benchmark_id: {"CreatedOnToolsVersion": 27.3},
        },
    },
    "buildConfigurationList": project_configurations,
    "compatibilityVersion": "Xcode 14.0",
    "developmentRegion": "en",
    "hasScannedForEncodings": 0,
    "knownRegions": languages,
    "mainGroup": main_group,
    "packageReferences": [package_reference],
    "productRefGroup": products_group,
    "projectDirPath": "",
    "projectRoot": "",
    "targets": [app_id, test_id, ui_id, benchmark_id],
}

PROJECT_DIR.mkdir(parents=True, exist_ok=True)
objects_text = ";\n".join(
    f"\t\t{identifier} = {render(body, 3)}" for identifier, body in objects.items()
) + ";"
PROJECT_DIR.joinpath("project.pbxproj").write_text(
    "// !$*UTF8*$!\n{\n"
    "\tarchiveVersion = 1;\n"
    "\tclasses = {\n\t};\n"
    "\tobjectVersion = 60;\n"
    "\tobjects = {\n"
    + objects_text
    + "\n\t};\n"
    + f"\trootObject = {project_id};\n"
    + "}\n"
)

workspace = PROJECT_DIR / "project.xcworkspace"
workspace.mkdir(exist_ok=True)
workspace.joinpath("contents.xcworkspacedata").write_text(
    '<?xml version="1.0" encoding="UTF-8"?>\n'
    '<Workspace version="1.0">\n'
    '   <FileRef location="self:"></FileRef>\n'
    '</Workspace>\n'
)


def buildable(identifier, name, product):
    return f'''      <BuildableReference
         BuildableIdentifier = "primary"
         BlueprintIdentifier = "{identifier}"
         BuildableName = "{product}"
         BlueprintName = "{name}"
         ReferencedContainer = "container:ApolloLiveRadio.xcodeproj">
      </BuildableReference>'''


scheme_dir = PROJECT_DIR / "xcshareddata/xcschemes"
scheme_dir.mkdir(parents=True, exist_ok=True)
app_buildable = buildable(app_id, "ApolloLiveRadio", "ApolloLiveRadio.app")
test_buildable = buildable(test_id, "ApolloLiveRadioTests", "ApolloLiveRadioTests.xctest")
ui_buildable = buildable(ui_id, "ApolloLiveRadioUITests", "ApolloLiveRadioUITests.xctest")
benchmark_buildable = buildable(benchmark_id, "ApolloBenchmark", "ApolloBenchmark")
scheme_dir.joinpath("ApolloLiveRadio.xcscheme").write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion = "2700" version = "1.7">
   <BuildAction parallelizeBuildables = "YES" buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting = "YES" buildForRunning = "YES" buildForProfiling = "YES" buildForArchiving = "YES" buildForAnalyzing = "YES">
{app_buildable}
         </BuildActionEntry>
         <BuildActionEntry buildForTesting = "YES" buildForRunning = "NO" buildForProfiling = "NO" buildForArchiving = "NO" buildForAnalyzing = "NO">
{test_buildable}
         </BuildActionEntry>
         <BuildActionEntry buildForTesting = "YES" buildForRunning = "NO" buildForProfiling = "NO" buildForArchiving = "NO" buildForAnalyzing = "NO">
{ui_buildable}
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction buildConfiguration = "Debug" selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv = "YES">
      <Testables>
         <TestableReference skipped = "NO">
{test_buildable}
         </TestableReference>
         <TestableReference skipped = "NO">
{ui_buildable}
         </TestableReference>
      </Testables>
   </TestAction>
   <LaunchAction buildConfiguration = "Debug" selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle = "0" useCustomWorkingDirectory = "NO" ignoresPersistentStateOnLaunch = "NO" debugDocumentVersioning = "YES" debugServiceExtension = "internal" allowLocationSimulation = "YES">
      <BuildableProductRunnable runnableDebuggingMode = "0">
{app_buildable}
      </BuildableProductRunnable>
   </LaunchAction>
   <ProfileAction buildConfiguration = "Release" shouldUseLaunchSchemeArgsEnv = "YES" savedToolIdentifier = "" useCustomWorkingDirectory = "NO" debugDocumentVersioning = "YES">
      <BuildableProductRunnable runnableDebuggingMode = "0">
{app_buildable}
      </BuildableProductRunnable>
   </ProfileAction>
   <AnalyzeAction buildConfiguration = "Debug">
   </AnalyzeAction>
   <ArchiveAction buildConfiguration = "Release" revealArchiveInOrganizer = "YES">
   </ArchiveAction>
</Scheme>
''')
scheme_dir.joinpath("ApolloBenchmark.xcscheme").write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion = "2700" version = "1.7">
   <BuildAction parallelizeBuildables = "YES" buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting = "YES" buildForRunning = "YES" buildForProfiling = "YES" buildForArchiving = "YES" buildForAnalyzing = "YES">
{benchmark_buildable}
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <LaunchAction buildConfiguration = "Release" selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle = "0" useCustomWorkingDirectory = "NO" ignoresPersistentStateOnLaunch = "NO" debugDocumentVersioning = "YES" debugServiceExtension = "internal" allowLocationSimulation = "YES">
      <BuildableProductRunnable runnableDebuggingMode = "0">
{benchmark_buildable}
      </BuildableProductRunnable>
   </LaunchAction>
</Scheme>
''')
print(PROJECT_DIR)
