# Product logos

These logos are trademarks of their owners. Soltro uses them only to show which product a row belongs to. They are not covered by Soltro's MIT licence, and their use doesn't mean that any owner endorses Soltro.

`App/Sources/CompanyLogo.swift` draws them whole and in proportion, and never changes their colours. `-dark` and `-light` name the background a file is for. Herdr's mark is black, so on a dark background it gets a white tile behind it; the mark itself is unchanged.

- `CompanyLogo.named` takes the agent's name and `CompanyLogo.app` a bundle ID. Never pass a project name or window title: it can contain another product's name.
- If neither finds a logo, keep the existing glyph or app icon. A logo here doesn't mean Soltro can detect that product.
- Claude and Claude Code have different marks. Amp uses its app icon, not its wordmark.

| Logo | Source |
| --- | --- |
| Aider | [Aider-AI/aider](https://github.com/Aider-AI/aider), `aider/website/assets/icons/apple-touch-icon.png` |
| Amp | [ampcode.com/press-kit](https://ampcode.com/press-kit), Brand Assets, app icon |
| Goose | [aaif-goose/goose](https://github.com/aaif-goose/goose), `ui/desktop/src/images/icon.svg` |
| T3 Code | [pingdotgg/t3code](https://github.com/pingdotgg/t3code), `assets/prod/logo.svg` |
| Antigravity, Ardia, Brave, Claude, Claude Code, Codex, Cursor, Gemini, GitHub Copilot, Grok, Herdr, OpenCode, Rex | Downloaded by the project's owner in December 2026 |

Every file is the original except Antigravity, Brave, Codex and Gemini. AppKit draws their SVGs wrongly (Antigravity's comes out empty), so these are PNGs drawn from the originals by WebKit: Antigravity 192 × 180 pixels, Brave 163 × 192, Codex 192 × 192, Gemini 191 × 192. Aider (180 × 180) and Rex (168 × 168) came as PNGs. The largest size Soltro draws is 48 points, 96 pixels on a Retina screen, so all of them are scaled down, never up. The originals' SHA-256:

```
7521f9e884d66805e67a775848c653a20698dd2b0301f7587568e43548c8996f  antigravity.svg
642dfc53cdb38b42df06f74e3a4d02dfe83299e9e772f57f6ee080f3a506a539  brave.svg
f1aeeba6d631feca31129bbc06ac7f813078d6bafa3837061e0ead173f36b857  Codex_dark.svg
dc510dda4e7e43c214e6a5a023b9909bc645b45f2fdde537ee6d6b09f1bbc111  Codex_light.svg
9433d6ef1a443b17ad22f46dae819b69b3a18ca7157813d5c91e85fdedc36760  gemini.svg
```
