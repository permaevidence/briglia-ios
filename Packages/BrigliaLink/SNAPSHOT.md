# BrigliaLink in iPhone build 7

The app and the CLI share the phone link protocol. This directory contains the Swift package used by the app. Its 55 source files, six test vector files and [vector notes](VECTORS.md) match [BrigliaLink in the public CLI repository](https://github.com/permaevidence/briglia-cli/tree/e14bf21a9ce7594e3379d7b3dbfa16326847673d/BrigliaLink). The Git tree for those 62 files is `2ba990da67cd08a7921e567379ab2ff262dc08fa`.

From this directory, check each file against the build 7 snapshot list.

```sh
shasum -a 256 -c SNAPSHOT.sha256
```

The app project supplies `Package.swift` and the test target. Its `Vectors` symlink points to the same test data as the CLI. Clone with Git to preserve that link. The example keys in the vectors are public test data.

The package depends on [swift-secp256k1 0.25.1](https://github.com/21-DOT-DEV/swift-secp256k1/tree/ba04e9db3567bf345af7334b8e9be5727a73cc42). The app archive used revision `ba04e9db3567bf345af7334b8e9be5727a73cc42`.
