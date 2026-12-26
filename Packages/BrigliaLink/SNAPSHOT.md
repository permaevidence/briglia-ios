# BrigliaLink in iPhone build 9

The app and the CLI share the phone link protocol. This directory contains the Swift package used by the app. Its 65 source files, 6 test vector files and [vector notes](VECTORS.md) match [BrigliaLink in the public CLI repository](https://github.com/permaevidence/briglia-cli/tree/c26a4422096903e43e2dcfbdd6095727934f6f12/BrigliaLink). The CLI's directory also has a page about several assistants, which the app doesn't need. Its Git tree is `44045564a7941dc81b6145d40781131c960ee5ac`.

From this directory, check each file against the build 9 snapshot list.

```sh
shasum -a 256 -c SNAPSHOT.sha256
```

The app project supplies `Package.swift` and the test target. Its `Vectors` symlink points to the same test data as the CLI. Clone with Git to preserve that link. The example keys in the vectors are public test data.

The package depends on [swift-secp256k1 0.25.1](https://github.com/21-DOT-DEV/swift-secp256k1/tree/ba04e9db3567bf345af7334b8e9be5727a73cc42), revision `ba04e9db3567bf345af7334b8e9be5727a73cc42`.
