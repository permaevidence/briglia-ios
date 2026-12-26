# briglia-testpeer (test only)

The other end for the app's tests, on this Mac: the assistant's end of the phone link (BrigliaLink's `AssistantLink`)
behind a fake relay (BrigliaLink's `FakeRelay`) on a WebSocket server on the loopback interface. Built from the same
BrigliaLink snapshot as the app (`../../Packages/BrigliaLink`).

It is **not Briglia**: no model, no conversation, storage in memory, synthetic keys, nothing but 127.0.0.1. What it
proves and does not prove is in `../../docs/LINK_LAYER.md`.

    ../offline-deps.sh                      # once: resolve the one dependency without the network
    PEER=~/Library/Developer/Xcode/DerivedData/briglia-app-cli/testpeer   # build products never under ~/Desktop
    taskpolicy -b swift build -j 2 --scratch-path "$PEER"                 # tools/live-exchange.sh does this
    "$PEER/debug/briglia-testpeer" --echo   # prints {"event":"listening","address":"ws://127.0.0.1:<port>",…}

Commands on standard input, one per line (events come back as JSON lines on standard output):

| Command | What it does |
| --- | --- |
| `offer` | opens a pairing and prints the text of the QR code (`briglia://pair?…`) |
| `say <text>` | the assistant writes to every paired phone |
| `echo on` / `echo off` | answer every text with `Echo: <text>` (`--echo` starts with it on) |
| `fail-next <n>` | do not save the next n texts: the phone is told so and sends them again |
| `relay lose <n>` | the relay accepts the next n events and loses them |
| `relay duplicate on` / `off` | the relay delivers every event twice |
| `relay drop` | the relay closes every connection |
| `relay replay` | the relay serves again everything it ever stored |
| `computer off` / `on` | the assistant stops / starts reading the relay |
| `wipe` | the assistant's "delete my data" |
| `status` | counts |
| `quit` | ends (so does the end of standard input) |

To chat with it by hand: start it, type `offer`, and launch the app in the simulator with
`-link live -pairCode '<the code>'` (debug builds only; the scanner is not wired yet).

`Sources/PeerCore` (the relay room and the assistant) is also compiled into the app's unit tests.
