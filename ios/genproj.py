import hashlib, os, plistlib
here = os.path.dirname(os.path.abspath(__file__))
out = os.path.join(here, "Kura.xcodeproj", "project.pbxproj")
app_id = os.environ.get("KURA_BUNDLE_ID", "com.dougrocha.kura.phone")
def oid(name): return hashlib.sha1(name.encode()).hexdigest()[:24].upper()
ios = ["KuraPhoneApp", "LibraryView", "EmbeddedServer", "Pasteboard", "CodeScanner", "SettingsView", "DevicesView", "ImageEditor", "BottomCard", "DeviceFields", "AddDeviceView", "ScanBox", "CodeTiles", "ShareInbox", "InboxImport", "BackgroundSync"]
shared = ["KuraClient","NewImage","VideoGIF","Coalescing","SyncControl","Captioner","CaptionQueue","LibraryModel","Usage","DevicesModel","DeviceViews","ServerPane","TailscaleCard", "AppIconImage", "LibraryCache", "AnimatedImage", "CopyBurst", "Notice", "Appearance", "SampleDevices", "DeviceLabels"]
files = [("ios",n) for n in ios] + [("shared",n) for n in shared]
ext_files = [("ios","ShareInbox"), ("shared","Appearance"), ("share","ShareViewController")]
ui_files = ["KuraTestCase", "AppTests", "PictureTour"]
for folder, listed, name in (("Sources", ios, "ios"), ("ShareExtension", ["ShareViewController"], "ext_files"), ("UITests", ui_files, "ui_files")):
    on_disk = {f[:-6] for f in os.listdir(os.path.join(here, folder)) if f.endswith(".swift")}
    if on_disk != set(listed):
        raise SystemExit(f"genproj.py: ios/{folder} has {sorted(on_disk - set(listed))} not in `{name}` and lists {sorted(set(listed) - on_disk)} not on disk. "
                         "Add or remove the file in genproj.py; Xcode edits to the project are overwritten by ios/build.sh.")
def write(path, data):
    if os.path.exists(path) and open(path, "rb").read() == data: return
    with open(path, "wb") as f: f.write(data)
def write_plist(path, data): write(path, plistlib.dumps(data))
entitlements = {"com.apple.security.application-groups": ["$(KURA_APP_GROUP)"]}
os.makedirs(os.path.join(here, "ShareExtension"), exist_ok=True)
write_plist(os.path.join(here, "Kura.entitlements"), entitlements)
write_plist(os.path.join(here, "ShareExtension", "ShareExtension.entitlements"), entitlements)
write_plist(os.path.join(here, "ShareExtension", "Info.plist"), {
    "CFBundleIdentifier": "$(PRODUCT_BUNDLE_IDENTIFIER)", "CFBundleName": "Kura", "CFBundleDisplayName": "Kura",
    "CFBundleExecutable": "$(EXECUTABLE_NAME)", "CFBundlePackageType": "XPC!",
    "CFBundleShortVersionString": "$(MARKETING_VERSION)", "CFBundleVersion": "$(CURRENT_PROJECT_VERSION)",
    "KuraAppGroup": "$(KURA_APP_GROUP)",
    "NSExtension": {
        "NSExtensionPointIdentifier": "com.apple.share-services",
        "NSExtensionPrincipalClass": "$(PRODUCT_MODULE_NAME).ShareViewController",
        "NSExtensionAttributes": {"NSExtensionActivationRule": {"NSExtensionActivationSupportsImageWithMaxCount": 20, "NSExtensionActivationSupportsMovieWithMaxCount": 20}},
    },
})
L = []
w = L.append
w("// !$*UTF8*$!\n{\n\tarchiveVersion = 1;\n\tclasses = {\n\t};\n\tobjectVersion = 77;\n\tobjects = {\n")
w("\n/* Begin PBXBuildFile section */\n")
for g,n in files:
    w(f"\t\t{oid('bf'+g+n)} /* {n}.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {oid('fr'+g+n)} /* {n}.swift */; }};\n")
