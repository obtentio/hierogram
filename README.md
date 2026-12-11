# Hierogram

Hierogram turns photographs into measured glyph art and lifts subjects out of their background. Everything runs locally on your Mac.

The converter measures the real ink and shape of every glyph in the font you choose, up to 500 by 300 cells, and exports plain text, PNG, SVG, and vector PDF. The Cutout tab writes transparent PNGs with Apple Vision or BiRefNet Lite, with a keep/erase brush, Defringe, and batch folder mode. Flow, Spiral, Micrography, and Breathe set your own text on paths; Thread draws an image from 2,600 lines across 200 numbered pins; Depth adds sliced layers, parallax loops, and monospaced stereograms; Carry hides a verified color photo inside plain text; Editions exports plotter SVGs, string-art plans, six-dot Braille (BRF/PDF), typewriter sheets, and stitch charts.

## Install

Download `Hierogram-0.1.zip` from the latest release, unzip it, and move `Hierogram.app` to Applications.

Hierogram is ad-hoc signed, not notarized. On first open macOS will block it. Open **System Settings > Privacy & Security** and choose **Open Anyway**.

Requires macOS 14 or later.

## Build from source

Requires macOS 14 or later and the Xcode command line tools.

```sh
cd app && swift build --disable-sandbox
swift test --disable-sandbox        # run in engine/ and in app/
./app/bundle.sh                     # assembles and ad-hoc signs app/Hierogram.app
```

The bundled BiRefNet Lite weights are not checked into git. Place `BiRefNetLite-1024-FP16Compute-FP32IO.mlmodelc` (from [miracle2k/birefnet-lite-coreml](https://github.com/miracle2k/birefnet-lite-coreml)) in `app/Models/` before running `./app/bundle.sh`, or Hierogram falls back to Apple Vision.

## Models

| Model | License | How it gets in |
|---|---|---|
| BiRefNet Lite, Core ML | MIT | Bundled in release zip |
| Apple Vision | System | Built into macOS |
| Depth Anything V2 Small, Core ML | Apache-2.0 | Downloaded on first depth use, SHA-256 verified |
| RMBG-2.0 | CC BY-NC 4.0 | Optional user download from Bria, converted locally with `tools/convert-birefnet-coreml.py`, then Load Model |

Hierogram never downloads RMBG-2.0 or other non-commercial weights. Load Model accepts any Core ML package taking ImageNet-normalized RGB `image [1,3,1024,1024]` and returning foreground `mask_logits [1,1,1024,1024]`.

## License

MIT. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
