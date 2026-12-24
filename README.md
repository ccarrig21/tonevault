# ToneVault

iOS AUv3 neural amp modeler (NAM) with a built-in TONE3000 browser.

- **ToneVault app**: play live through the full amp & pedalboard rig standalone (no AUv3 host required) with input trim, latched clip LED, `64/128/256/512` buffer-size picker, 30-second stereo overdub phrase looper with WAV export, and CoreMIDI / Bluetooth footswitch CC Learn. Browse TONE3000 with `NAM` / `IR` / `All` format filters, `A2` / `A1` / `Custom` architecture filter, sorting (`Trending`, `Popular`, `Newest`, `Oldest`, `Best Match`), gear filters, and pagination.
- **ToneVault AUv3 plugin**: load in GarageBand, AUM, Loopy Pro, etc. Includes Spectral Denoiser, Noise Gate, Compressor, Octave (-1/+1/Dual), Auto-Wah, Overdrive (Tube/Klone/Fuzz/Dist/Boost), NAM Amp, Dual-IR Cab (A/B blend, dry mix, stereo spread), 7-Band Graphic EQ, Modulation (Chorus/Flanger/Tremolo/Phaser/Vibrato/Rotary), Lo-Fi Tape, Stereo Delay (Digital/Tape/Ping-Pong/Analog/Slap with Tap Tempo, note-division sync, and AUv3 host BPM sync), Stereo Reverb (Room/Plate/Hall/Spring/Shimmer), Mono/Stereo/Wide output mode with Width control, chromatic tuner with mute toggle, A/B tone compare, drag-to-reorder signal chain, preset search + JSON export/import, and 47 factory presets (including 6 piezo-to-mic acoustic rigs).
- Models and IRs are shared through an App Group with search filtering in Library and pickers. If your sideloader strips the App Group, the **Import…** button loads `.nam`, `.wav`, and preset `.json` files straight from Files.

## First-time setup
```bash
git init && git add -A
git submodule add https://github.com/sdatkinson/NeuralAmpModelerCore.git Vendor/NeuralAmpModelerCore
git submodule update --init --recursive      # pulls Eigen + json
./setup.sh com.yourname                      # your bundle prefix / app group
git commit -am "Initial commit"
gh repo create tonevault --private --source=. --push   # or create on github.com and `git push`
```
Open the **Actions** tab, wait for *Build IPA*, download the **ToneVault-ipa** artifact, unzip, and sideload
`ToneVault.ipa` (AltStore / Sideloadly / TrollStore). Publishing a GitHub Release also attaches the IPA.

## TONE3000
1. tone3000.com › Settings › API Keys › create a key (`t3k_pub_…`).
2. Add redirect URI `tonevault://callback`.
3. App › Account › paste key › Sign in.
If custom-scheme redirects are rejected, paste an access token under *Fallback*.

## Local build
`brew install xcodegen && xcodegen generate && open ToneVault.xcodeproj`