for g,n in ext_files:
    w(f"\t\t{oid('bfext'+g+n)} /* {n}.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {oid('fr'+g+n)} /* {n}.swift */; }};\n")
for n in ui_files:
    w(f"\t\t{oid('bfui'+n)} /* {n}.swift in Sources */ = {{isa = PBXBuildFile; fileRef = {oid('frui'+n)} /* {n}.swift */; }};\n")
w(f"\t\t{oid('bfembed')} /* ShareExtension.appex in Embed Foundation Extensions */ = {{isa = PBXBuildFile; fileRef = {oid('frappex')} /* ShareExtension.appex */; settings = {{ATTRIBUTES = (RemoveHeadersOnCopy, ); }}; }};\n")
w(f"\t\t{oid('bficon')} /* AppIcon.icon in Resources */ = {{isa = PBXBuildFile; fileRef = {oid('fricon')} /* AppIcon.icon */; }};\n")
w("/* End PBXBuildFile section */\n\n/* Begin PBXContainerItemProxy section */\n")
w(f"\t\t{oid('proxy')} /* PBXContainerItemProxy */ = {{\n\t\t\tisa = PBXContainerItemProxy;\n\t\t\tcontainerPortal = {oid('project')} /* Project object */;\n\t\t\tproxyType = 1;\n\t\t\tremoteGlobalIDString = {oid('exttarget')};\n\t\t\tremoteInfo = ShareExtension;\n\t\t}};\n")
w(f"\t\t{oid('uiproxy')} /* PBXContainerItemProxy */ = {{\n\t\t\tisa = PBXContainerItemProxy;\n\t\t\tcontainerPortal = {oid('project')} /* Project object */;\n\t\t\tproxyType = 1;\n\t\t\tremoteGlobalIDString = {oid('target')};\n\t\t\tremoteInfo = Kura;\n\t\t}};\n")
w("/* End PBXContainerItemProxy section */\n\n/* Begin PBXCopyFilesBuildPhase section */\n")
w(f"\t\t{oid('phembed')} /* Embed Foundation Extensions */ = {{\n\t\t\tisa = PBXCopyFilesBuildPhase;\n\t\t\tbuildActionMask = 2147483647;\n\t\t\tdstPath = \"\";\n\t\t\tdstSubfolderSpec = 13;\n\t\t\tfiles = (\n\t\t\t\t{oid('bfembed')},\n\t\t\t);\n\t\t\tname = \"Embed Foundation Extensions\";\n\t\t\trunOnlyForDeploymentPostprocessing = 0;\n\t\t}};\n")
w("/* End PBXCopyFilesBuildPhase section */\n\n/* Begin PBXFileReference section */\n")
for g,n in files + [("share","ShareViewController")]:
    w(f"\t\t{oid('fr'+g+n)} /* {n}.swift */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = {n}.swift; sourceTree = \"<group>\"; }};\n")
for n in ui_files:
    w(f"\t\t{oid('frui'+n)} /* {n}.swift */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = {n}.swift; sourceTree = \"<group>\"; }};\n")
