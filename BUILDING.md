# Build OEM iOS

Use Xcode with the iOS SDK and Metal Toolchain installed. An unsigned simulator
build needs no signing credentials:

```sh
xcodebuild -project OEMiOS.xcodeproj -scheme OEMiOS \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

A clean checkout bundles empty, synthetic map and locator catalogs, and uses
native symbol fallbacks where no brand artwork is available. It can be used to
compile the app and review its UI without distributing map assets. The full map,
search, game text, fonts, and layer previews require the separately provisioned
OEM runtime assets. Do not publish an app built with the placeholder catalogs.

For an authorized local full-data build, place the generated resources under
`OEMiOS/Resources/Assets/` and the optional private asset-catalog artwork under
`OEMiOS/Resources/Assets.xcassets/`. The `scripts/sync-*.mjs` resource scripts
expect a sibling Atlos checkout with the appropriate inputs. Use a separate
DerivedData directory for a source-only build and a full-data build so that
resources from a prior build are not accidentally reused.

To enable the full-data build, set the following in the ignored `Local.xcconfig`
at the checkout root:

```xcconfig
OEM_INCLUDE_LOCAL_RUNTIME_ASSETS = YES
ENABLE_USER_SCRIPT_SANDBOXING = NO
```

The opt-in local copy phase reads the generated resources outside the tracked
file list. For authenticated physical-device builds, also set your own
`DEVELOPMENT_TEAM` through `Local.xcconfig`. Set `OEM_LOCAL_ICON_NAME = AppIcon`
only if your local asset catalog has that app icon set. Do not commit this
override file, certificates, signing profiles, or generated map/brand assets.

The simulator auth-contract and map-gesture checks require a booted simulator.
Set `OEM_SIMULATOR_ID` to that simulator ID before running them.
