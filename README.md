<img src="App/Assets.xcassets/AppIcon.appiconset/Gather-macOS-128x128@2x.png" width="112" height="112" alt="Sheaf app icon">

# Sheaf

Sheaf is a native PDF reader and organizer for **Mac, iPhone, and iPad**. Pick a folder, including its subfolders, and read your PDFs where they already live. Sheaf builds a searchable library on each device. It works offline with files available on that device.

## Reading and organizing

- **Search inside scans.** Sheaf uses PDFKit for embedded text and Vision for on-device text recognition. Search results show why a PDF matched and take you to the source page. Compare recognized text with the original before quoting it.
- **Read and revisit.** Switch between single pages, two-page spreads, continuous scrolling, and a contact sheet. Save a passage with a note and page reference, or resume a recent PDF in Continue Reading.
- **Organize without rearranging files.** Edit titles, tags, and notes. Build personal collections, browse suggested topics, and spot duplicates. A PDF can appear in several collections while remaining in one place.
- **Add documents.** Choose PDFs in the file picker or drop them onto the Mac library. On iPhone and iPad, scan a document or share a PDF or image to Sheaf. New PDFs get unused filenames.

## Your files and privacy

Sheaf has no account, app-managed sync, analytics service, or model download. The library, search index, and reading history stay on the device. Sheaf can also surface PDFs in Spotlight and Shortcuts. If you choose a folder in iCloud Drive or another file provider, that provider manages transfers of the files.

Editing a title changes the catalog. **Rename File…** changes the filename in place. **Hide in Sheaf** leaves the file in your folder. On Mac, **Move to Trash…** asks for confirmation. Scanning the folder never changes the files.

Settings can export and import titles, notes, tags, and collections as JSON. The export omits the PDFs, saved passages, and passage notes. Keep a separate backup of your files.

## Build and run

Use a Mac with Xcode 26 or newer, Swift 6.2 or newer, and the relevant Apple platform SDKs. The minimum deployment target is 26. The Xcode project includes the local [SheafCore](Sources/SheafCore) package. No third-party packages or API keys are required.

```sh
git clone https://github.com/welshofer/Sheaf.git
cd Sheaf
open Sheaf.xcodeproj
```

Select **Sheaf macOS** with **My Mac**, or **Sheaf iOS** with an iPhone or iPad simulator. Run the app and choose a folder of sample PDFs. On Mac, use **Sign to Run Locally** for local development. Keep the App Sandbox enabled.

### Signing for a device

The checked-in configuration uses a sample bundle ID and leaves the development team empty. For your own signed builds, create a local override once.

```sh
cp -n Config/Local.xcconfig.example Config/Local.xcconfig
```

Set `DEVELOPMENT_TEAM` and a unique `SHEAF_BUNDLE_ID` in that file. Git ignores the override. Xcode applies it to both apps, the share extension, and the test targets.

For iOS sharing, enable the same App Group for your app and its `.Share` extension. The default group is `group.<your bundle ID>`. Set `SHEAF_APP_GROUP` if your registered group differs. You can choose a folder in iCloud Drive without provisioning an app-owned iCloud container.

## Verify on a Mac

Run the full gate with Xcode selected and Python 3.9 or newer available.

```sh
bash Scripts/verify_on_mac.sh
```

This checks the generated project, runs the Swift package and native PDF tests, checks the simulator test runner, builds both apps and the extension, and compiles both interface test suites. Logs go under `DerivedData/Verification-*`. For a quick check of the core library alone, run `swift test`.

Run `bash Scripts/benchmark_library_on_mac.sh` to compare optimized builds on the same Mac. It checks results and reports the median of five warm runs for catalog planning and SQLite search on synthetic data. Timings exclude folder traversal, text extraction, index construction, and interface rendering.

The interface tests run separately with synthetic data. For iOS, choose one dedicated simulator from `xcrun simctl list devices available` and replace the placeholder with its UDID.

```sh
bash Scripts/verify_sheaf_ui_on_simulator.sh <simulator-UDID>
```

The Mac interface tests take control of the pointer and keyboard. The following command uses the isolated Debug fixture with test-only signing settings.

```sh
xcodebuild -project Sheaf.xcodeproj -scheme 'Sheaf macOS' \
  -destination 'platform=macOS' -derivedDataPath DerivedData/MacUI \
  CODE_SIGN_IDENTITY=- CODE_SIGN_ENTITLEMENTS= test
```

Device permissions, share delivery, camera scanning, and file-provider behavior also need checks on signed devices.

## Contributing

See [Contributing](CONTRIBUTING.md) for the project layout and test expectations, and [Architecture](Docs/Architecture.md) for how the catalog, file access, and reader work together. Please use synthetic documents in reports and tests.

## License

The whole project is available under the [MIT License](LICENSE). If you distribute a modified app, please give it a distinct identity so people can tell which build they are using.