w(f"\t\t{oid('frxctest')} /* KuraUITests.xctest */ = {{isa = PBXFileReference; explicitFileType = wrapper.cfbundle; includeInIndex = 0; path = KuraUITests.xctest; sourceTree = BUILT_PRODUCTS_DIR; }};\n")
w(f"\t\t{oid('frextplist')} /* Info.plist */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = \"<group>\"; }};\n")
w(f"\t\t{oid('frent')} /* Kura.entitlements */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; path = Kura.entitlements; sourceTree = \"<group>\"; }};\n")
w(f"\t\t{oid('frextent')} /* ShareExtension.entitlements */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; path = ShareExtension.entitlements; sourceTree = \"<group>\"; }};\n")
w(f"\t\t{oid('frappex')} /* ShareExtension.appex */ = {{isa = PBXFileReference; explicitFileType = \"wrapper.app-extension\"; includeInIndex = 0; path = ShareExtension.appex; sourceTree = BUILT_PRODUCTS_DIR; }};\n")
w(f"\t\t{oid('fricon')} /* AppIcon.icon */ = {{isa = PBXFileReference; lastKnownFileType = folder.iconcomposer.icon; path = AppIcon.icon; sourceTree = \"<group>\"; }};\n")
w(f"\t\t{oid('frplist')} /* Info.plist */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = \"<group>\"; }};\n")
w(f"\t\t{oid('frheader')} /* kura.h */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.c.h; path = kura.h; sourceTree = \"<group>\"; }};\n")
w(f"\t\t{oid('frapp')} /* Kura.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = Kura.app; sourceTree = BUILT_PRODUCTS_DIR; }};\n")
w("/* End PBXFileReference section */\n\n/* Begin PBXFrameworksBuildPhase section */\n")
for key in ('phfw','phextfw','phuifw'):
    w(f"\t\t{oid(key)} /* Frameworks */ = {{\n\t\t\tisa = PBXFrameworksBuildPhase;\n\t\t\tbuildActionMask = 2147483647;\n\t\t\tfiles = (\n\t\t\t);\n\t\t\trunOnlyForDeploymentPostprocessing = 0;\n\t\t}};\n")
w("/* End PBXFrameworksBuildPhase section */\n\n/* Begin PBXGroup section */\n")
def group(key, name, children, path=None):
    p = f"\t\t\tpath = {path};\n" if path else ""
    nm = f"\t\t\tname = {name};\n" if name and not path else ""
    ch = "".join(f"\t\t\t\t{c},\n" for c in children)
    w(f"\t\t{oid(key)} = {{\n\t\t\tisa = PBXGroup;\n\t\t\tchildren = (\n{ch}\t\t\t);\n{nm}{p}\t\t\tsourceTree = \"<group>\";\n\t\t}};\n")
