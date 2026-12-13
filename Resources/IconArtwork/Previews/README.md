# Neural Light Studio icon previews

Apple’s Icon Composer command-line tool rendered these PNGs directly from [NeuralLightStudio.icon](../../NeuralLightStudio.icon) for macOS design generation 27. Each column gives the actual pixel dimensions of a square image. Tinted previews use the tool’s default tint. System appearance and the chosen tint can change the result on a Mac.

| Appearance | 16 | 32 | 64 | 128 | Full size |
| --- | --- | --- | --- | --- | --- |
| Default | ![Default at 16 pixels](Default-16.png) | ![Default at 32 pixels](Default-32.png) | ![Default at 64 pixels](Default-64.png) | ![Default at 128 pixels](Default-128.png) | [1,024 px](Default-1024.png) |
| Dark | ![Dark at 16 pixels](Dark-16.png) | ![Dark at 32 pixels](Dark-32.png) | ![Dark at 64 pixels](Dark-64.png) | ![Dark at 128 pixels](Dark-128.png) | [1,024 px](Dark-1024.png) |
| Clear light | ![ClearLight at 16 pixels](ClearLight-16.png) | ![ClearLight at 32 pixels](ClearLight-32.png) | ![ClearLight at 64 pixels](ClearLight-64.png) | ![ClearLight at 128 pixels](ClearLight-128.png) | [1,024 px](ClearLight-1024.png) |
| Clear dark | ![ClearDark at 16 pixels](ClearDark-16.png) | ![ClearDark at 32 pixels](ClearDark-32.png) | ![ClearDark at 64 pixels](ClearDark-64.png) | ![ClearDark at 128 pixels](ClearDark-128.png) | [1,024 px](ClearDark-1024.png) |
| Tinted light | ![TintedLight at 16 pixels](TintedLight-16.png) | ![TintedLight at 32 pixels](TintedLight-32.png) | ![TintedLight at 64 pixels](TintedLight-64.png) | ![TintedLight at 128 pixels](TintedLight-128.png) | [1,024 px](TintedLight-1024.png) |
| Tinted dark | ![TintedDark at 16 pixels](TintedDark-16.png) | ![TintedDark at 32 pixels](TintedDark-32.png) | ![TintedDark at 64 pixels](TintedDark-64.png) | ![TintedDark at 128 pixels](TintedDark-128.png) | [1,024 px](TintedDark-1024.png) |

## Reproduce a preview

With Xcode 27.2 selected, run this from the repository root. The executable bundled with Icon Composer reports version 27.2, build 143. The result goes to the temporary folder.

```sh
tool="$(xcode-select -p)/../Applications/Icon Composer.app/Contents/Executables/ictool"
"$tool" "$PWD/Resources/NeuralLightStudio.icon" \
  --export-image --platform macOS --design-generation 27 \
  --rendition Default --width 128 --height 128 --scale 1 \
  --output-file "$TMPDIR/NeuralLightStudio-Default-128.png"
```

Use `Default`, `Dark`, `ClearLight`, `ClearDark`, `TintedLight` or `TintedDark` for the rendition. Set both dimensions to the desired pixel count. The app target compiles the editable Icon Composer document. These renders are for visual review.
