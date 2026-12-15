// Build an isolated XCTest runner for the already-built app. It sends real
// simulator touches to production UIKit recognizers, with no delegate injection.
import { spawnSync } from 'node:child_process';
import { readFile, mkdir, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const directory = process.env.OEM_GESTURE_TEST_DIR ?? '/tmp/oem-map-ui-tests';
const device = process.env.OEM_SIMULATOR_ID;
if (!device) throw new Error('Set OEM_SIMULATOR_ID to the ID of your booted iOS simulator');
const project = path.join(directory, 'Gestures.xcodeproj');
await mkdir(path.join(project, 'xcshareddata/xcschemes'), { recursive: true });
await writeFile(path.join(directory, 'MapGestureUITests.swift'), await readFile(path.join(root, 'tests/MapGestureUITests.swift')));
const settings = 'SDKROOT = iphonesimulator; IPHONEOS_DEPLOYMENT_TARGET = 17.0; SWIFT_VERSION = 5.0; CLANG_ENABLE_MODULES = YES; GENERATE_INFOPLIST_FILE = YES; PRODUCT_BUNDLE_IDENTIFIER = com.terraonline.camera-ui-tests; PRODUCT_NAME = "$(TARGET_NAME)"; TARGETED_DEVICE_FAMILY = "1,2"; CODE_SIGNING_ALLOWED = NO; ENABLE_TESTING_SEARCH_PATHS = YES;';
await writeFile(path.join(project, 'project.pbxproj'), `// !$*UTF8*$!
{ archiveVersion = 1; classes = {}; objectVersion = 56; objects = {
 A00000000000000000000001 = {isa = PBXProject; buildConfigurationList = A00000000000000000000010; compatibilityVersion = "Xcode 14.0"; developmentRegion = en; mainGroup = A00000000000000000000002; productRefGroup = A00000000000000000000003; projectDirPath = ""; projectRoot = ""; targets = (A00000000000000000000004); };
 A00000000000000000000002 = {isa = PBXGroup; children = (A00000000000000000000005,A00000000000000000000003); sourceTree = "<group>"; };
 A00000000000000000000003 = {isa = PBXGroup; children = (A00000000000000000000006); name = Products; sourceTree = "<group>"; };
 A00000000000000000000004 = {isa = PBXNativeTarget; buildConfigurationList = A00000000000000000000011; buildPhases = (A00000000000000000000008,A00000000000000000000009); buildRules = (); dependencies = (); name = Gestures; productName = Gestures; productReference = A00000000000000000000006; productType = "com.apple.product-type.bundle.ui-testing"; };
 A00000000000000000000005 = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = MapGestureUITests.swift; sourceTree = "<group>"; };
 A00000000000000000000006 = {isa = PBXFileReference; explicitFileType = wrapper.cfbundle; path = Gestures.xctest; sourceTree = BUILT_PRODUCTS_DIR; };
 A00000000000000000000007 = {isa = PBXBuildFile; fileRef = A00000000000000000000005; };
 A00000000000000000000008 = {isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (A00000000000000000000007); runOnlyForDeploymentPostprocessing = 0; };
 A00000000000000000000009 = {isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0; };
 A00000000000000000000010 = {isa = XCConfigurationList; buildConfigurations = (A00000000000000000000012); defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug; };
 A00000000000000000000011 = {isa = XCConfigurationList; buildConfigurations = (A00000000000000000000013); defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug; };
 A00000000000000000000012 = {isa = XCBuildConfiguration; buildSettings = {${settings}}; name = Debug; };
 A00000000000000000000013 = {isa = XCBuildConfiguration; buildSettings = {${settings}}; name = Debug; };
 }; rootObject = A00000000000000000000001; }
`);
await writeFile(path.join(project, 'xcshareddata/xcschemes/Gestures.xcscheme'), `<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2700" version="1.3"><BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="NO" buildForProfiling="NO" buildForArchiving="NO" buildForAnalyzing="YES"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="A00000000000000000000004" BuildableName="Gestures.xctest" BlueprintName="Gestures" ReferencedContainer="container:Gestures.xcodeproj"/></BuildActionEntry></BuildActionEntries></BuildAction><TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES"><Testables><TestableReference skipped="NO"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="A00000000000000000000004" BuildableName="Gestures.xctest" BlueprintName="Gestures" ReferencedContainer="container:Gestures.xcodeproj"/></TestableReference></Testables></TestAction></Scheme>`);
const only = process.argv.indexOf('--only');
const extra = only >= 0 ? process.argv[only + 1].split(',').map(name => '-only-testing:Gestures/MapGestureUITests/' + name) : ['-skip-testing:Gestures/MapGestureUITests/testSmoke'];
const result = spawnSync('xcodebuild', ['test', '-project', project, '-scheme', 'Gestures', '-destination', `platform=iOS Simulator,id=${device}`, '-derivedDataPath', path.join(directory, 'build'), '-parallel-testing-enabled', 'NO', 'CODE_SIGNING_ALLOWED=NO', ...extra], { stdio: 'inherit' });
process.exit(result.status ?? 1);