group('gmain', None, [oid('gios'), oid('gshare'), oid('gshared'), oid('gres'), oid('grust'), oid('gui'), oid('frplist'), oid('frent'), oid('gproducts')])
group('gios', None, [oid('fr'+'ios'+n) for n in ios], path='Sources')
group('gui', None, [oid('frui'+n) for n in ui_files], path='UITests')
group('gshare', None, [oid('frshareShareViewController'), oid('frextplist'), oid('frextent')], path='ShareExtension')
w(f"\t\t{oid('gshared')} /* Shared with the Mac */ = {{\n\t\t\tisa = PBXGroup;\n\t\t\tchildren = (\n" + "".join(f"\t\t\t\t{oid('frshared'+n)},\n" for n in shared) + "\t\t\t);\n\t\t\tname = \"Shared with the Mac\";\n\t\t\tpath = ../macos/Sources/Kura;\n\t\t\tsourceTree = \"<group>\";\n\t\t};\n")
w(f"\t\t{oid('gres')} = {{\n\t\t\tisa = PBXGroup;\n\t\t\tchildren = (\n\t\t\t\t{oid('fricon')},\n\t\t\t);\n\t\t\tname = Resources;\n\t\t\tpath = ../macos/Resources;\n\t\t\tsourceTree = \"<group>\";\n\t\t}};\n")
w(f"\t\t{oid('grust')} = {{\n\t\t\tisa = PBXGroup;\n\t\t\tchildren = (\n\t\t\t\t{oid('frheader')},\n\t\t\t);\n\t\t\tname = kura-ffi;\n\t\t\tpath = ../crates/kura-ffi/include;\n\t\t\tsourceTree = \"<group>\";\n\t\t}};\n")
w(f"\t\t{oid('gproducts')} = {{\n\t\t\tisa = PBXGroup;\n\t\t\tchildren = (\n\t\t\t\t{oid('frapp')},\n\t\t\t\t{oid('frappex')},\n\t\t\t\t{oid('frxctest')},\n\t\t\t);\n\t\t\tname = Products;\n\t\t\tsourceTree = \"<group>\";\n\t\t}};\n")
w("/* End PBXGroup section */\n\n/* Begin PBXNativeTarget section */\n")
w(f"""\t\t{oid('target')} /* Kura */ = {{
\t\t\tisa = PBXNativeTarget;
\t\t\tbuildConfigurationList = {oid('cltarget')};
\t\t\tbuildPhases = (
\t\t\t\t{oid('phrust')},
\t\t\t\t{oid('phsrc')},
\t\t\t\t{oid('phfw')},
\t\t\t\t{oid('phres')},
\t\t\t\t{oid('phembed')},
\t\t\t);
\t\t\tbuildRules = (
\t\t\t);
\t\t\tdependencies = (
\t\t\t\t{oid('dep')},
\t\t\t);
\t\t\tname = Kura;
\t\t\tproductName = Kura;
\t\t\tproductReference = {oid('frapp')};
\t\t\tproductType = "com.apple.product-type.application";
\t\t}};
\t\t{oid('exttarget')} /* ShareExtension */ = {{
\t\t\tisa = PBXNativeTarget;
\t\t\tbuildConfigurationList = {oid('clext')};
\t\t\tbuildPhases = (
\t\t\t\t{oid('phextsrc')},
\t\t\t\t{oid('phextfw')},
\t\t\t);
\t\t\tbuildRules = (
\t\t\t);
\t\t\tdependencies = (
\t\t\t);
\t\t\tname = ShareExtension;
\t\t\tproductName = ShareExtension;
\t\t\tproductReference = {oid('frappex')};
\t\t\tproductType = "com.apple.product-type.app-extension";
\t\t}};
\t\t{oid('uitarget')} /* KuraUITests */ = {{
\t\t\tisa = PBXNativeTarget;
\t\t\tbuildConfigurationList = {oid('clui')};
\t\t\tbuildPhases = (
\t\t\t\t{oid('phuisrc')},
\t\t\t\t{oid('phuifw')},
\t\t\t);
\t\t\tbuildRules = (
\t\t\t);
\t\t\tdependencies = (
\t\t\t\t{oid('depui')},
\t\t\t);
\t\t\tname = KuraUITests;
\t\t\tproductName = KuraUITests;
\t\t\tproductReference = {oid('frxctest')};
\t\t\tproductType = "com.apple.product-type.bundle.ui-testing";
\t\t}};
/* End PBXNativeTarget section */

/* Begin PBXProject section */
\t\t{oid('project')} /* Project object */ = {{
\t\t\tisa = PBXProject;
\t\t\tattributes = {{
\t\t\t\tBuildIndependentTargetsInParallel = 1;
\t\t\t\tLastUpgradeCheck = 2720;
\t\t\t\tTargetAttributes = {{
\t\t\t\t\t{oid('uitarget')} = {{
\t\t\t\t\t\tTestTargetID = {oid('target')};
\t\t\t\t\t}};
\t\t\t\t}};
\t\t\t}};
\t\t\tbuildConfigurationList = {oid('clproject')};
\t\t\tdevelopmentRegion = en;
\t\t\thasScannedForEncodings = 0;
\t\t\tknownRegions = (
\t\t\t\ten,
\t\t\t\tBase,
\t\t\t);
\t\t\tmainGroup = {oid('gmain')};
\t\t\tproductRefGroup = {oid('gproducts')};
\t\t\tprojectDirPath = "";
\t\t\tprojectRoot = "";
\t\t\ttargets = (
\t\t\t\t{oid('target')},
\t\t\t\t{oid('exttarget')},
\t\t\t\t{oid('uitarget')},
\t\t\t);
\t\t}};
/* End PBXProject section */

/* Begin PBXResourcesBuildPhase section */
\t\t{oid('phres')} /* Resources */ = {{
\t\t\tisa = PBXResourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t\t{oid('bficon')},
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXResourcesBuildPhase section */

/* Begin PBXShellScriptBuildPhase section */
\t\t{oid('phrust')} /* Build kura-server (Rust) */ = {{
\t\t\tisa = PBXShellScriptBuildPhase;
\t\t\talwaysOutOfDate = 1;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t);
\t\t\tinputPaths = (
\t\t\t);
\t\t\tname = "Build kura-server (Rust)";
\t\t\toutputPaths = (
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t\tshellPath = /bin/bash;
\t\t\tshellScript = "\\"$PROJECT_DIR/rust.sh\\"\\n";
\t\t\tshowEnvVarsInLog = 0;
\t\t}};
/* End PBXShellScriptBuildPhase section */

/* Begin PBXSourcesBuildPhase section */
\t\t{oid('phsrc')} /* Sources */ = {{
\t\t\tisa = PBXSourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
""")
for g,n in files: w(f"\t\t\t\t{oid('bf'+g+n)},\n")
w("\t\t\t);\n\t\t\trunOnlyForDeploymentPostprocessing = 0;\n\t\t};\n")
w(f"\t\t{oid('phextsrc')} /* Sources */ = {{\n\t\t\tisa = PBXSourcesBuildPhase;\n\t\t\tbuildActionMask = 2147483647;\n\t\t\tfiles = (\n")
for g,n in ext_files: w(f"\t\t\t\t{oid('bfext'+g+n)},\n")
w("\t\t\t);\n\t\t\trunOnlyForDeploymentPostprocessing = 0;\n\t\t};\n")
w(f"\t\t{oid('phuisrc')} /* Sources */ = {{\n\t\t\tisa = PBXSourcesBuildPhase;\n\t\t\tbuildActionMask = 2147483647;\n\t\t\tfiles = (\n")
for n in ui_files: w(f"\t\t\t\t{oid('bfui'+n)},\n")
w("\t\t\t);\n\t\t\trunOnlyForDeploymentPostprocessing = 0;\n\t\t};\n/* End PBXSourcesBuildPhase section */\n\n/* Begin PBXTargetDependency section */\n")
w(f"\t\t{oid('dep')} /* PBXTargetDependency */ = {{\n\t\t\tisa = PBXTargetDependency;\n\t\t\ttarget = {oid('exttarget')} /* ShareExtension */;\n\t\t\ttargetProxy = {oid('proxy')} /* PBXContainerItemProxy */;\n\t\t}};\n")
w(f"\t\t{oid('depui')} /* PBXTargetDependency */ = {{\n\t\t\tisa = PBXTargetDependency;\n\t\t\ttarget = {oid('target')} /* Kura */;\n\t\t\ttargetProxy = {oid('uiproxy')} /* PBXContainerItemProxy */;\n\t\t}};\n")
w("/* End PBXTargetDependency section */\n\n/* Begin XCBuildConfiguration section */\n")
proj_common = {
 "ONLY_ACTIVE_ARCH":"YES","ASSETCATALOG_COMPILER_GENERATE_SWIFT_ASSET_SYMBOL_EXTENSIONS":"YES",
 "CLANG_ANALYZER_NONNULL":"YES","CLANG_ENABLE_OBJC_ARC":"YES","CLANG_ENABLE_OBJC_WEAK":"YES",
 "CLANG_WARN_BLOCK_CAPTURE_AUTORELEASING":"YES","CLANG_WARN_BOOL_CONVERSION":"YES","CLANG_WARN_COMMA":"YES",
 "CLANG_WARN_CONSTANT_CONVERSION":"YES","CLANG_WARN_DEPRECATED_OBJC_IMPLEMENTATIONS":"YES",
 "CLANG_WARN_DIRECT_OBJC_ISA_USAGE":"YES_ERROR","CLANG_WARN_DOCUMENTATION_COMMENTS":"YES","CLANG_WARN_EMPTY_BODY":"YES",
 "CLANG_WARN_ENUM_CONVERSION":"YES","CLANG_WARN_INFINITE_RECURSION":"YES","CLANG_WARN_INT_CONVERSION":"YES",
 "CLANG_WARN_NON_LITERAL_NULL_CONVERSION":"YES","CLANG_WARN_OBJC_IMPLICIT_RETAIN_SELF":"YES",
 "CLANG_WARN_OBJC_LITERAL_CONVERSION":"YES","CLANG_WARN_OBJC_ROOT_CLASS":"YES_ERROR",
 "CLANG_WARN_QUOTED_INCLUDE_IN_FRAMEWORK_HEADER":"YES","CLANG_WARN_RANGE_LOOP_ANALYSIS":"YES",
 "CLANG_WARN_STRICT_PROTOTYPES":"YES","CLANG_WARN_SUSPICIOUS_MOVE":"YES","CLANG_WARN_UNGUARDED_AVAILABILITY":"YES_AGGRESSIVE",
 "CLANG_WARN_UNREACHABLE_CODE":"YES","CLANG_WARN__DUPLICATE_METHOD_MATCH":"YES","GCC_NO_COMMON_BLOCKS":"YES",
 "GCC_WARN_64_TO_32_BIT_CONVERSION":"YES","GCC_WARN_ABOUT_RETURN_TYPE":"YES_ERROR","GCC_WARN_UNDECLARED_SELECTOR":"YES",
 "GCC_WARN_UNINITIALIZED_AUTOS":"YES_AGGRESSIVE","GCC_WARN_UNUSED_FUNCTION":"YES","GCC_WARN_UNUSED_VARIABLE":"YES",
 "LOCALIZATION_PREFERS_STRING_CATALOGS":"YES","STRING_CATALOG_GENERATE_SYMBOLS":"YES",
 "ALWAYS_SEARCH_USER_PATHS":"NO","CLANG_ENABLE_MODULES":"YES","ENABLE_USER_SCRIPT_SANDBOXING":"NO",
 "IPHONEOS_DEPLOYMENT_TARGET":"26.0","SDKROOT":"iphoneos","SWIFT_VERSION":"6.0","ENABLE_STRICT_OBJC_MSGSEND":"YES",
 "GCC_C_LANGUAGE_STANDARD":"gnu17","CLANG_CXX_LANGUAGE_STANDARD":"\"gnu++20\"",
 "KURA_APP_ID":app_id,"KURA_APP_GROUP":"\"group.$(KURA_APP_ID)\"",
}
def conf(key, name, settings):
    body = "".join(f"\t\t\t\t{k} = {v};\n" for k,v in sorted(settings.items()))
    w(f"\t\t{oid(key)} /* {name} */ = {{\n\t\t\tisa = XCBuildConfiguration;\n\t\t\tbuildSettings = {{\n{body}\t\t\t}};\n\t\t\tname = {name};\n\t\t}};\n")
