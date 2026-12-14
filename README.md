# EarTune

Adjust the stereo balance of your Mac at ten frequencies, from 63 Hz to 8 kHz.
If the bass seems too far left while the vocals sound centered, you can move
the bass without shifting the whole mix.

EarTune is a SwiftUI menu-bar app. It uses a Core Audio process tap for one
selected output device, so there is no virtual audio driver to install.

## Try the signal processor

On macOS 15 or later with a Swift 6 toolchain, run the offline suite first.

```sh
swift test --skip testEngineStartsOnDefaultDeviceSilently
```

The tests generate their own signals. They check channel isolation, response
at the center of each band, limiter behavior, transitions between settings
and the tone generator. The [randomized fit test](Tests/EarTuneCoreTests/DSPTests.swift)
prints the worst error across 180 designs. It measures the digital filter
response, independent of headphones and room acoustics.

## Build and listen

```sh
./scripts/build-app.sh
open build/EarTune.app
```

The build is signed ad hoc for local use. Move an older bundle out of
`build/` before rebuilding. macOS may ask for permission again after a rebuild.

1. Choose your headphones in **Overview**. Start with low volume. Processing
   starts disabled and the initial EQ is flat.
2. Use **Fine-tune** for direct adjustments, or **Center the Sound** to set
   the balance one band at a time using filtered noise.
3. Enable **Balance my audio** and play something through the chosen device.
   Allow System Audio Recording if macOS prompts. Hold **Compare** to hear
   the original balance at the same preamp setting.

Preset selection is manual. If you change noise cancellation or transparency
on your headphones, choose the corresponding balance preset in EarTune.
Audio passed through directly by headphones never enters the Mac's signal path.

## Signal path

* [EQDesigner](Sources/EarTuneCore/DSP/EQDesigner.swift) fits shelving and
  peaking filters together using least squares to account for overlap.
* [StereoEQProcessor](Sources/EarTuneCore/DSP/StereoEQProcessor.swift) runs
  separate left and right filter chains, crossfades configurations over 20 ms
  and applies a stereo-linked peak limiter.
* [AudioRouter](Sources/EarTuneCore/Audio/AudioRouter.swift) watches output
  activity and tears down the tap after playback stops. If playback goes
  silent, turn processing off and check System Audio Recording permission
  in System Settings under Privacy & Security.

## Limits and local data

The optional tone exercise uses uncalibrated digital levels. Its results
are for adjusting the sliders and have no diagnostic meaning. Stop if the
sound is uncomfortable.

Audio is processed in memory. Presets, optional tone responses and the chosen
output identifier stay in `~/Library/Application Support/local.eartune.desktop/`.
Keep that directory private. To reset the app, quit it and move that directory
aside.
