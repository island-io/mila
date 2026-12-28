# Design sources

## `AppIcon.png`: the app icon

The artwork as the designer exported it from Icon Composer: 1024×1024, Display
P3, with the tile filling the whole image. **Replace this file, not the PNGs in
`Mila/Assets.xcassets/AppIcon.appiconset`**, then run this from the repo root:

```bash
swift scripts/render-app-icon.swift
```

It writes all ten sizes of the app icon, plus the website's `favicon-64.png`,
`icon-256.png` and `apple-touch-icon.png`. `Contents.json` already lists the ten
files, so nothing else needs touching. `site/og-image.png` also shows the icon
and has to be updated by hand.

For the Mac icon, the script draws the tile at **824×824 in the middle of a 1024
canvas**, with the drop shadow from Apple's template. Keep that margin: other
Mac apps have it too, and without it Mila would look about 24% larger than its
neighbours in the Dock. The shadow is what separates the white tile from a white
window.