conf('pdebug','Debug',{**proj_common,"DEBUG_INFORMATION_FORMAT":"dwarf","SWIFT_OPTIMIZATION_LEVEL":"\"-Onone\"","SWIFT_ACTIVE_COMPILATION_CONDITIONS":"\"DEBUG $(inherited)\"","GCC_OPTIMIZATION_LEVEL":"0","ENABLE_TESTABILITY":"YES"})
conf('prelease','Release',{**proj_common,"DEBUG_INFORMATION_FORMAT":"\"dwarf-with-dsym\"","SWIFT_COMPILATION_MODE":"wholemodule","VALIDATE_PRODUCT":"YES"})
tgt = {
 "PRODUCT_NAME":"Kura","PRODUCT_BUNDLE_IDENTIFIER":"\"$(KURA_APP_ID)\"",
 "CODE_SIGN_ENTITLEMENTS":"Kura.entitlements",
 "INFOPLIST_FILE":"Info.plist","MARKETING_VERSION":"0.1.0","CURRENT_PROJECT_VERSION":"1",
 "CODE_SIGN_STYLE":"Automatic","TARGETED_DEVICE_FAMILY":"1","SUPPORTED_PLATFORMS":"\"iphoneos iphonesimulator\"",
 "ASSETCATALOG_COMPILER_APPICON_NAME":"AppIcon",
 "\"EXCLUDED_ARCHS[sdk=iphonesimulator*]\"":"x86_64",
 "SUPPORTS_MACCATALYST":"NO","SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD":"NO","SUPPORTS_XR_DESIGNED_FOR_IPHONE_IPAD":"NO",
 "SWIFT_OBJC_BRIDGING_HEADER":"\"$(PROJECT_DIR)/../crates/kura-ffi/include/kura.h\"",
 "\"KURA_RUST_TARGET[sdk=iphoneos*]\"":"\"aarch64-apple-ios\"",
 "\"KURA_RUST_TARGET[sdk=iphonesimulator*]\"":"\"aarch64-apple-ios-sim\"",
 "LIBRARY_SEARCH_PATHS":"\"$(PROJECT_DIR)/../target/$(KURA_RUST_TARGET)/release\"",
 "OTHER_LDFLAGS":"(\n\t\t\t\t\t\"-lkura_ffi\",\n\t\t\t\t\t\"-framework\",\n\t\t\t\t\tSecurity,\n\t\t\t\t\t\"-framework\",\n\t\t\t\t\tSystemConfiguration,\n\t\t\t\t)",
 "LD_RUNPATH_SEARCH_PATHS":"(\n\t\t\t\t\t\"$(inherited)\",\n\t\t\t\t\t\"@executable_path/Frameworks\",\n\t\t\t\t)",
 "ENABLE_PREVIEWS":"NO","DEAD_CODE_STRIPPING":"YES",
}
conf('tdebug','Debug',tgt)
conf('trelease','Release',tgt)
ext = {
 "PRODUCT_NAME":"ShareExtension","PRODUCT_BUNDLE_IDENTIFIER":"\"$(KURA_APP_ID).share\"",
 "INFOPLIST_FILE":"ShareExtension/Info.plist","CODE_SIGN_ENTITLEMENTS":"ShareExtension/ShareExtension.entitlements",
 "MARKETING_VERSION":"0.1.0","CURRENT_PROJECT_VERSION":"1","CODE_SIGN_STYLE":"Automatic",
 "TARGETED_DEVICE_FAMILY":"1","SUPPORTED_PLATFORMS":"\"iphoneos iphonesimulator\"","SKIP_INSTALL":"YES",
 "\"EXCLUDED_ARCHS[sdk=iphonesimulator*]\"":"x86_64","APPLICATION_EXTENSION_API_ONLY":"YES",
 "SUPPORTS_MACCATALYST":"NO","SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD":"NO","SUPPORTS_XR_DESIGNED_FOR_IPHONE_IPAD":"NO",
 "LD_RUNPATH_SEARCH_PATHS":"(\n\t\t\t\t\t\"$(inherited)\",\n\t\t\t\t\t\"@executable_path/Frameworks\",\n\t\t\t\t\t\"@executable_path/../../Frameworks\",\n\t\t\t\t)",
 "DEAD_CODE_STRIPPING":"YES",
}
conf('xdebug','Debug',ext)
conf('xrelease','Release',ext)
ui = {
 "PRODUCT_NAME":"KuraUITests","PRODUCT_BUNDLE_IDENTIFIER":"\"$(KURA_APP_ID).uitests\"","GENERATE_INFOPLIST_FILE":"YES",
 "TEST_TARGET_NAME":"Kura","CODE_SIGN_STYLE":"Automatic","TARGETED_DEVICE_FAMILY":"1",
 "SUPPORTED_PLATFORMS":"\"iphoneos iphonesimulator\"","\"EXCLUDED_ARCHS[sdk=iphonesimulator*]\"":"x86_64",
 "SUPPORTS_MACCATALYST":"NO","SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD":"NO","SUPPORTS_XR_DESIGNED_FOR_IPHONE_IPAD":"NO",
 "MARKETING_VERSION":"0.1.0","CURRENT_PROJECT_VERSION":"1",
 "LD_RUNPATH_SEARCH_PATHS":"(\n\t\t\t\t\t\"$(inherited)\",\n\t\t\t\t\t\"@executable_path/Frameworks\",\n\t\t\t\t\t\"@loader_path/Frameworks\",\n\t\t\t\t)",
}
conf('uidebug','Debug',ui)
conf('uirelease','Release',ui)
w("/* End XCBuildConfiguration section */\n\n/* Begin XCConfigurationList section */\n")
for key,items in [('clproject',['pdebug','prelease']),('cltarget',['tdebug','trelease']),('clext',['xdebug','xrelease']),('clui',['uidebug','uirelease'])]:
    w(f"\t\t{oid(key)} = {{\n\t\t\tisa = XCConfigurationList;\n\t\t\tbuildConfigurations = (\n\t\t\t\t{oid(items[0])},\n\t\t\t\t{oid(items[1])},\n\t\t\t);\n\t\t\tdefaultConfigurationIsVisible = 0;\n\t\t\tdefaultConfigurationName = Release;\n\t\t}};\n")
