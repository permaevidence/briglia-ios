# Briglia for iOS

Briglia is an iPhone client for your own [Briglia assistants](https://github.com/permaevidence/briglia-cli). Pair it with a computer by scanning a QR code, and every assistant on that computer appears. The phone and computer encrypt messages end to end. The assistants run on the computer, where they can send decrypted content to the AI provider you selected.

This repository publishes source snapshots, one commit for each. **The current one corresponds to TestFlight 1.0 (9)**, uploaded on 25 December 2026. Build 9 adds several assistants, on one computer or on several. They need Briglia 0.2.87 on the computer. The first snapshot was build 7.

## Inspect the source

| Area | Start here |
| --- | --- |
| Pairing and the wire protocol | [Pairing screens](Briglia/Views/PairingScreens.swift) and [BrigliaLink](Packages/BrigliaLink/SNAPSHOT.md) |
| Several assistants and computers | [AssistantLinkRouter](Briglia/Model/AssistantLinkRouter.swift), [AssistantPanel](Briglia/Model/AssistantPanel.swift), [NewAssistantModel](Briglia/Model/NewAssistantModel.swift) and [ComputerRemoval](Briglia/Model/ComputerRemoval.swift) |
| Device keys and local storage | [PhoneKeyStore](Briglia/Link/PhoneKeyStore.swift), [ChatStore](Briglia/Link/ChatStore.swift) and [FileVault](Briglia/Link/FileVault.swift) |
| Connections and notifications | [RelayHub](Briglia/Link/RelayHub.swift) and [PushEnrollment](Briglia/Link/PushEnrollment.swift) |
| Share extension | [ShareViewController](Share/ShareViewController.swift) and [SharedStaging](Briglia/Shared/SharedStaging.swift) |
| Update controls | [UpdateCard](Briglia/Model/UpdateCard.swift) and [UpdatePanel](Briglia/Views/UpdatePanel.swift) |

## Build for the iPhone Simulator

Use a Mac with Xcode and an installed iOS simulator runtime. Build 9 used Xcode 27.1. The minimum deployment target is iOS 17. Clone with Git so the test resource symlink is preserved. The first build needs network access to fetch the [pinned package](Packages/BrigliaLink/Package.swift).

```sh
git clone https://github.com/permaevidence/briglia-ios.git
cd briglia-ios
xcodebuild -project Briglia.xcodeproj -scheme Briglia \
  -configuration Release -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath ./DerivedData \
  MARKETING_VERSION=1.0 CURRENT_PROJECT_VERSION=9 build
```

The generated Xcode project is included. XcodeGen is only needed if you want to regenerate it from [project.yml](project.yml). The version settings above reproduce the overrides used for the archive. Without those overrides the project has development version numbers.

To run the unit tests, open **Briglia.xcodeproj**, select the **Briglia** scheme and an iPhone simulator, then choose **Product → Test**. That scheme includes the shared protocol checks, link layer tests and model tests. The separate **BrigliaLive** and **BrigliaJoint** tests use an external test setup. This snapshot includes their source and the [test peer](tools/testpeer/README.md) needed by the unit tests, but omits the private lab and its launch scripts.

Simulator builds use local signing and disable the production push service. To run on a physical device you need your own signing team, bundle identifiers and App Group. Review the device push settings in `project.yml` before building. Distribution certificates, provisioning profiles and service credentials are excluded.

## How this snapshot was prepared

The app, share extension, local package, tests and Xcode project come from the build 9 archive workspace. We removed internal references from source comments and replaced the internal snapshot notes. The original development history, screenshots, local dependency mirrors, lab scripts and signed binaries are excluded.

[Check the 72 shared protocol files](Packages/BrigliaLink/SNAPSHOT.md) against their recorded SHA-256 hashes. The source and project settings are available for inspection. Apple signing and distribution processing mean a local build can differ from the TestFlight binary.

## License

Perma Evidence SA publishes this source under the [Business Source License 1.1](LICENSE). See the [third-party notices](THIRD_PARTY_NOTICES.md) and [test vector sources](Packages/BrigliaLink/VECTORS.md).
