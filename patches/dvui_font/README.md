# DVUI font overlay

This extension targets DVUI commit `164b69f397419b8d06e4579b9b8a86fa0b1ed071`. `../dvui_font_patch.zig` applies guarded transformations to pinned imported leaves and generates helper modules in the build cache. Imports share the original DVUI module to preserve type identity. The font overlay composes `../dvui_clipboard_patch.zig`; do not apply both independently. Dependency caches are never edited.

## Public service boundary

`Window.stageFontSources([]const Font.Source) !void` validates and stages a complete borrowed generation. Every source in a generation has a distinct nonzero face identity, an alias family, requested weight/style, immutable borrowed bytes (`allocator=null`), raw Fontconfig/FreeType face index (including TTC and named instance bits), actual weight/slant, rendering identity, synthetic embolden and matrix, and supported raster flags. Nonempty variation strings are rejected. Unsupported STB face/transform/raster settings are rejected instead of silently ignored.

`Window.publishFontGeneration(generation, miss, context) void` is an allocation-free commit after every view has staged successfully. It increments `font_epoch`, invalidates aggregated minimum geometry, and retains widget data and IDs. Staged preview aliases work before publication. Generation aliases must remain distinct; `Font.source_id` further distinguishes exact fallback cache entries. The miss callback receives context, generation, alias, requested weight/style and original UTF-8 grapheme bytes. It must enqueue/coalesce service work and never perform font loading in the draw path. Negative misses are bounded per window.

`Window.retireFontGeneration(generation) void` removes sources, face/glyph caches and textures explicitly. `discardFontGeneration` provides the same operation for an unpublished stage. Call stage/publish/retire outside begin/end, with the owning renderer context current. Retire only after old render commands have drained and a replacement generation has been published. Paused menu ancestors require explicit retirement too. The service retains byte/variation leases until every owning Window has retired; DVUI never frees these borrowed bytes.

## Text behavior

`Font.Pipeline` resolves actual native cmap coverage for whole extended grapheme clusters, preserving original UTF-8 byte and cluster bounds. Variation selector coverage uses native cmap format 14 and variant glyph indices. ASCII uses the same coverage checks as every other printable codepoint. Default ignorables do not request standalone glyphs; variation selectors have their own coverage rule. Missing coverage follows U+FFFD then .notdef without an unreachable replacement-glyph assumption. Source-specific entries are warmed before returning map pointers, avoiding cache relocation while resolving fallback.

Measurement, drawing, font-aware kerning and mixed ascent/descent share this resolver. Kerning applies only within the same actual face. Per-face atlas batches use the same scaled metrics as measurement. Labels, text layout/hit testing and tooltips reach the common Font sizing/render boundaries. TextLayout epoch invalidation removes cached pixel geometry before restoring it, retaining byte selection/affinity, IDs, focus and owner data. Rendering uses grayscale or monochrome alpha; full color and LCD glyph interpretation are outside this backend.

This remains DVUI's codepoint renderer. It does not add HarfBuzz shaping, bidi, ligature composition, grapheme-aware editing or complete emoji presentation. Clustering chooses a covering face and keeps mappings, but cannot compose a ZWJ sequence into one shaped glyph. Pipeline input must already be valid UTF-8; byte positions must start codepoints. Native widgets sanitize text through toUtf8. A Cursor belongs to one immutable text slice.

## Verification

- Run `zig build test` from the DVUI package directory for current patch and backend regressions. Patch application checks the pinned upstream sources during build configuration.
- `verify_overlay.py` is a legacy DVUI 0.5 source-inspection utility; it is not the validator for the current DVUI pin.
- `python3 patches/dvui_font/regen_unicode.py --check` from the package directory reproduces Unicode tables byte for byte. Without `--check` it emits regenerated Zig to stdout.
- `GraphemeTests.zig`: standalone Zig test root with every Unicode 17 grapheme conformance case; `Grapheme.zig` additionally tests Indic/Hangul/emoji/UTF-8 bounds.
- `NativeChecks.zig` exports `run(window: *dvui.Window) !void` for a dedicated initialized native Window outside begin/end with its renderer context current; the test module imports `dvui`. It derives a pinned Vera fixture missing ASCII A while the fallback contains it; checks actual coverage, shared measurement/draw metrics, atlas creation, miss deduplication, layout epoch geometry removal while retaining IDs/selection and owner IME data, and explicit retirement. It does not claim an end-to-end IME interaction test.

CPU builds and native execution are coordinated serially by the parent; this work runs neither GUI nor a separate native build.

## Unicode provenance

Unicode 17.0.0 UAX #29 property data, under the accompanying `LICENSE-UNICODE.txt`:

- https://www.unicode.org/Public/17.0.0/ucd/auxiliary/GraphemeBreakProperty.txt — SHA-256 d6b51d1d2ae5c33b451b7ed994b48f1f4dc62b2272a5831e7fd418514a6bae89
- https://www.unicode.org/Public/17.0.0/ucd/emoji/emoji-data.txt — SHA-256 2cb2bb9455cda83e8481541ecf5b6dfda66a3bb89efa3fa7c5297eccf607b72b
- https://www.unicode.org/Public/17.0.0/ucd/DerivedCoreProperties.txt — SHA-256 24c7fed1195c482faaefd5c1e7eb821c5ee1fb6de07ecdbaa64b56a99da22c08
- https://www.unicode.org/Public/17.0.0/ucd/auxiliary/GraphemeBreakTest.txt — all conformance cases retained; comments removed to keep the fixture small.

`UnicodeGrapheme.zig` contains sorted, disjoint GCB, Extended_Pictographic and Indic_Conjunct_Break ranges. The generator rejects overlapping rows. The generated runtime needs no additional dependency or network access.