w("/* End XCConfigurationList section */\n\t};\n\trootObject = " + oid('project') + " /* Project object */;\n}\n")
write(out, "".join(L).encode())

scheme_dir = os.path.join(here, "Kura.xcodeproj", "xcshareddata", "xcschemes")
os.makedirs(scheme_dir, exist_ok=True)
def ref(key, name, product):
    return f'BlueprintIdentifier = "{oid(key)}" BuildableName = "{product}" BlueprintName = "{name}" ReferencedContainer = "container:Kura.xcodeproj"'
write(os.path.join(scheme_dir, "KuraUITests.xcscheme"), f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion = "2720" version = "1.7">
   <BuildAction parallelizeBuildables = "YES" buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting = "YES" buildForRunning = "YES" buildForProfiling = "NO" buildForArchiving = "NO" buildForAnalyzing = "NO">
            <BuildableReference BuildableIdentifier = "primary" {ref('target', 'Kura', 'Kura.app')}></BuildableReference>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction buildConfiguration = "Debug" selectedDebuggerIdentifier = "" selectedLauncherIdentifier = "Xcode.IDEFoundation.Launcher.PosixSpawn" shouldUseLaunchSchemeArgsEnv = "YES" preferredScreenCaptureFormat = "screenshots" systemAttachmentLifetime = "keepNever">
      <Testables>
         <TestableReference skipped = "NO">
            <BuildableReference BuildableIdentifier = "primary" {ref('uitarget', 'KuraUITests', 'KuraUITests.xctest')}></BuildableReference>
         </TestableReference>
      </Testables>
   </TestAction>
   <LaunchAction buildConfiguration = "Debug" selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle = "0" useCustomWorkingDirectory = "NO" ignoresPersistentStateOnLaunch = "NO" debugDocumentVersioning = "YES" debugServiceExtension = "internal" allowLocationSimulation = "YES">
      <BuildableProductRunnable runnableDebuggingMode = "0">
         <BuildableReference BuildableIdentifier = "primary" {ref('target', 'Kura', 'Kura.app')}></BuildableReference>
      </BuildableProductRunnable>
   </LaunchAction>
</Scheme>
""".encode())
write(os.path.join(scheme_dir, "Kura.xcscheme"), f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion = "2720" version = "1.7">
   <BuildAction parallelizeBuildables = "YES" buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting = "NO" buildForRunning = "YES" buildForProfiling = "YES" buildForArchiving = "YES" buildForAnalyzing = "YES">
            <BuildableReference BuildableIdentifier = "primary" {ref('target', 'Kura', 'Kura.app')}></BuildableReference>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <LaunchAction buildConfiguration = "Release" selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle = "0" useCustomWorkingDirectory = "NO" ignoresPersistentStateOnLaunch = "NO" debugDocumentVersioning = "YES" debugServiceExtension = "internal" allowLocationSimulation = "YES">
      <BuildableProductRunnable runnableDebuggingMode = "0">
         <BuildableReference BuildableIdentifier = "primary" {ref('target', 'Kura', 'Kura.app')}></BuildableReference>
      </BuildableProductRunnable>
   </LaunchAction>
   <ArchiveAction buildConfiguration = "Release" revealArchiveInOrganizer = "YES"></ArchiveAction>
</Scheme>
""".encode())
