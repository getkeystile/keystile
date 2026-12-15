# keystile's icon

Two keys cross: the real one in front, and the substitute behind it, the same
width at 42% opacity. The agent holds the substitute; the proxy puts the real
one in its place. One shape from 16px to 500px, in the Web UI's accent
(`#5A43DB`; in the bar, `--accent-fill`, which is `#9C8BFF` on dark), with the
real key cut out of the substitute in the colour of the ground (in the logo, a
mask: the cut is transparent).

| File | What it is |
|---|---|
| [`keystile-mark.svg`](keystile-mark.svg) | The keys without a ground, cut in white. |
| [`../../lib/web/assets/favicon.svg`](../../lib/web/assets/favicon.svg) | The keys in white on an Iris tile: the tab's icon. |
| [`../../lib/web/assets/apple-touch-icon.png`](../../lib/web/assets/apple-touch-icon.png) | The tile at 180px, square, without rounded corners (iOS rounds them). |
| [`keystile-500.png`](keystile-500.png) | The tile at 500px, for the GitHub organization. |
| [`logo.svg`](logo.svg) | The logo: the keys and the name in capitals, the letters drawn as strokes like the keys (no font). It has no subtitle, for small places such as the Web UI's bar, which inlines it, 24px high (`lib/web/dune` embeds it). Inline, it takes the Web UI's `--accent-fill` and `--text`; its `<style>` applies only under its class `keystile-logo`. As a file, its colours follow the OS's light or dark scheme, not the page: on other grounds, use the PNGs or inline it. |
| [`header.html`](header.html) | Draws the README's header and the social preview from `logo.svg`; only the subtitle uses a font, Inter (SIL Open Font License 1.1). |
| [`header-light.png`](header-light.png), [`header-dark.png`](header-dark.png) | The README's header: the logo with the subtitle "Credential proxy for AI agents", 640 by 180 at 2x, on a transparent ground. Only the README has the subtitle; it is too small to read elsewhere. |
| [`social-preview.png`](social-preview.png) | The repository's social preview, the logo without the subtitle, 1280 by 640, set in its settings. |

The tile PNGs are drawn from `favicon.svg` with Chromium's headless shell (the one
Playwright installs), from the root of the repository:

```sh
chrome=chrome-headless-shell   # e.g. ~/Library/Caches/ms-playwright/chromium_headless_shell-*/chrome-headless-shell-mac-arm64/chrome-headless-shell
shot() { "$chrome" --headless --hide-scrollbars --default-background-color=00000000 \
  --window-size="$1,$1" --screenshot="$PWD/$3" "file://$2"; }
shot 500 "$PWD/lib/web/assets/favicon.svg" docs/brand/keystile-500.png
sed 's/ rx="7"//' lib/web/assets/favicon.svg > /tmp/keystile-square.svg
shot 180 /tmp/keystile-square.svg lib/web/assets/apple-touch-icon.png
```

The header and the social preview are drawn from `header.html`, which reads
`logo.svg` (hence `--allow-file-access-from-files`) and loads Inter from
Google Fonts. Its fragment is `<theme>[-sub]`:

```sh
banner() { "$chrome" --headless --hide-scrollbars --allow-file-access-from-files \
  --default-background-color=00000000 --virtual-time-budget=5000 \
  --force-device-scale-factor="$2" --window-size="$1" \
  --screenshot="$PWD/$4" "file://$PWD/docs/brand/header.html#$3"; }
banner 640,180 2 light-sub docs/brand/header-light.png
banner 640,180 2 dark-sub docs/brand/header-dark.png
banner 1280,640 1 social docs/brand/social-preview.png
```
