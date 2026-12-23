# Brother MFC-7360N scanner driver for macOS and iPhone

Brother has no current scanner driver for this model. This one makes the scanner show up in
Image Capture, Preview and other apps that use the macOS scanning framework.

## Install

Download `BrotherScanner.pkg` from the [latest release](../../releases/latest) and open it. It needs macOS 13
or later (Intel or Apple silicon) and is signed and notarized. Then scan with Image Capture. If macOS asks,
allow **Brother Scanner** to use the local network (System Settings > Privacy & Security > Local Network).

To remove it: `sudo "/Library/Application Support/BrotherScanner/uninstall.sh"`

This is an unofficial project, not affiliated with Brother. It has been tested with one MFC-7360N; other
models are not supported.

## How it works

    Image Capture -> Apple's AirScanScanner -> eSCL on 127.0.0.1 -> brother-scanner -> TCP 54921 -> MFC-7360N

macOS has a built-in driver for eSCL ("AirScan") scanners. `brother-scanner` is a background
service that looks like one and translates to Brother's own protocol. It listens on loopback
only and advertises itself to this Mac only. The printer is found by its Bonjour name.

| File | Purpose |
| --- | --- |
| `Sources/BrotherScanner.swift` | Brother protocol (documented at the top of the file) |
| `Sources/ESCLServer.swift` | eSCL capabilities, status and scan jobs |
| `Sources/GrayJPEGEncoder.swift` | Streaming encoder; the scanner sends gray uncompressed |
| `Sources/HTTP.swift`, `Sources/main.swift` | HTTP, Bonjour, options |

## Capabilities

Color and grayscale at 100, 150, 200, 300, 400 and 600 dpi, from the glass
(up to 8.27 x 11.46 in) or the document feeder (up to 8.27 x 14 in). The feeder must be
empty to scan from the glass; this is a rule of the scanner, and macOS shows such a scan as finished
without saving a file. The hardware takes about 1 minute for a full 600 dpi gray page and about
3 minutes in color.

## iPhone and iPad

`iOS/HomeScanner.xcodeproj` is an app that talks to the scanner directly over Wi-Fi, using the same
protocol code; no Mac is involved. It scans from the feeder if it holds paper, otherwise from the glass,
and shares PDFs or images. To build it, change the team and bundle identifier to your own in Xcode.

## Development

    make pkg                                         # build/BrotherScanner.pkg; see package.sh for signing
    ./install.sh, ./uninstall.sh                     # current user only, instead of the package
    make test                                        # fake scanner, no hardware needed
    make build/icscan && build/icscan                # list scanners macOS can see
    build/icscan MFC-7360N 100 color /tmp 0 0 4 3    # scan through macOS
    build/brother-scanner --verbose [--host NAME]    # run in the foreground
    log stream --predicate 'subsystem == "local.brother-scanner"'

## License

[MIT](LICENSE)
